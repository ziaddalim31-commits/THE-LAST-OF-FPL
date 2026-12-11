"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

function makeRes() {
  const res = {
    statusCode: 200,
    headers: {},
    body: null,
    setHeader(k, v) { this.headers[k] = v; },
    status(code) { this.statusCode = code; return this; },
    json(payload) { this.body = payload; return this; }
  };
  return res;
}

test("Forest admin feature flag is disabled by default and blocks endpoints before any RPC", async () => {
  const prevAppEnv = process.env.APP_ENV;
  const prevUrl = process.env.TEST_SUPABASE_URL;
  const prevKey = process.env.TEST_SUPABASE_PUBLISHABLE_KEY;
  const prevFlag = process.env.ENABLE_FOREST_ADMIN;
  process.env.APP_ENV = "test";
  process.env.TEST_SUPABASE_URL = "https://example.supabase.co";
  process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test_dummy_key";
  delete process.env.ENABLE_FOREST_ADMIN;

  try {
    const { isForestAdminEnabled } = require("../api/_lib/forest-admin");
    assert.equal(isForestAdminEnabled(), false);

    const previewHandler = require("../api/admin/forest/preview-ranking");
    const generateHandler = require("../api/admin/forest/generate-fixtures");
    const tiebreakHandler = require("../api/admin/forest/record-tiebreak-stats");
    const resolveTieHandler = require("../api/admin/forest/resolve-tie");

    for (const [handler, method] of [
      [previewHandler, "POST"],
      [generateHandler, "POST"],
      [tiebreakHandler, "POST"],
      [resolveTieHandler, "POST"]
    ]) {
      const res = makeRes();
      await handler({ method, headers: {}, body: {} }, res);
      assert.equal(res.statusCode, 403);
      assert.equal(res.body?.error, "FOREST_ADMIN_DISABLED");
    }
  } finally {
    if (prevAppEnv === undefined) delete process.env.APP_ENV;
    else process.env.APP_ENV = prevAppEnv;
    if (prevUrl === undefined) delete process.env.TEST_SUPABASE_URL;
    else process.env.TEST_SUPABASE_URL = prevUrl;
    if (prevKey === undefined) delete process.env.TEST_SUPABASE_PUBLISHABLE_KEY;
    else process.env.TEST_SUPABASE_PUBLISHABLE_KEY = prevKey;
    if (prevFlag === undefined) delete process.env.ENABLE_FOREST_ADMIN;
    else process.env.ENABLE_FOREST_ADMIN = prevFlag;
  }
});

