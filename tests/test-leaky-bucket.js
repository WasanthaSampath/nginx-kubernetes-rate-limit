/**
 * test-leaky-bucket.js
 *
 * Leaky Bucket: steady drip of 10 r/s per IP.
 * 20 VUs fire requests with no sleep — far exceeds 10 r/s.
 * Expected: ~10 req/s succeed (HTTP 200), the rest get HTTP 429.
 *
 * Run: k6 run tests/test-leaky-bucket.js
 * Override target: k6 run -e BASE_URL=http://192.168.1.10:30080 tests/test-leaky-bucket.js
 */
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:30080';

const rateLimited = new Counter('rate_limited_429');
const successRate  = new Rate('success_rate');

export const options = {
  scenarios: {
    sustained_overload: {
      executor: 'constant-vus',
      vus: 20,
      duration: '30s',
    },
  },
  thresholds: {
    // We expect at least some 429s to prove limiting is active
    rate_limited_429: ['count>0'],
  },
};

export default function () {
  const res = http.get(`${BASE_URL}/`);

  const ok = check(res, {
    'status is 200 or 429': (r) => r.status === 200 || r.status === 429,
    'response has body':     (r) => r.body && r.body.length > 0,
  });

  successRate.add(res.status === 200);

  if (res.status === 429) {
    rateLimited.add(1);
  }

  // Print algo header once per iteration for visibility
  if (__ITER === 0) {
    console.log(`Active algo: ${res.headers['X-Ratelimit-Algo'] || 'unknown'}`);
  }
}
