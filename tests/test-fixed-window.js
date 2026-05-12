/**
 * test-fixed-window.js
 *
 * Fixed Window: hard limit of 10 requests per 1-second window per IP.
 * 30 VUs fire continuously — window fills instantly.
 * Expected: first ~10 req/window succeed, rest get 429 until next second boundary.
 * Watch for the "reset" effect: a burst of 200s appears at every new second.
 *
 * Run: k6 run tests/test-fixed-window.js
 */
import http from 'k6/http';
import { check } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:30080';

const rateLimited  = new Counter('rate_limited_429');
const successRate  = new Rate('success_rate');

export const options = {
  scenarios: {
    heavy_sustained: {
      executor: 'constant-vus',
      vus: 30,
      duration: '30s',
    },
  },
  thresholds: {
    rate_limited_429: ['count>0'],
    success_rate:     ['rate<0.5'],   // expect >50% of requests to be limited
  },
};

export default function () {
  const res = http.get(`${BASE_URL}/`);

  check(res, {
    'valid status': (r) => r.status === 200 || r.status === 429,
  });

  successRate.add(res.status === 200);

  if (res.status === 429) {
    rateLimited.add(1);

    // Log the reset time so you can see the window boundary in k6 output
    const reset = res.headers['X-Ratelimit-Reset'];
    if (reset && __ITER % 50 === 0) {
      console.log(`Window resets at: ${reset} (now: ${Math.floor(Date.now() / 1000)})`);
    }
  }
}
