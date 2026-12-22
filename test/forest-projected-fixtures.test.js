"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { projectForestMatchups } = require("../forest-projected-fixtures");

function players(overrides = {}) {
  return Array.from({ length: 14 }, (_, index) => {
    const id = index + 1;
    return { player_id: id, name: "Player " + id, survival_points: overrides[id] ?? (140 - index * 10) };
  });
}
function weeks(extra = []) {
  return [{ gw_number: 16, is_complete: true, matches: extra }];
}

test("projects seven complete pairings from the exact 14-player cohort", () => {
  const result = projectForestMatchups(players(), weeks(), 17);
  assert.equal(result.status, "PROJECTED");
  assert.equal(result.matches.length, 7);
  assert.equal(new Set(result.matches.flatMap((m) => [m.player_a_id, m.player_b_id])).size, 14);
  assert.ok(result.matches.every((m) => m.status === "PROJECTED"));
});

test("avoids previous opponents when a zero-repeat pairing exists", () => {
  const history = [{ status: "COMPLETED", player_a_id: 1, player_b_id: 8, points_a: 10, points_b: 8 }];
  const result = projectForestMatchups(players(), weeks(history), 17);
  assert.equal(result.status, "PROJECTED");
  assert.equal(result.repeat_pair_count, 0);
  assert.ok(!result.matches.some((m) => m.player_a_id === 1 && m.player_b_id === 8));
});

test("counts every previously registered fixture as a repeat, even if not completed", () => {
  const history = [{ status: "PENDING", player_a_id: 1, player_b_id: 8, points_a: null, points_b: null }];
  const result = projectForestMatchups(players(), weeks(history), 17);
  assert.equal(result.status, "PROJECTED");
  assert.equal(result.repeat_pair_count, 0);
  assert.ok(!result.matches.some((m) =>
    (m.player_a_id === 1 && m.player_b_id === 8) ||
    (m.player_a_id === 8 && m.player_b_id === 1)
  ));
});

test("suppresses projection when the TOP7/BOTTOM7 boundary needs hidden tie-break data", () => {
  const values = players();
  values[6].survival_points = 80;
  values[7].survival_points = 80;
  values[6].name = "Player 7";
  values[7].name = "Player 8";
  const result = projectForestMatchups(values, weeks(), 17);
  assert.deepEqual(result, { status: "UNAVAILABLE", reason: "BOUNDARY_TIE_REQUIRES_OFFICIAL_TIEBREAK" });
});

test("does not project before the previous gameweek is completed", () => {
  const result = projectForestMatchups(players(), [{ gw_number: 16, is_complete: false, matches: [] }], 17);
  assert.equal(result.reason, "PREVIOUS_GAMEWEEK_NOT_COMPLETE");
});

test("rejects incomplete or duplicate cohorts", () => {
  assert.equal(projectForestMatchups(players().slice(0, 13), weeks(), 17).status, "UNAVAILABLE");
  const duplicate = players();
  duplicate[13].player_id = 1;
  assert.equal(projectForestMatchups(duplicate, weeks(), 17).reason, "INVALID_COHORT");
});

test("uses completed H2H scores as the FPL-points tie-break", () => {
  const values = players({ 7: 80, 8: 80 });
  const history = [
    { status: "COMPLETED", player_a_id: 8, player_b_id: 1, points_a: 12, points_b: 4 }
  ];
  const result = projectForestMatchups(values, weeks(history), 17);
  assert.equal(result.status, "PROJECTED");
  assert.ok(result.matches.some((m) => m.player_a_id === 8), "higher FPL points moves rank 8 into TOP7");
  assert.ok(result.matches.some((m) => m.player_b_id === 7), "lower FPL points moves rank 7 into BOTTOM7");
});


test("Preview demo requires the exact Preview alias and explicit query flag", () => {
  const { isProjectionDemoEnabled } = require("../forest-projected-fixtures");
  assert.equal(isProjectionDemoEnabled({
    hostname: "the-last-of-fpl-git-feat-early-projecte-668266-ziaddalim31-6097.vercel.app",
    search: "?preview_projected=1"
  }), true);
  assert.equal(isProjectionDemoEnabled({
    hostname: "the-last-of-fpl.vercel.app",
    search: "?preview_projected=1"
  }), false);
  assert.equal(isProjectionDemoEnabled({
    hostname: "the-last-of-fpl-git-feat-early-projecte-668266-ziaddalim31-6097.vercel.app",
    search: ""
  }), false);
});
