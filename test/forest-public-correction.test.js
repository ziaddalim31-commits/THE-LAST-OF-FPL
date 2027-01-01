"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://test.supabase.co";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test";

const { _test } = require("../api/forest-public");

test("public Forest feed overlays audited GW18 correction by stable player ID", () => {
  const correction = {
    correction_code: "GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1",
    corrected_results: [
      { player_id: 22, achieved: true, competitive_win: true },
      { player_id: 4, achieved: false, competitive_win: false }
    ]
  };

  for (const entryId of [87, 112]) {
    assert.deepEqual(
      _test.applyAuditedCorrection({ id: entryId, player_id: 22 }, correction),
      { player_id: 22, entry_status: "ACHIEVED", achieved: true, competitive_win: true }
    );
  }

  assert.deepEqual(
    _test.applyAuditedCorrection({ id: 78, player_id: 4 }, correction),
    { player_id: 4, entry_status: "FAILED", achieved: false, competitive_win: false }
  );
});

test("public Forest feed ignores absent, unrelated, or incomplete corrections", () => {
  const entry = { id: 87, player_id: 22 };
  assert.equal(_test.applyAuditedCorrection(entry, null), null);
  assert.equal(_test.applyAuditedCorrection(entry, {
    correction_code: "OTHER_CORRECTION",
    corrected_results: [{ player_id: 22, achieved: true, competitive_win: true }]
  }), null);
  assert.equal(_test.applyAuditedCorrection(entry, {
    correction_code: "GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1",
    corrected_results: [{ player_id: 22, achieved: true }]
  }), null);
});
