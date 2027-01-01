"use strict";

process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://example.supabase.co";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test";
process.env.FOREST_AUTOMATION_SECRET = "forest-test-secret";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  getEventDeadlineMap,
  eligiblePlayersForChallenge,
  createAssignmentsFromSchedule,
  latestValidDeadline,
  getChallengeDeadlineStatus,
  processChallenges,
  closeEligibleTreatmentWindows
} = require("../api/_lib/forest/automation")._test;

test("event deadline map rejects stale event schedules and normalizes valid deadlines", () => {
  const fresh = getEventDeadlineMap({
    event_deadlines_stale: false,
    event_deadlines: [
      { gw: 16, deadline_time: "2026-12-12T13:30:00Z" },
      { gw: 17, deadline_time: "2026-12-19T13:30:00Z" },
      { gw: "bad", deadline_time: "not-a-date" }
    ]
  });
  assert.equal(fresh.get(16), "2026-12-12T13:30:00.000Z");
  assert.equal(fresh.get(17), "2026-12-19T13:30:00.000Z");
  assert.equal(fresh.size, 2);
  assert.equal(getEventDeadlineMap({
    event_deadlines_stale: true,
    event_deadlines: [{ gw: 16, deadline_time: "2026-12-12T13:30:00Z" }]
  }).size, 0);
});

test("Forest challenge eligibility keeps all 14 survivors and limits infected-only challenges", () => {
  const states = Array.from({ length: 14 }, (_, index) => ({
    player_id: index + 1,
    infection_status: index < 8 ? "INFECTED" : index === 8 ? "MUTATED" : "CLEAN",
    survival_status: index === 13 ? "CRITICAL" : "STABLE",
    hearts: index === 13 ? 0 : 2
  }));
  assert.deepEqual(eligiblePlayersForChallenge("ALL_SURVIVORS", states),
    Array.from({ length: 14 }, (_, index) => index + 1));
  assert.deepEqual(eligiblePlayersForChallenge("INFECTED_ONLY", states),
    Array.from({ length: 9 }, (_, index) => index + 1));
  assert.throws(() => eligiblePlayersForChallenge("UNKNOWN", states),
    /FOREST_CHALLENGE_TYPE_UNSUPPORTED/);
});

test("scheduled Forest assignments are created with FPL windows and correct eligible cohorts", async () => {
  const states = Array.from({ length: 14 }, (_, index) => ({
    player_id: index + 1,
    infection_status: index < 8 ? "INFECTED" : index === 8 ? "MUTATED" : "CLEAN"
  }));
  const calls = [];
  const request = async path => {
    if (path.startsWith("gameweeks?")) {
      return [{ id: 19, gw_number: 16, chapter: "CHAPTER III — THE FOREST" }];
    }
    if (path.startsWith("forest_challenge_schedule?")) {
      return [
        { gw_number: 16, challenge_id: 3, opens_at: null, deadline_at: null },
        { gw_number: 16, challenge_id: 6, opens_at: null, deadline_at: null }
      ];
    }
    if (path.startsWith("forest_challenges?")) {
      return [
        { id: 3, challenge_type: "ALL_SURVIVORS", is_active: true },
        { id: 6, challenge_type: "INFECTED_ONLY", is_active: true }
      ];
    }
    if (path.startsWith("chapter_player_state?")) return states;
    throw new Error("UNEXPECTED_QUERY " + path);
  };
  const rpc = async (name, payload) => {
    calls.push({ name, payload });
    return { assignment_id: calls.length, entries_created: payload.p_player_ids.length };
  };

  const result = await createAssignmentsFromSchedule(19, {
    event_deadlines_stale: false,
    event_deadlines: [
      { gw: 16, deadline_time: "2026-12-12T13:30:00Z" },
      { gw: 17, deadline_time: "2026-12-19T13:30:00Z" }
    ]
  }, { dbRequest: request, callRpc: rpc });

  assert.equal(result.success, true);
  assert.equal(result.summary.errors.length, 0);
  assert.equal(calls.length, 2);
  assert.equal(calls[0].name, "forest_create_challenge_assignment");
  assert.equal(calls[0].payload.p_player_ids.length, 14);
  assert.equal(calls[1].payload.p_player_ids.length, 9);
  assert.equal(calls[0].payload.p_opens_at, "2026-12-12T13:30:00.000Z");
  assert.equal(calls[0].payload.p_deadline_at, "2026-12-19T13:30:00.000Z");
  assert.equal(calls[1].payload.p_player_ids.includes(14), false);
});

