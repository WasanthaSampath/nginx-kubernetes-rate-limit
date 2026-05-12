/**
 * test-token-bucket.js
 *
 * Token Bucket: burst of 20 tokens, refills at 10/s.
 * Phase 1 — spike to 50 VUs: first ~20 requests sail through (burst), rest get 429.
 * Phase 2 — drop to 5 VUs:   steady 10 r/s succeeds once tokens refill.
 *
 * Expected: high 429 rate during spike, low 429 rate during steady phase.
 *
 * Run: k6 run tests/test-token-bucket.js
 */
import http from 'k6/http';
import { check } from 'k6';
import { Counter, Trend } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:30080';

const rateLimited = new Counter('rate_limited_429');
const allowed     = new Counter('allowed_200');
const latency     = new Trend('request_latency_ms');

export const options = {
  scenarios: {
    spike_then_steady: {
      executor: 'ramping-vus',
      startVUs: 1,
      stages: [
        { duration: '5s',  target: 50 },  // spike — exhaust token burst
        { duration: '10s', target: 50 },  // hold spike
        { duration: '5s',  target: 5  },  // ramp down — tokens refill
        { duration: '15s', target: 5  },  // steady — should mostly succeed
      ],
    },
  },
  thresholds: {
    rate_limited_429: ['count>0'],   // expect 429s during spike
  },
};

export default function () {
  const res = http.get(`${BASE_URL}/`);

  check(res, {
    'valid status': (r) => r.status === 200 || r.status === 429,
  });

  latency.add(res.timings.duration);

  if (res.status === 429) {
    rateLimited.add(1);
  } else if (res.status === 200) {
    allowed.add(1);
  }
}
