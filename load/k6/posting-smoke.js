// Smoke scenario for transaction posting: a constant arrival rate of balanced transfers with
// unique idempotency keys, plus a share of deliberate replays of keys already used.
//
// Required environment: TOKEN (API key with ledger:admin, ledger:read and ledger:post).
// Optional: BASE_URL (default http://localhost:8080), RATE (requests per second, default 50),
// DURATION (default 60s), REPLAY_RATIO (default 0.1), VUS (pre-allocated, default 50),
// MAX_VUS (default 200).
//
// Run with the pinned k6 image (k6 v2.4.0) against an application on the host:
//   docker run --rm -i -e TOKEN -e BASE_URL=http://host.docker.internal:8080 \
//     grafana/k6@sha256:3d8e5c7f1d53ec59408c2ffbd9943602a0985ffcbd4a2430ec00f3ffca89796e run - < load/k6/posting-smoke.js

import http from 'k6/http';
import { check } from 'k6';
import { Counter, Rate } from 'k6/metrics';
import exec from 'k6/execution';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:8080';
const TOKEN = __ENV.TOKEN;
const RATE = Number(__ENV.RATE || 50);
const DURATION = __ENV.DURATION || '60s';
const REPLAY_RATIO = Number(__ENV.REPLAY_RATIO || 0.1);

const replays = new Counter('ledger_replay_requests');
const replayMismatch = new Rate('ledger_replay_mismatch');
const unexpected = new Rate('ledger_unexpected_status');

export const options = {
  scenarios: {
    posting: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: Number(__ENV.VUS || 50),
      maxVUs: Number(__ENV.MAX_VUS || 200),
    },
  },
  thresholds: {
    ledger_unexpected_status: ['rate==0'],
    ledger_replay_mismatch: ['rate==0'],
  },
  summaryTrendStats: ['min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

function headers(extra) {
  return Object.assign(
    { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' },
    extra || {},
  );
}

export function setup() {
  if (!TOKEN) {
    throw new Error('TOKEN is required');
  }
  const created = http.post(
    `${BASE_URL}/v1/ledgers`,
    JSON.stringify({ name: `k6-smoke-${Date.now()}`, currency: 'USD' }),
    { headers: headers(), tags: { name: 'create-ledger' } },
  );
  if (created.status !== 201) {
    throw new Error(`ledger creation failed: ${created.status} ${created.body}`);
  }
  const ledger = created.json();
  const ids = {};
  for (const account of ledger.accounts) {
    ids[account.code] = account.id;
  }
  return {
    ledgerId: ledger.id,
    accounts: [
      ids.BANK_CASH,
      ids.PROCESSOR_RECEIVABLE,
      ids.SETTLEMENT_CLEARING,
      ids.MERCHANT_PAYABLE,
      ids.FEE_REVENUE,
      ids.SUSPENSE,
    ],
  };
}

function transfer(accounts, n) {
  const debit = accounts[n % accounts.length];
  const credit = accounts[(n + 1 + (n % (accounts.length - 1))) % accounts.length];
  const minor = 1 + (n % 9999);
  const amount = `${Math.floor(minor / 100)}.${String(minor % 100).padStart(2, '0')}`;
  return JSON.stringify({
    description: 'k6 smoke transfer',
    entries: [
      { accountId: debit, direction: 'DEBIT', amount: { amount, currency: 'USD' } },
      { accountId: credit, direction: 'CREDIT', amount: { amount, currency: 'USD' } },
    ],
  });
}

const sent = [];

export default function (data) {
  const url = `${BASE_URL}/v1/ledgers/${data.ledgerId}/transactions`;
  const iteration = exec.scenario.iterationInTest;
  if (sent.length > 0 && Math.random() < REPLAY_RATIO) {
    const original = sent[Math.floor(Math.random() * sent.length)];
    const res = http.post(url, original.body, {
      headers: headers({ 'Idempotency-Key': original.key }),
      tags: { name: 'replay' },
    });
    replays.add(1);
    const ok = check(res, {
      'replay is 201': (r) => r.status === 201,
      'replay is marked': (r) => r.headers['Idempotent-Replayed'] === 'true',
      'replay body is identical': (r) => r.body === original.response,
    });
    replayMismatch.add(!ok);
    unexpected.add(res.status !== 201);
    return;
  }
  const key = `k6-${exec.vu.idInTest}-${iteration}-${Date.now()}`;
  const body = transfer(data.accounts, iteration);
  const res = http.post(url, body, {
    headers: headers({ 'Idempotency-Key': key }),
    tags: { name: 'post' },
  });
  const ok = check(res, {
    'post is 201': (r) => r.status === 201,
    'post is fresh': (r) => r.headers['Idempotent-Replayed'] === 'false',
  });
  unexpected.add(!ok);
  if (res.status === 201 && sent.length < 500) {
    sent.push({ key, body, response: res.body });
  }
}

export function teardown(data) {
  const run = http.post(`${BASE_URL}/v1/ledgers/${data.ledgerId}/verification-runs`, null, {
    headers: headers(),
    tags: { name: 'verify' },
  });
  console.log(`verification after run: HTTP ${run.status} ${run.body}`);
}
