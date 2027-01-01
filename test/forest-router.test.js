"use strict";

// Consolidated Forest admin router tests (Vercel Hobby function limit).
// Verifies every previous /api/admin/forest/<action> URL still resolves
// through api/admin/forest/[...action].js, methods pass through to the
// unchanged handlers, unknown actions 404, and the real requireForestAdmin
// gate (method -> ENABLE_FOREST_ADMIN flag -> Bearer JWT) still applies.

const test = require("node:test");
const assert = require("node:assert/strict");

process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://example.supabase.co";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test_dummy_key";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test_dummy_key";
delete process.env.ENABLE_FOREST_ADMIN;

const dispatcher = require("../api/admin/forest/[...action]");

const EXPECTED_ACTIONS = [
  "automation",
  "administer-resource",
  "challenges",
  "close-treatment-window",
  "complete-gameweek",
  "confirm-h2h",
  "create-challenge-assignment",
  "finalize-gameweek-snapshot",
  "fixtures",
  "generate-fixtures",
  "initialize",
  "preview-ranking",
  "process-challenge-results",
  "repair-gw18-bench-challenge",
  "repair-historical-challenge-bonus",
  "record-resource-correction",
  "record-tiebreak-stats",
  "resolve-tie",
  "resource-history",
  "resources",
  "state"
];

function makeRes() {
  return {
    statusCode: 200,
    headers: {},
    body: null,
    setHeader(k, v) { this.headers[k] = v; },
    status(code) { this.statusCode = code; return this; },
    json(payload) { this.body = payload; return this; }
  };
}

function makeStubRouter(calls) {
  const routes = {};
  for (const name of EXPECTED_ACTIONS) {
    routes[name] = async (req, res) => {
      calls.push({ name, method: req.method, url: req.url });
      return res.status(200).json({ routed: name });
    };
  }
  return dispatcher.createForestRouter(routes);
}

test("route map preserves all admin actions including protected automation and audited repair actions", () => {
  assert.deepEqual(Object.keys(dispatcher.ROUTES).sort(), [...EXPECTED_ACTIONS].sort());
  for (const name of EXPECTED_ACTIONS) {
    assert.equal(typeof dispatcher.ROUTES[name], "function", name);
  }
});

test("GW18 repair contract uses stable player IDs across TEST and Production entry sequences", () => {
  const repair = dispatcher.ROUTES["repair-gw18-bench-challenge"];
  assert.deepEqual(repair._test.EXPECTED_PLAYER_IDS, [1, 2, 3, 4, 5, 6, 9, 11, 12, 13, 15, 21, 22, 24]);
  assert.deepEqual(repair._test.EXPECTED_ACHIEVER_IDS, [1, 2, 3, 5, 6, 9, 11, 12, 13, 21, 22, 24]);

  const enrich = dispatcher.ROUTES.challenges._test.enrichChallengeEntries;
  const playerMap = new Map([["22", "Ayoub Abouzar"]]);
  for (const entryId of [87, 112]) {
    const [entry] = enrich(
      [{ id: entryId, player_id: 22, entry_status: "FAILED", achieved: false, competitive_win: false }],
      playerMap,
      {},
      { corrected_results: [{ player_id: 22, achieved: true, competitive_win: true }] }
    );
    assert.equal(entry.entry_status, "ACHIEVED");
    assert.equal(entry.achieved, true);
    assert.equal(entry.competitive_win, true);
  }
});

test("every previous endpoint path resolves to its handler (stubbed)", async () => {
  const calls = [];
  const router = makeStubRouter(calls);
  for (const name of EXPECTED_ACTIONS) {
    const res = makeRes();
    await router({ method: "POST", url: `/api/admin/forest/${name}`, headers: {}, query: {} }, res);
    assert.equal(res.statusCode, 200, name);
    assert.deepEqual(res.body, { routed: name });
  }
  assert.deepEqual(calls.map(c => c.name), EXPECTED_ACTIONS);
});

