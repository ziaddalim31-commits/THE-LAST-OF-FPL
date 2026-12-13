"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://test.supabase.co";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test";
process.env.FOREST_AUTOMATION_SECRET = "forest-test-secret";

const FPL_LINKS = require("../data/fpl-links.json");
const automation = require("../api/_lib/forest/automation");
const {
  constantTimeEqual,
  isAuthorized,
  requireFinalLive,
  buildSyntheticFinalLive,
  getLivePlayer,
  buildH2HResults,
  buildChallengeData,
  hasCompleteScheduledAssignments,
  latestValidDeadline,
  buildFinalStandings,
  buildChallengeReviewNote,
  recordChallengeReview
} = automation._test;

test("cron authentication accepts only the configured secret", () => {
  assert.equal(isAuthorized({ headers: { "x-forest-automation-secret": "forest-test-secret" } }), true);
  assert.equal(isAuthorized({ headers: { authorization: "Bearer forest-test-secret" } }), true);
  assert.equal(isAuthorized({ headers: { "x-forest-automation-secret": "wrong" } }), false);
  assert.equal(isAuthorized({ headers: {} }), false);
  assert.equal(constantTimeEqual("abc", "abc"), true);
  assert.equal(constantTimeEqual("abc", "abcd"), false);
});

test("FPL finality requires finished event, checked data, finished fixtures and fresh data", () => {
  const payload = {
    ok: true,
    gw: 15,
    final: true,
    data_checked: true,
    fixtures_finished: true,
    stale: false
  };
  assert.equal(requireFinalLive(payload, 15), payload);
  assert.throws(() => requireFinalLive({ ...payload, fixtures_finished: false }, 15), /FPL_GAMEWEEK_NOT_FULLY_FINAL/);
  assert.throws(() => requireFinalLive({ ...payload, stale: true }, 15), /FPL_GAMEWEEK_NOT_FULLY_FINAL/);
  assert.throws(() => requireFinalLive({ ...payload, data_checked: false }, 15), /FPL_GAMEWEEK_NOT_FULLY_FINAL/);
  assert.throws(() => requireFinalLive({ ...payload, gw: 16 }, 15), /FPL_GAMEWEEK_MISMATCH/);
});

test("synthetic finality is restricted to GW15 using fully final GW14 data", () => {
  const source = {
    ok: true,
    gw: 14,
    status: "FINAL",
    final: true,
    data_checked: true,
    fixtures_finished: true,
    stale: false,
    players: { "1": { fpl_entry_id: FPL_LINKS["1"], points: 42 } }
  };
  const simulated = buildSyntheticFinalLive(source, 15, 14);
  assert.equal(simulated.gw, 15);
  assert.equal(simulated.status, "TEST_SYNTHETIC_FINAL");
  assert.equal(simulated.final, true);
  assert.equal(simulated.players["1"].points, 42);
  assert.deepEqual(simulated.simulation, {
    enabled: true,
    source_gw: 14,
    target_gw: 15,
    note: "Historical GW14 final data reused only for isolated TEST validation."
  });
  assert.throws(() => buildSyntheticFinalLive(source, 16, 14),
    /FOREST_TEST_SIMULATION_GAMEWEEK_PAIR_INVALID/);
  assert.throws(() => buildSyntheticFinalLive(source, 15, 13),
    /FOREST_TEST_SIMULATION_GAMEWEEK_PAIR_INVALID/);
  assert.throws(() => buildSyntheticFinalLive({ ...source, stale: true }, 15, 14),
    /FPL_GAMEWEEK_NOT_FULLY_FINAL/);
});

test("live player scores must match the saved FPL entry mapping and be final", () => {
  const id = "1";
  const expected = FPL_LINKS[id];
  assert.ok(expected);
  assert.equal(getLivePlayer({
    players: {
      [id]: { fpl_entry_id: expected, points: 54, stale: false, error: null }
    }
  }, id).points, 54);
  assert.throws(() => getLivePlayer({
    players: {
      [id]: { fpl_entry_id: Number(expected) + 1, points: 54, stale: false }
    }
  }, id), /FPL_PLAYER_MAPPING_OR_DATA_MISSING/);
  assert.throws(() => getLivePlayer({
    players: {
      [id]: { fpl_entry_id: expected, points: null, stale: false }
    }
  }, id), /FPL_PLAYER_SCORE_UNAVAILABLE/);
});