test("resolveForestGameweek resolves GW15 to its actual database ID and rejects invalid cases", async () => {
  const prevAppEnv = process.env.APP_ENV;
  const prevUrl = process.env.TEST_SUPABASE_URL;
  const prevKey = process.env.TEST_SUPABASE_PUBLISHABLE_KEY;
  process.env.APP_ENV = "test";
  process.env.TEST_SUPABASE_URL = "https://example.supabase.co";
  process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test_dummy_key";

  try {
    const { resolveForestGameweek } = require("../api/_lib/forest-admin");

    // 1. GW15 resolved to actual DB id (99), not 15
    const resolved = await resolveForestGameweek(15, async () => ({
      ok: true,
      json: async () => [{ id: 99, gw_number: 15, chapter: "CHAPTER III", status: "PENDING" }]
    }));
    assert.equal(resolved.ok, true);
    assert.equal(resolved.gwNumber, 15);
    assert.equal(resolved.gameweekId, 99);

    // 2. Missing gameweek
    const missing = await resolveForestGameweek(15, async () => ({
      ok: true,
      json: async () => []
    }));
    assert.equal(missing.ok, false);
    assert.equal(missing.status, 404);
    assert.equal(missing.error, "GAMEWEEK_NOT_FOUND");

    // 3. Wrong chapter
    const wrongChapter = await resolveForestGameweek(15, async () => ({
      ok: true,
      json: async () => [{ id: 15, gw_number: 15, chapter: "CHAPTER II", status: "PENDING" }]
    }));
    assert.equal(wrongChapter.ok, false);
    assert.equal(wrongChapter.status, 400);
    assert.equal(wrongChapter.error, "WRONG_CHAPTER");

    // 4. Duplicate match
    const duplicate = await resolveForestGameweek(15, async () => ({
      ok: true,
      json: async () => [
        { id: 99, gw_number: 15, chapter: "CHAPTER III", status: "PENDING" },
        { id: 100, gw_number: 15, chapter: "CHAPTER III", status: "PENDING" }
      ]
    }));
    assert.equal(duplicate.ok, false);
    assert.equal(duplicate.status, 409);
    assert.equal(duplicate.error, "DUPLICATE_GAMEWEEK");

    // 5. Invalid GW numbers
    for (const badGw of [14, 23, "abc", 0, null]) {
      const invalid = await resolveForestGameweek(badGw, async () => {
        throw new Error("Should not fetch for invalid gw_number");
      });
      assert.equal(invalid.ok, false);
      assert.equal(invalid.status, 400);
      assert.equal(invalid.error, "INVALID_GW_NUMBER");
    }

    // 6. Network exception
    const netErr = await resolveForestGameweek(15, async () => {
      throw new Error("ECONNRESET");
    });
    assert.equal(netErr.ok, false);
    assert.equal(netErr.status, 502);
    assert.equal(netErr.error, "GAMEWEEK_LOOKUP_FAILED");
  } finally {
    if (prevAppEnv === undefined) delete process.env.APP_ENV;
    else process.env.APP_ENV = prevAppEnv;
    if (prevUrl === undefined) delete process.env.TEST_SUPABASE_URL;
    else process.env.TEST_SUPABASE_URL = prevUrl;
    if (prevKey === undefined) delete process.env.TEST_SUPABASE_PUBLISHABLE_KEY;
    else process.env.TEST_SUPABASE_PUBLISHABLE_KEY = prevKey;
  }
});

test("renderRankingPreview displays total_fpl_points and boundary tie status", () => {
  const fs = require("node:fs");
  const path = require("node:path");
  const adminJs = fs.readFileSync(path.join(__dirname, "..", "admin", "admin.js"), "utf8");

  assert.match(adminJs, /row\.total_fpl_points/);
  assert.match(adminJs, /preview\.boundary_tie_on_primary_points/);
  assert.match(adminJs, /FPL Pts/);
  assert.match(adminJs, /Ranking Pts/);
  assert.match(adminJs, /preview\.ranking_basis/);
});

test("preview-ranking API calls only forest_preview_survival_ranking", () => {
  const fs = require("node:fs");
  const path = require("node:path");
  const handler = fs.readFileSync(path.join(__dirname, "..", "api", "admin", "forest", "preview-ranking.js"), "utf8");

  assert.match(handler, /forest_preview_survival_ranking/);
  assert.doesNotMatch(handler, /forest_generate_h2h_fixtures/);
  assert.doesNotMatch(handler, /forest_record_fpl_tiebreak_stats/);
  assert.doesNotMatch(handler, /forest_record_ranking_tie_resolution/);
});

test("renderRankingPreview handles 14 players with TOP7 and BOTTOM7 groups", () => {
  const fs = require("node:fs");
  const path = require("node:path");
  const adminJs = fs.readFileSync(path.join(__dirname, "..", "admin", "admin.js"), "utf8");

  assert.match(adminJs, /ranking\.length === 14/);
  assert.match(adminJs, /row\.group === "TOP7"/);
  assert.match(adminJs, /row\.group === "BOTTOM7"/);
  assert.match(adminJs, /top7/);
  assert.match(adminJs, /bottom7/);
});

test("preview-ranking API has no write operations", () => {
  const fs = require("node:fs");
  const path = require("node:path");
  const handler = fs.readFileSync(path.join(__dirname, "..", "api", "admin", "forest", "preview-ranking.js"), "utf8");

  assert.doesNotMatch(handler, /INSERT/i);
  assert.doesNotMatch(handler, /UPDATE/i);
  assert.doesNotMatch(handler, /DELETE/i);
  assert.doesNotMatch(handler, /generate-fixtures/i);
});
