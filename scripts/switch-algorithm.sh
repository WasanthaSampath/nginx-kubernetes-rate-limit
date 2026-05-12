#!/usr/bin/env bash
# switch-algorithm.sh — Switch the active rate limit algorithm and restart the proxy.
#
# Usage: ./scripts/switch-algorithm.sh <algorithm>
# Where <algorithm> is one of: leaky-bucket | token-bucket | fixed-window
#
# What it does:
#   1. Patches the proxy Deployment to reference the chosen ConfigMap.
#   2. Runs a rolling restart so pods pick up the new RATE_LIMIT_ALGO env var.
#   3. Flushes Redis counters so the new algorithm starts clean.
#
set -euo pipefail

ALGO="${1:-}"
case "$ALGO" in
  leaky-bucket|token-bucket|fixed-window) ;;
  *)
    echo "Usage: $0 <leaky-bucket|token-bucket|fixed-window>"
    exit 1
    ;;
esac

CONFIGMAP_NAME="proxy-config-${ALGO}"
NAMESPACE="rate-limit-demo"

echo "==> Patching proxy Deployment to use ConfigMap: ${CONFIGMAP_NAME}"
kubectl patch deployment proxy -n "${NAMESPACE}" \
  --type='json' \
  -p="[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/envFrom/0/configMapRef/name\",\"value\":\"${CONFIGMAP_NAME}\"}]"

echo "==> Rolling restart of proxy pods..."
kubectl rollout restart deployment/proxy -n "${NAMESPACE}"
kubectl rollout status  deployment/proxy -n "${NAMESPACE}"

echo "==> Flushing Redis counters (clean slate for new algorithm)..."
kubectl exec -n "${NAMESPACE}" deploy/redis -- redis-cli FLUSHALL

echo ""
echo "Active algorithm: ${ALGO}"
echo "Verify with: curl -I http://<NODE_IP>:30080/ | grep X-RateLimit-Algo"