test("H2H result builder requires seven fixtures covering exactly fourteen cohort players", () => {
  const states = Array.from({ length: 14 }, (_, i) => ({ player_id: i + 1 }));
  const players = {};
  for (let id = 1; id <= 14; id++) {
    players[String(id)] = {
      fpl_entry_id: FPL_LINKS[String(id)],
      points: id * 3,
      stale: false,
      error: null
    };
  }
  const matches = Array.from({ length: 7 }, (_, i) => ({
    id: 100 + i,
    player_a_id: i + 1,
    player_b_id: 14 - i
  }));
  const result = buildH2HResults(matches, { players }, states);
  assert.equal(result.length, 7);
  assert.deepEqual(result[0], { match_id: 100, points_a: 3, points_b: 42 });
  assert.throws(() => buildH2HResults(matches.slice(0, 6), { players }, states), /FOREST_H2H_FIXTURE_COUNT_INVALID/);
  assert.throws(() => buildH2HResults(matches.map((m, i) => i === 6 ? { ...m, player_a_id: 1 } : m), { players }, states), /FOREST_H2H_FIXTURE_COVERAGE_INVALID/);
});

test("challenge data builder combines each assigned player's picks and live player stats", () => {
  const playerId = "1";
  const challengeData = {
    picksPayload: { picks: Array.from({ length: 15 }, (_, i) => ({ element: i + 1 })) },
    liveElements: { "1": { stats: { total_points: 5 } } },
    elementTypes: { "1": 1 }
  };
  const live = {
    penalty_source: {
      verified: true,
      penalty_scorer_element_ids: [101, 202]
    },
    players: {
      [playerId]: {
        fpl_entry_id: FPL_LINKS[playerId],
        points: 30,
        stale: false,
        error: null,
        challenge_data: challengeData
      }
    }
  };
  const data = buildChallengeData([{ id: 9, player_id: 1 }], live);
  assert.equal(data.teamsByPlayerId[playerId].picksPayload.picks.length, 15);
  assert.equal(data.liveElements["1"].stats.total_points, 5);
  assert.equal(data.elementTypes["1"], 1);
  assert.deepEqual(data.penaltyScorerElementIds, [101, 202]);
  assert.equal(data.penaltySourceVerified, true);
  assert.throws(() => buildChallengeData([{ id: 9, player_id: 2 }], live), /FPL_PLAYER_MAPPING_OR_DATA_MISSING/);
});

test("scheduled challenge coverage must match every expected challenge exactly once", () => {
  const schedule = [{ challenge_id: 21 }, { challenge_id: 22 }];
  assert.equal(hasCompleteScheduledAssignments(schedule, [
    { challenge_id: 22 }, { challenge_id: 21 }
  ]), true);
  assert.equal(hasCompleteScheduledAssignments(schedule, [
    { challenge_id: 21 }
  ]), false);
  assert.equal(hasCompleteScheduledAssignments(schedule, [
    { challenge_id: 21 }, { challenge_id: 22 }, { challenge_id: 23 }
  ]), false);
  assert.equal(hasCompleteScheduledAssignments(schedule, [
    { challenge_id: 21 }, { challenge_id: 21 }
  ]), false);
  assert.equal(hasCompleteScheduledAssignments([], []), false);
});

test("treatment window closes after the latest deadline across all next-GW challenges", () => {
  const rows = [
    { deadline_at: "2026-12-20T10:00:00.000Z" },
    { deadline_at: "2026-12-21T10:00:00.000Z" }
  ];
  assert.equal(latestValidDeadline(rows).toISOString(), "2026-12-21T10:00:00.000Z");
  assert.equal(latestValidDeadline([{ deadline_at: "invalid" }]), null);
  assert.equal(latestValidDeadline([]), null);
});

test("final Chapter III standings rank all fourteen players and preserve tied places", () => {
  const history = Array.from({ length: 14 }, (_, index) => ({
    player_id: index + 1,
    survival_points_total: index < 2 ? 30 : 30 - index
  }));
  const players = Array.from({ length: 14 }, (_, index) => ({
    id: index + 1,
    name: "Player " + (index + 1)
  }));
  const standings = buildFinalStandings(history, players);
  assert.equal(standings.length, 14);
  assert.equal(standings[0].rank, 1);
  assert.equal(standings[1].rank, 1);
  assert.equal(standings[2].rank, 3);
  assert.equal(standings[13].rank, 14);
  assert.throws(() => buildFinalStandings(history.slice(0, 13), players),
    /FOREST_FINAL_STANDINGS_INPUT_INCOMPLETE/);
});

