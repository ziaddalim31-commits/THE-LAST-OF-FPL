"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://test.supabase.co";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test";

const { _test } = require("../api/_lib/forest/challenges");

test("review proposals prefill achievements without assigning a competitive winner", () => {
  const entries = [
    { id: 801, player_id: 1, achieved: null, competitive_win: null, entry_status: "ENTERED" },
    { id: 802, player_id: 2, achieved: null, competitive_win: null, entry_status: "ENTERED" }
  ];
  const playerMap = new Map([["1", "Player One"], ["2", "Player Two"]]);
  const assignment = {
    results_payload: [
      {
        entry_id: 801,
        achieved: true,
        competitive_win: false,
        evaluation_audit: { status: "REVIEW_REQUIRED", competitive_resolution: "UNRESOLVED" }
      },
      { entry_id: 802, achieved: true, competitive_win: false }
    ]
  };
  const result = _test.enrichChallengeEntries(entries, playerMap, assignment);
  assert.equal(result[0].achieved, true);
  assert.equal(result[1].achieved, true);
  assert.equal(result[0].competitive_win, false);
  assert.equal(result[1].competitive_win, false);
  assert.equal(result[0].player_name, "Player One");
});

test("persisted entry results take precedence over proposed review values", () => {
  const entries = [
    { id: 801, player_id: 1, achieved: false, competitive_win: false, entry_status: "ENTERED" }
  ];
  const result = _test.enrichChallengeEntries(entries, new Map(), {
    results_payload: [{ entry_id: 801, achieved: true, competitive_win: true }]
  });
  assert.equal(result[0].achieved, false);
  assert.equal(result[0].competitive_win, false);
});
