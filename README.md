# Nginx + Kubernetes Rate Limit

> A production-realistic simulation of rate limiting with **OpenResty (nginx + Lua)**, **Redis**, and **Kubernetes**. Rate limit state is stored in Redis so it remains accurate when the proxy scales horizontally. Three algorithms are implemented and benchmarked with [k6](https://grafana.com/docs/k6/latest/set-up/install-k6/).

---

## Table of Contents

- [Architecture](#architecture)
- [Project Structure](#project-structure)
- [Prerequisites](#prerequisites)
- [Quick Start](#quick-start)
- [How It Works](#how-it-works)
  - [Why Redis?](#why-redis)
  - [Rate Limit Algorithms](#rate-limit-algorithms)
  - [OpenResty nginx Config](#openresty-nginx-config)
- [Kubernetes Manifests](#kubernetes-manifests)
- [Switching Algorithms](#switching-algorithms)
- [Running k6 Tests](#running-k6-tests)
- [Test Results & Comparison](#test-results--comparison)
- [Scaling Demonstration](#scaling-demonstration)
- [Troubleshooting](#troubleshooting)

---

## Architecture

```
[k6 load test]
      │
      ▼  NodePort :30080
┌─────────────────────┐
│  OpenResty Proxy    │  × 2 replicas (scalable)
│  (nginx + Lua)      │
│                     │──── Redis INCR/EVAL ────▶  [ Redis :6379 ]
│  access_by_lua_block│                            (shared counters)
└─────────────────────┘
      │  ClusterIP :3000
      ▼
┌─────────────────────┐
│  Node.js / Express  │  × 3 replicas (scalable)
│  app                │
│  responds with pod  │
│  name + timestamp   │
└─────────────────────┘
```

Key design decision: all rate limit counters live in Redis, not in the nginx workers' memory. Scaling the proxy to N replicas does **not** multiply the effective rate limit — every pod reads and writes the same atomic counter.

---

## Project Structure

```
.
├── app/                            # Node.js backend application
│   ├── index.js                    # Express server — returns pod name, timestamp
│   ├── package.json
│   └── Dockerfile                  # node:18-alpine, non-root user
│
├── proxy/                          # OpenResty proxy (nginx + Lua)
│   ├── Dockerfile                  # FROM openresty/openresty:alpine
│   ├── docker-entrypoint.sh        # Injects cluster DNS resolver at startup
│   ├── nginx.conf                  # Upstream, resolver, Lua dispatch
│   └── lua/
│       ├── leaky_bucket.lua        # INCR + 1s TTL — smooth rate enforcement
│       ├── token_bucket.lua        # Atomic Redis script — burst then steady
│       └── fixed_window.lua        # Hard counter per 1s window
│
├── kubernetes/
│   ├── namespace.yaml
│   ├── app-deployment.yaml         # 3 replicas, POD_NAME via Downward API
│   ├── app-service.yaml            # ClusterIP :3000
│   ├── redis-deployment.yaml       # redis:7-alpine, persistence disabled
│   ├── redis-service.yaml          # ClusterIP :6379
│   ├── proxy-configmap-leaky-bucket.yaml   # RATE_LIMIT_ALGO=leaky_bucket
│   ├── proxy-configmap-token-bucket.yaml   # RATE_LIMIT_ALGO=token_bucket, BURST_SIZE=20
│   ├── proxy-configmap-fixed-window.yaml   # RATE_LIMIT_ALGO=fixed_window
│   ├── proxy-deployment.yaml       # 2 replicas, envFrom configmap
│   └── proxy-service.yaml          # NodePort :30080
│
├── tests/
│   ├── test-leaky-bucket.js        # k6: 20 VUs constant for 30s
│   ├── test-token-bucket.js        # k6: ramp 1→50→5 VUs over 35s
│   └── test-fixed-window.js        # k6: 30 VUs constant for 30s
│
└── scripts/
    ├── build-push.sh               # docker build + push both images
    ├── deploy.sh                   # kubectl apply in dependency order
    └── switch-algorithm.sh         # swap ConfigMap, rolling restart, flush Redis
```

---

## Prerequisites

| Tool | Purpose |
|------|---------|
| `kubectl` | Connected to a running Kubernetes cluster |
| `docker` | Build and push images |
| `k6` | Load testing — [install guide](https://grafana.com/docs/k6/latest/set-up/install-k6/) |
| A container registry | Docker Hub, GHCR, or any registry your cluster can pull from |

---

## Quick Start

### 1. Set your registry

```bash
export REGISTRY=docker.io/YOUR_USERNAME

sed -i "s|YOUR_REGISTRY|${REGISTRY}|g" \
  kubernetes/app-deployment.yaml \
  kubernetes/proxy-deployment.yaml
```

### 2. Build and push images

```bash
./scripts/build-push.sh $REGISTRY
```

### 3. Deploy to Kubernetes

```bash
./scripts/deploy.sh
```

Expected output:
```
==> Creating namespace...
==> Deploying Redis...
==> Deploying app...
==> Applying proxy ConfigMaps (all algorithms)...
==> Deploying proxy (default: leaky-bucket)...
==> Waiting for pods to be ready...
All pods ready.
```

### 4. Verify

```bash
NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')

curl -si http://$NODE_IP:30080/ | grep -E "HTTP/|X-RateLimit"
```

Expected:
```
HTTP/1.1 200 OK
X-RateLimit-Limit: 10
X-RateLimit-Remaining: 9
X-RateLimit-Algo: leaky-bucket
```

### 5. Run tests and switch algorithms

```bash
# Leaky Bucket (default)
k6 run -e BASE_URL=http://$NODE_IP:30080 tests/test-leaky-bucket.js

# Token Bucket
./scripts/switch-algorithm.sh token-bucket
k6 run -e BASE_URL=http://$NODE_IP:30080 tests/test-token-bucket.js

# Fixed Window
./scripts/switch-algorithm.sh fixed-window
k6 run -e BASE_URL=http://$NODE_IP:30080 tests/test-fixed-window.js
```

---

## How It Works

### Why Redis?

Plain nginx stores rate limit counters (`limit_req_zone`) in each worker's local shared memory. When you scale nginx to multiple pods, each pod enforces the limit independently:

```
# Plain nginx — 3 replicas, limit 10 r/s
Pod 1: allows 10 r/s
Pod 2: allows 10 r/s   →  effective global limit = 30 r/s  ✗
Pod 3: allows 10 r/s
```

This implementation uses **OpenResty (nginx + LuaJIT)** with `lua-resty-redis`. Every proxy pod atomically increments the same Redis counter:

```
# OpenResty + Redis — 3 replicas, limit 10 r/s
Pod 1 ──INCR lb:1.2.3.4──▶
Pod 2 ──INCR lb:1.2.3.4──▶  Redis → limit = 10 r/s  ✓
Pod 3 ──INCR lb:1.2.3.4──▶
```

### Rate Limit Algorithms

#### 1. Leaky Bucket (`leaky_bucket.lua`)

Counts requests per client IP in a 1-second sliding window using a Redis `INCR` key with a 1s TTL. Requests beyond `RATE_LIMIT` are immediately rejected.

```
Time:  0s────────────1s────────────2s
       [✓✓✓✓✓✓✓✓✓✓][✗✗✗✗...]  [✓✓✓✓✓✓✓✓✓✓][✗✗✗✗...]
        10 allowed   rest 429    10 allowed   rest 429
```

**Redis keys:** `lb:<client_ip>` (TTL: 1s)

**ConfigMap env vars:**
```
RATE_LIMIT_ALGO=leaky_bucket
RATE_LIMIT=10
```

---

#### 2. Token Bucket (`token_bucket.lua`)

An atomic Redis Lua script maintains a token count and last-seen timestamp per client. Tokens refill at `RATE_LIMIT`/s up to `BURST_SIZE`. Each request consumes one token; if the bucket is empty, HTTP 429 is returned.

```
Time:  0s──────5s──────────────────────20s
VUs:   1───▶50 (spike)───▶5 (steady)
       [✓✓✓✓✓✓✓✓✓✓✓✓✓✓✓✓✓✓✓✓] ← burst 20 consumed
       [✗✗✗✗✗✗✗✗✗✗✗✗✗...  ] ← spike excess rejected
       [✓✓✓✓✓✓✓✓✓✓...      ] ← tokens refill at 10/s
```

**Redis keys:** `tb:tokens:<client_ip>`, `tb:ts:<client_ip>` (TTL: burst/rate + 1s)

**ConfigMap env vars:**
```
RATE_LIMIT_ALGO=token_bucket
RATE_LIMIT=10
BURST_SIZE=20
```

---

#### 3. Fixed Window (`fixed_window.lua`)

Uses the current Unix second as the window identifier. The Redis key encodes the client IP and the window timestamp (`fw:<ip>:<second>`). The counter resets hard at every second boundary.

```
Window N:   [.........10 req allowed.......|
Window N+1:                               |10 req allowed.......]
                                          ^
                              Up to 20 req/ms at this seam (known weakness)
```

**Redis keys:** `fw:<client_ip>:<unix_second>` (TTL: 2s)

**ConfigMap env vars:**
```
RATE_LIMIT_ALGO=fixed_window
RATE_LIMIT=10
```

---

### OpenResty nginx Config

The proxy selects the active algorithm via the `RATE_LIMIT_ALGO` environment variable injected from the active ConfigMap. The `access_by_lua_block` in `nginx.conf` calls `require(algo)` which caches the Lua function, then invokes `handler()` on every request:

```nginx
access_by_lua_block {
    local algo    = os.getenv("RATE_LIMIT_ALGO") or "leaky_bucket"
    local handler = require(algo)   -- cached after first load
    handler()                       -- executes on every request
}
```

> **Important:** OpenResty strips all env vars from worker processes unless explicitly declared with `env VAR_NAME;` directives in the main context of `nginx.conf`. All five env vars (`RATE_LIMIT_ALGO`, `RATE_LIMIT`, `BURST_SIZE`, `REDIS_HOST`, `REDIS_PORT`) are declared.

> **Important:** The nginx `resolver` directive is required for `lua-resty-redis` to resolve Kubernetes service hostnames. `docker-entrypoint.sh` reads the nameserver from `/etc/resolv.conf` at container startup and patches `nginx.conf` before OpenResty starts. `REDIS_HOST` uses the full FQDN (`redis-service.rate-limit-demo.svc.cluster.local`) because the nginx resolver does not apply `/etc/resolv.conf` search domains.

---

## Kubernetes Manifests

| File | Description |
|------|-------------|
| `namespace.yaml` | Namespace `rate-limit-demo` |
| `app-deployment.yaml` | 3-replica Node.js app; `POD_NAME` injected via Downward API |
| `app-service.yaml` | ClusterIP on port 3000 |
| `redis-deployment.yaml` | Single `redis:7-alpine` pod, persistence disabled |
| `redis-service.yaml` | ClusterIP on port 6379 |
| `proxy-configmap-leaky-bucket.yaml` | Env vars for leaky bucket algorithm |
| `proxy-configmap-token-bucket.yaml` | Env vars for token bucket (includes `BURST_SIZE`) |
| `proxy-configmap-fixed-window.yaml` | Env vars for fixed window algorithm |
| `proxy-deployment.yaml` | 2-replica OpenResty proxy; `envFrom` the active ConfigMap |
| `proxy-service.yaml` | NodePort on 30080 |

---

## Switching Algorithms

```bash
./scripts/switch-algorithm.sh <leaky-bucket|token-bucket|fixed-window>
```

The script:
1. Patches the proxy Deployment `envFrom.configMapRef.name` to the chosen ConfigMap
2. Runs a rolling restart (`kubectl rollout restart`) so pods pick up the new env vars
3. Flushes all Redis counters (`FLUSHALL`) for a clean baseline

---

## Running k6 Tests

All tests accept a `BASE_URL` environment variable:

```bash
k6 run -e BASE_URL=http://<NODE_IP>:30080 tests/test-leaky-bucket.js
```

| Test file | Scenario | VUs | Duration |
|-----------|----------|-----|----------|
| `test-leaky-bucket.js` | Constant overload | 20 | 30s |
| `test-token-bucket.js` | Spike then steady | 1→50→5 | 35s |
| `test-fixed-window.js` | Constant overload | 30 | 30s |

Each test tracks two custom metrics:
- `rate_limited_429` — counter of HTTP 429 responses
- `success_rate` — rate of HTTP 200 responses

---

## Test Results & Comparison

All tests run with `RATE_LIMIT=10` requests/second, `BURST_SIZE=20` (token bucket only).

### Results

| Metric | Leaky Bucket | Token Bucket | Fixed Window |
|--------|:-----------:|:------------:|:------------:|
| Test duration | 30s | 35s | 30s |
| VUs | 20 constant | 1→50→5 ramping | 30 constant |
| Total requests | 205,852 | 175,946 | 189,870 |
| **Allowed (HTTP 200)** | **300** | **582** | **325** |
| Rate limited (HTTP 429) | 205,552 | 175,364 | 189,545 |
| Theoretical minimum allowed | 300 | ~370 | 300 |
| Avg latency (all req) | 2.85ms | 4.72ms | 4.67ms |
| Avg latency (200 only) | 11.73ms | 38.83ms | 49.32ms |

### Analysis

**Leaky Bucket — 300 allowed (exact)**
Enforces a perfectly smooth rate. No burst is ever permitted. Allowed count matches the theoretical limit of `10 r/s × 30s = 300` exactly.

**Token Bucket — 582 allowed**
The initial burst of 20 tokens was consumed in the first few milliseconds of the spike. An additional ~262 requests were allowed as tokens refilled at 10/s during the 35s test. The ramp-down period allowed the bucket to partially accumulate tokens, which were then spent during the steady phase.

**Fixed Window — 325 allowed (+25 over expected)**
The extra 25 allowed requests demonstrate the known **boundary burst vulnerability**. At each 1-second tick, the old window key expires and a new one starts. A client can fire up to `2 × RATE_LIMIT` requests in a short period straddling two windows:

```
window N:   ──────────── 10 req ──────────────|
window N+1:                                   |──── 10 req ──────────────
                                              ^
                              ~20 req allowed within milliseconds at each seam
```

### Algorithm Selection Guide

| Use case | Recommended algorithm |
|----------|-----------------------|
| Strict per-second enforcement, no burst tolerance | **Leaky Bucket** |
| Allow short traffic bursts (e.g. page load assets) | **Token Bucket** |
| Simple quota enforcement (e.g. API free tier) | **Fixed Window** |
| Avoid boundary burst, simple implementation | **Leaky Bucket** |
| Production API gateway with burst + sustained limit | **Token Bucket** |

---

## Scaling Demonstration

Because rate limit state lives in Redis, scaling the proxy does **not** change the effective limit:

```bash
# Scale proxy to 3 replicas
kubectl scale deployment/proxy -n rate-limit-demo --replicas=3

# Run the same test — allowed count stays at ~300, not ~900
k6 run -e BASE_URL=http://$NODE_IP:30080 tests/test-leaky-bucket.js

# Inspect the shared Redis counter
kubectl exec -n rate-limit-demo deployment/redis -- redis-cli keys '*'
kubectl exec -n rate-limit-demo deployment/redis -- redis-cli get lb:<YOUR_IP>

# Scale app replicas — visible in the 'pod' field of JSON responses
kubectl scale deployment/app -n rate-limit-demo --replicas=5
curl http://$NODE_IP:30080/   # observe different pod names across requests
```

---

## Troubleshooting

**`X-RateLimit-Algo: unknown` in responses**
OpenResty strips env vars before spawning workers unless declared with `env VAR_NAME;`. Check that all five `env` directives are present in the top-level (main) context of `nginx.conf`.

**`redis connect failed: Host not found`**
The nginx `resolver` directive is required for cosocket DNS lookups and does not use `/etc/resolv.conf` search domains. Ensure `REDIS_HOST` is set to the full FQDN: `redis-service.<namespace>.svc.cluster.local`.

**`redis connect failed: no resolver defined`**
The `docker-entrypoint.sh` script patches `__RESOLVER__` in `nginx.conf` at startup. Verify the script is copied and set executable in the `Dockerfile`, and that the container is not overriding the entrypoint.

**Rate limit not triggering (all requests return 200)**
The Lua scripts use `return function() ... end`. If `require(algo)` returns something other than a callable, the handler is skipped. Check proxy pod logs: `kubectl logs -n rate-limit-demo deployment/proxy`.

**`lua` errors in proxy logs**
Run `kubectl logs -n rate-limit-demo deployment/proxy` to inspect OpenResty error output. Common causes: wrong `RATE_LIMIT_ALGO` value (must match the `.lua` filename without extension), Redis unreachable, or malformed Lua syntax.

---

## References

- [OpenResty — lua-resty-redis](https://github.com/openresty/lua-resty-redis)
- [k6 Documentation](https://grafana.com/docs/k6/latest/)
- [Rate Limiting Algorithms — Cloudflare Blog](https://blog.cloudflare.com/counting-things-a-lot-of-different-things/)
- [Redis INCR pattern for rate limiting](https://redis.io/docs/latest/commands/incr/)