test("unresolved competitive ties are audited without calling the reward RPC", async () => {
  const calls = { rpc: 0, review: 0 };
  const outcomes = await automation._test.processChallenges(150, {}, {
    dbRequest: async path => {
      if (path.startsWith("forest_challenge_assignments?")) {
        return [{ id: 501, challenge_id: 21, results_processed_at: null }];
      }
      if (path.startsWith("forest_challenges?")) {
        return [{ id: 21, challenge_code: "THE_PERFECT_HUNT", challenge_type: "ALL_SURVIVORS" }];
      }
      if (path.startsWith("forest_challenge_entries?")) {
        return [{ id: 701, player_id: 1 }, { id: 702, player_id: 2 }];
      }
      throw new Error("Unexpected database read: " + path);
    },
    buildChallengeData: () => ({}),
    evaluateChallengeAssignment: () => ({
      status: "REVIEW_REQUIRED",
      challenge_code: "THE_PERFECT_HUNT",
      results: [
        { entry_id: 701, achieved: true, competitive_win: false },
        { entry_id: 702, achieved: true, competitive_win: false }
      ],
      competitive_winner_entry_id: null,
      exception: {
        code: "COMPETITIVE_WINNER_UNRESOLVED_TIE",
        candidate_entry_ids: [701, 702]
      },
      scoring: { competitive_order: ["tournament_points", "vice_captain_points", "bench_points"] }
    }),
    recordChallengeReview: async (assignmentId, entries, evaluation) => {
      calls.review++;
      assert.equal(assignmentId, 501);
      assert.equal(entries.length, 2);
      assert.equal(evaluation.status, "REVIEW_REQUIRED");
      return { status: "REVIEW_REQUIRED" };
    },
    callRpc: async () => {
      calls.rpc++;
      throw new Error("Reward RPC must not run for unresolved ties");
    }
  });

  assert.equal(outcomes.length, 1);
  assert.equal(outcomes[0].status, "REVIEW_REQUIRED");
  assert.equal(calls.review, 1);
  assert.equal(calls.rpc, 0);
});

test("review audit persists proposed achievements and notes while leaving assignment unprocessed", async () => {
  const writes = [];
  const evaluation = {
    status: "REVIEW_REQUIRED",
    challenge_code: "THE_FINAL_PREDATOR",
    results: [
      { entry_id: 801, achieved: true, competitive_win: false },
      { entry_id: 802, achieved: true, competitive_win: false }
    ],
    exception: {
      code: "COMPETITIVE_WINNER_UNRESOLVED_TIE",
      candidate_entry_ids: [801, 802]
    },
    scoring: { competitive_order: ["tournament_points", "vice_captain_points", "bench_points"] }
  };
  const request = async (path, options) => {
    writes.push({ path, options });
    if (path.startsWith("forest_challenge_entries?")) {
      return [{ id: Number(path.match(/id=eq\.(\d+)/)[1]) }];
    }
    if (path.startsWith("forest_challenge_assignments?")) {
      return [{ id: 900 }];
    }
    throw new Error("Unexpected database write: " + path);
  };

  const result = await recordChallengeReview(900, [{ id: 801 }, { id: 802 }], evaluation, request);
  assert.equal(result.status, "REVIEW_REQUIRED");
  assert.equal(writes.length, 3);
  assert.match(writes[0].options.body.result_notes, /COMPETITIVE_WINNER_REVIEW/);
  assert.deepEqual(writes[2].options.body.results_payload, [
    {
      entry_id: 801,
      achieved: true,
      competitive_win: false,
      evaluation_audit: {
        status: "REVIEW_REQUIRED",
        competitive_resolution: "UNRESOLVED",
        exception: {
          code: "COMPETITIVE_WINNER_UNRESOLVED_TIE",
          candidate_entry_ids: [801, 802]
        },
        comparison_order: ["tournament_points", "vice_captain_points", "bench_points"],
        candidate_entry_ids: [801, 802],
        competitive_winner_entry_id: null
      }
    },
    { entry_id: 802, achieved: true, competitive_win: false }
  ]);
  assert.equal(Object.hasOwn(writes[2].options.body, "results_processed_at"), false);
});

test("review notes explicitly require manual resolution and no competitive bonus", () => {
  const note = JSON.parse(buildChallengeReviewNote({
    challenge_code: "THE_PERFECT_HUNT",
    exception: { code: "COMPETITIVE_WINNER_UNRESOLVED_TIE", candidate_entry_ids: [1, 2] },
    scoring: { competitive_order: ["tournament_points", "vice_captain_points", "bench_points"] }
  }));
  assert.equal(note.status, "REVIEW_REQUIRED");
  assert.equal(note.competitive_winner_entry_id, null);
  assert.deepEqual(note.exception.candidate_entry_ids, [1, 2]);
});