test("latest valid treatment deadline chooses the latest non-null assignment deadline", () => {
  const deadline = latestValidDeadline([
    { deadline_at: null },
    { deadline_at: "2026-12-12T13:30:00Z" },
    { deadline_at: "2026-12-13T13:30:00Z" },
    { deadline_at: "invalid" }
  ]);
  assert.equal(deadline.toISOString(), "2026-12-13T13:30:00.000Z");
});


const { evaluateChallengeAssignment } = require("../api/_lib/forest/challenge-evaluator");

function makeTeam() {
  const picks = [];
  const liveElements = {};
  const elementTypes = {};
  const elementNames = {};
  const elementPhotos = {};
  const types = [1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 1, 2, 3, 4];
  for (let index = 0; index < 15; index++) {
    const id = index + 1;
    const isCaptain = id === 10;
    const isVice = id === 11;
    picks.push({
      element: id,
      position: id,
      element_type: types[index],
      multiplier: id <= 11 ? (isCaptain ? 2 : 1) : 0,
      is_captain: isCaptain,
      is_vice_captain: isVice
    });
    liveElements[String(id)] = {
      stats: {
        total_points: id === 10 ? 12 : id === 11 ? 10 : 2,
        goals_scored: id === 10 ? 1 : 0,
        assists: id === 11 ? 1 : 0,
        clean_sheets: id === 1 || id === 2 ? 1 : 0
      }
    };
    elementTypes[String(id)] = types[index];
    elementNames[String(id)] = `Player ${id}`;
    elementPhotos[String(id)] = `https://resources.premierleague.com/premierleague/photos/players/110x140/p${1000 + id}.png`;
  }
  return {
    teamsByPlayerId: { "7": { picksPayload: { picks, entry_history: { event_transfers_cost: 0 } } } },
    liveElements,
    elementTypes,
    elementNames,
    elementPhotos
  };
}

test("challenge achievements include named, stat-backed player evidence", () => {
  const data = makeTeam();
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_PERFECT_HUNT",
    entries: [{ id: 31, player_id: 7 }],
    ...data
  });

  assert.equal(result.status, "READY");
  assert.equal(result.results[0].achieved, true);
  assert.deepEqual(
    result.results[0].achievement_evidence.players.map(player => player.name),
    ["Player 10", "Player 11"]
  );
  assert.equal(result.results[0].achievement_evidence.players[0].points, 12);
  assert.equal(result.results[0].achievement_evidence.players[0].weighted_points, 24);
  assert.equal(
    result.results[0].achievement_evidence.players[0].photo_url,
    "https://resources.premierleague.com/premierleague/photos/players/110x140/p1010.png"
  );
  assert.match(result.results[0].achievement_evidence.summary_ar, /10 نقاط/);
});

test("failed challenge entries do not receive fabricated evidence", () => {
  const data = makeTeam();
  data.liveElements["10"].stats.total_points = 5;
  data.liveElements["11"].stats.total_points = 4;
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_PERFECT_HUNT",
    entries: [{ id: 31, player_id: 7 }],
    ...data
  });

  assert.equal(result.results[0].achieved, false);
  assert.equal(result.results[0].achievement_evidence, null);
});


