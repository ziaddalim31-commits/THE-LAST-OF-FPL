"use strict";

// P30: mocked unit tests for api/_lib/forest/complete-gameweek.js
// (served at POST /api/admin/forest/complete-gameweek via the catch-all
// router in api/admin/forest/[...action].js).
// No network, no database: global.fetch is replaced with a router over
// the in-repo PostgREST patterns (auth verify, gameweeks read, matches
// read, cohort read, conditional PATCH with return=representation).

const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");

const COHORT = [1, 2, 3, 4, 5, 6, 9, 11, 12, 13, 14, 15, 16, 24];
const GOOD_MATCHES = [
  [1, 2], [3, 4], [5, 6], [9, 11], [12, 13], [14, 15], [16, 24]
].map(([a, b], i) => ({ id: 100 + i, player_a_id: a, player_b_id: b, status: "PENDING" }));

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

function jsonResponse(data, ok = true, status = 200) {
  return { ok, status, json: async () => data };
}

function loadHandler({ flag = "true", router }) {
  const saved = {};
  for (const key of ["APP_ENV", "TEST_SUPABASE_URL", "TEST_SUPABASE_PUBLISHABLE_KEY", "TEST_SUPABASE_SERVICE_ROLE_KEY", "ENABLE_FOREST_ADMIN"]) {
    saved[key] = process.env[key];
  }
  const savedFetch = global.fetch;
  process.env.APP_ENV = "test";
  process.env.TEST_SUPABASE_URL = "https://example.supabase.co";
  process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test_dummy_key";
  process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test_dummy_key";
  if (flag === null) delete process.env.ENABLE_FOREST_ADMIN;
  else process.env.ENABLE_FOREST_ADMIN = flag;

  global.fetch = router;

  const libPath = path.join(__dirname, "..", "api", "_lib", "forest-admin.js");
  const envPath = path.join(__dirname, "..", "api", "_lib", "env.js");
  const handlerPath = path.join(__dirname, "..", "api", "_lib", "forest", "complete-gameweek.js");
  for (const p of [handlerPath, libPath, envPath]) delete require.cache[require.resolve(p)];

  const handler = require(handlerPath);
  const restore = () => {
    global.fetch = savedFetch;
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    for (const p of [handlerPath, libPath, envPath]) delete require.cache[require.resolve(p)];
  };
  return { handler, restore };
}

function makeRouter(state) {
  const calls = [];
  const gwQueue = [...(state.gwStatuses || ["PENDING"])];
  const router = async (url, options = {}) => {
    const method = options.method || "GET";
    calls.push({ method, url, body: options.body ? JSON.parse(options.body) : null });
    if (url.includes("/auth/v1/user")) return jsonResponse({ id: "admin-1", email: "admin@test" });
    if (url.includes("/rpc/is_site_admin")) return jsonResponse(true);
    if (url.includes("/rest/v1/gameweeks") && method === "GET") {
      const status = gwQueue.length > 1 ? gwQueue.shift() : gwQueue[0];
      return jsonResponse([{ id: 55, gw_number: 15, chapter: "CHAPTER III — THE FOREST", status }]);
    }
    if (url.includes("/rest/v1/matches")) return jsonResponse(state.matches || GOOD_MATCHES);
    if (url.includes("/rest/v1/chapter_player_state")) {
      return jsonResponse((state.cohortIds || COHORT).map((id) => ({ player_id: id })));
    }
    if (url.includes("/rest/v1/gameweeks") && method === "PATCH") {
      return jsonResponse(state.patchRows || [{ id: 55, gw_number: 15, status: "COMPLETED" }]);
    }
    throw new Error("Unexpected fetch: " + method + " " + url);
  };
  return { router, calls };
}

function req() {
  return { method: "POST", headers: { authorization: "Bearer test-token" }, body: { gw_number: 15 } };
}