test("HTTP methods pass through untouched to handlers", async () => {
  const calls = [];
  const router = makeStubRouter(calls);
  for (const method of ["GET", "POST", "PUT", "DELETE"]) {
    const res = makeRes();
    await router({ method, url: "/api/admin/forest/state", headers: {}, query: {} }, res);
    assert.equal(res.statusCode, 200, method);
  }
  assert.deepEqual(calls.map(c => c.method), ["GET", "POST", "PUT", "DELETE"]);
});

test("trailing slash and query-param routing still resolve", async () => {
  const calls = [];
  const router = makeStubRouter(calls);

  let res = makeRes();
  await router({ method: "GET", url: "/api/admin/forest/fixtures/", headers: {}, query: {} }, res);
  assert.deepEqual(res.body, { routed: "fixtures" });

  res = makeRes();
  await router({ method: "GET", url: "/api/admin/forest", headers: {}, query: { action: "resources" } }, res);
  assert.deepEqual(res.body, { routed: "resources" });
});

test("unknown and multi-segment actions return 404 without hitting handlers", async () => {
  const calls = [];
  const router = makeStubRouter(calls);
  for (const url of ["/api/admin/forest/nope", "/api/admin/forest/state/extra"]) {
    const res = makeRes();
    await router({ method: "GET", url, headers: {}, query: {} }, res);
    assert.equal(res.statusCode, 404, url);
    assert.deepEqual(res.body, { error: "FOREST_ENDPOINT_NOT_FOUND" });
  }
  assert.equal(calls.length, 0);
});

test("real dispatcher preserves Forest admin gate: 405 wrong method, 403 disabled flag, 401 missing JWT", async () => {
  // Wrong method on a POST-only endpoint -> 405 before flag/token checks.
  let res = makeRes();
  await dispatcher({ method: "GET", url: "/api/admin/forest/complete-gameweek", headers: {}, query: {}, body: {} }, res);
  assert.equal(res.statusCode, 405);
  assert.equal(res.headers.Allow, "POST");

  // Flag off (default) -> 403 before any token/RPC work.
  delete process.env.ENABLE_FOREST_ADMIN;
  res = makeRes();
  await dispatcher({ method: "POST", url: "/api/admin/forest/complete-gameweek", headers: {}, query: {}, body: {} }, res);
  assert.equal(res.statusCode, 403);
  assert.equal(res.body.error, "FOREST_ADMIN_DISABLED");

  // Flag on, no Bearer token -> 401.
  process.env.ENABLE_FOREST_ADMIN = "true";
  try {
    res = makeRes();
    await dispatcher({ method: "POST", url: "/api/admin/forest/complete-gameweek", headers: {}, query: {}, body: {} }, res);
    assert.equal(res.statusCode, 401);
    assert.equal(res.body.error, "AUTHENTICATION_REQUIRED");

    // GET-only endpoint rejects POST the same way (method gate untouched).
    res = makeRes();
    await dispatcher({ method: "POST", url: "/api/admin/forest/state", headers: {}, query: {}, body: {} }, res);
    assert.equal(res.statusCode, 405);
    assert.equal(res.headers.Allow, "GET");
  } finally {
    delete process.env.ENABLE_FOREST_ADMIN;
  }
});

test("automation route has its own POST and cron-secret gate", async () => {
  delete process.env.ENABLE_FOREST_ADMIN;
  process.env.FOREST_AUTOMATION_SECRET = "router-test-secret";

  let res = makeRes();
  await dispatcher({ method: "GET", url: "/api/admin/forest/automation", headers: {}, query: {}, body: {} }, res);
  assert.equal(res.statusCode, 405);
  assert.equal(res.headers.Allow, "POST");

  res = makeRes();
  await dispatcher({ method: "POST", url: "/api/admin/forest/automation", headers: {}, query: {}, body: {} }, res);
  assert.equal(res.statusCode, 401);
  assert.equal(res.body.error, "AUTOMATION_AUTH_REQUIRED");

  delete process.env.FOREST_AUTOMATION_SECRET;
});