test("challenge results stay unprocessed until the assignment deadline has passed", async () => {
  const futureDeadline = "2027-01-02T18:30:00.000Z";
  const calls = [];
  const result = await processChallenges(21, {}, {
    now: () => Date.parse("2027-01-01T18:00:00.000Z"),
    dbRequest: async path => {
      calls.push(path);
      if (path.startsWith("forest_challenge_assignments?")) {
        return [{ id: 91, challenge_id: 4, deadline_at: futureDeadline, results_processed_at: null }];
      }
      throw new Error("Challenge details must not load before the deadline");
    },
    evaluateChallengeAssignment: () => {
      throw new Error("Evaluator must not run before the deadline");
    },
    callRpc: async () => {
      throw new Error("Results RPC must not run before the deadline");
    }
  });

  assert.deepEqual(result, [{
    assignment_id: 91,
    status: "WAITING_FOR_DEADLINE",
    deadline_at: futureDeadline
  }]);
  assert.equal(calls.length, 1);
});

test("missing or invalid challenge deadlines fail closed", () => {
  assert.equal(getChallengeDeadlineStatus(null, Date.parse("2027-01-01T18:00:00Z")), "DEADLINE_UNAVAILABLE");
  assert.equal(getChallengeDeadlineStatus("not-a-date", Date.parse("2027-01-01T18:00:00Z")), "DEADLINE_UNAVAILABLE");
  assert.equal(getChallengeDeadlineStatus("2027-01-01T18:00:00Z", Date.parse("2027-01-01T18:00:00Z")), "READY");
});

test("treatment snapshot refuses challenge results processed before their deadline", async () => {
  const calls = [];
  const outcomes = await closeEligibleTreatmentWindows([
    { id: 21, gw_number: 18 }
  ], {
    now: () => Date.parse("2027-01-01T20:00:00Z"),
    dbRequest: async path => {
      calls.push(path);
      if (path.startsWith("chapter_gameweek_finalizations?")) {
        return [{ gameweek_id: 21, status: "OPEN" }];
      }
      if (path.startsWith("forest_challenge_assignments?")) {
        return [{
          id: 91,
          challenge_id: 4,
          deadline_at: "2027-01-01T18:30:00Z",
          results_processed_at: "2026-12-31T12:50:09.605Z"
        }];
      }
      if (path.startsWith("forest_challenge_schedule?")) {
        return [{ challenge_id: 4, deadline_at: "2027-01-01T18:30:00Z" }];
      }
      throw new Error("Unexpected request: " + path);
    },
    callRpc: async name => {
      calls.push("rpc:" + name);
      throw new Error("Closure and snapshot must not run for premature results");
    }
  });

  assert.deepEqual(outcomes, [{
    gw_number: 18,
    status: "CHALLENGE_RESULTS_PROCESSED_BEFORE_DEADLINE_REVIEW_REQUIRED"
  }]);
  assert.equal(calls.some(item => String(item).startsWith("rpc:")), false);
});

test("treatment snapshot waits until all scheduled challenge results are processed", async () => {
  const calls = [];
  const outcomes = await closeEligibleTreatmentWindows([
    { id: 21, gw_number: 18 }
  ], {
    now: () => Date.parse("2027-01-02T20:00:00Z"),
    dbRequest: async path => {
      calls.push(path);
      if (path.startsWith("chapter_gameweek_finalizations?")) {
        return [{ gameweek_id: 21, status: "OPEN" }];
      }
      if (path.startsWith("forest_challenge_assignments?")) {
        return [{ id: 91, challenge_id: 4, deadline_at: "2027-01-02T18:30:00Z", results_processed_at: null }];
      }
      if (path.startsWith("forest_challenge_schedule?")) {
        return [{ challenge_id: 4, deadline_at: "2027-01-02T18:30:00Z" }];
      }
      throw new Error("Unexpected request: " + path);
    },
    callRpc: async name => {
      calls.push("rpc:" + name);
      throw new Error("Snapshot RPC must not run while results are pending");
    }
  });

  assert.deepEqual(outcomes, [{
    gw_number: 18,
    status: "WAITING_FOR_CHALLENGE_RESULTS"
  }]);
  assert.equal(calls.some(item => String(item).startsWith("rpc:")), false);
});