test("complete-gameweek: PENDING GW with valid fixtures transitions once (status-only write)", async () => {
  const { router, calls } = makeRouter({});
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.success, true);
    assert.equal(res.body.result.completed, true);
    assert.equal(res.body.result.idempotent, false);

    const patches = calls.filter((c) => c.method === "PATCH");
    assert.equal(patches.length, 1);
    assert.deepEqual(patches[0].body, { status: "COMPLETED" });
    assert.match(patches[0].url, /id=eq\.55/);
    assert.match(patches[0].url, /status=eq\.PENDING/);
    // No other writes of any kind: the only POST is the auth role check,
    // and no Forest RPC (H2H/challenges/resources) is ever called.
    const writes = calls.filter((c) => c.method !== "GET");
    assert.equal(writes.filter((c) => c.method === "PATCH").length, 1);
    assert.equal(writes.filter((c) => c.method === "POST" && !c.url.includes("/rpc/is_site_admin")).length, 0);
    assert.equal(calls.some((c) => c.url.includes("/rpc/forest_")), false);
  } finally { restore(); }
});

test("complete-gameweek: already COMPLETED is idempotent with zero writes", async () => {
  const { router, calls } = makeRouter({ gwStatuses: ["COMPLETED"] });
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.result.idempotent, true);
    assert.equal(calls.filter((c) => c.method === "PATCH").length, 0);
  } finally { restore(); }
});

test("complete-gameweek: ineligible status is rejected without writes", async () => {
  const { router, calls } = makeRouter({ gwStatuses: ["ARCHIVED"] });
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.error, "FOREST_INVALID_GAMEWEEK_STATUS");
    assert.equal(calls.filter((c) => c.method === "PATCH").length, 0);
  } finally { restore(); }
});

test("complete-gameweek: incomplete fixtures are rejected", async () => {
  const { router, calls } = makeRouter({ matches: GOOD_MATCHES.slice(0, 5) });
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.error, "FOREST_FIXTURE_COUNT_INVALID");
    assert.equal(calls.filter((c) => c.method === "PATCH").length, 0);
  } finally { restore(); }
});

test("complete-gameweek: duplicate fixture player is rejected", async () => {
  const dup = GOOD_MATCHES.map((m, i) => (i === 0 ? { ...m, player_b_id: 3 } : m));
  const { router, calls } = makeRouter({ matches: dup });
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.error, "FOREST_FIXTURE_COVERAGE_INVALID");
    assert.equal(calls.filter((c) => c.method === "PATCH").length, 0);
  } finally { restore(); }
});

test("complete-gameweek: non-PENDING fixture is rejected (order guard)", async () => {
  const done = GOOD_MATCHES.map((m, i) => (i === 0 ? { ...m, status: "COMPLETED" } : m));
  const { router, calls } = makeRouter({ matches: done });
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.error, "FOREST_FIXTURE_NOT_PENDING");
    assert.equal(calls.filter((c) => c.method === "PATCH").length, 0);
  } finally { restore(); }
});

test("complete-gameweek: fixture player outside cohort is rejected", async () => {
  const outsider = GOOD_MATCHES.map((m, i) => (i === 0 ? { ...m, player_a_id: 99 } : m));
  const { router, calls } = makeRouter({ matches: outsider });
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.error, "FOREST_FIXTURE_PLAYER_NOT_IN_COHORT");
    assert.equal(calls.filter((c) => c.method === "PATCH").length, 0);
  } finally { restore(); }
});

test("complete-gameweek: concurrent completion resolves idempotently", async () => {
  const { router, calls } = makeRouter({ gwStatuses: ["PENDING", "COMPLETED"], patchRows: [] });
  const { handler, restore } = loadHandler({ router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.result.idempotent, true);
    assert.equal(calls.filter((c) => c.method === "PATCH").length, 1);
  } finally { restore(); }
});

test("complete-gameweek: feature flag disabled blocks before any fetch", async () => {
  const { router, calls } = makeRouter({});
  const { handler, restore } = loadHandler({ flag: null, router });
  try {
    const res = makeRes();
    await handler(req(), res);
    assert.equal(res.statusCode, 403);
    assert.equal(res.body.error, "FOREST_ADMIN_DISABLED");
    assert.equal(calls.length, 0);
  } finally { restore(); }
});
