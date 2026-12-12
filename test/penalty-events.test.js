"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  isSuccessfulPenaltyGoal,
  collectPenaltyPlayerIds,
  parsePremierLeagueKickoff,
  hasCompleteMatchEventCoverage,
  matchFixturesToPremierLeague,
  getPenaltyScorerElementIds
} = require("../api/_lib/forest/penalty-events");

test("recognizes a scored penalty and excludes missed, saved, and own goals", () => {
  assert.equal(isSuccessfulPenaltyGoal({
    type: "Goal",
    description: "Penalty",
    playerId: 123
  }), true);
  assert.equal(isSuccessfulPenaltyGoal({
    goalType: "Penalty",
    playerId: 123
  }), true);
  assert.equal(isSuccessfulPenaltyGoal({
    type: "Penalty Missed",
    playerId: 123
  }), false);
  assert.equal(isSuccessfulPenaltyGoal({
    type: "Goal",
    penalty: true,
    ownGoal: true,
    playerId: 123
  }), false);
  assert.equal(isSuccessfulPenaltyGoal({
    type: "Penalty Saved",
    playerId: 123
  }), false);
  assert.deepEqual(collectPenaltyPlayerIds({
    homeTeam: {
      goals: [
        { goalType: "Penalty", playerId: 123 },
        { goalType: "Goal", playerId: 456 }
      ]
    },
    awayTeam: { goals: [] }
  }), [123]);
  assert.equal(hasCompleteMatchEventCoverage({
    homeTeam: { goals: [] }, awayTeam: { goals: [] }
  }), true);
  assert.equal(hasCompleteMatchEventCoverage({
    homeTeam: { goals: [] }, awayTeam: {}
  }), false);
  assert.equal(
    parsePremierLeagueKickoff("2025-12-20 15:00:00"),
    Date.parse("2025-12-20T15:00:00.000Z")
  );
});

test("matches FPL fixtures to Premier League fixtures by official team IDs and kickoff", () => {
  const fixtures = [{
    id: 7,
    team_h: 1,
    team_a: 2,
    kickoff_time: "2026-12-12T15:00:00.000Z"
  }];
  const teams = [
    { id: 1, code: 3 },
    { id: 2, code: 14 }
  ];
  const matches = [{
    matchId: 999,
    kickoff: "2026-12-12 15:00:00",
    period: "FullTime",
    homeTeam: { id: 3 },
    awayTeam: { id: 14 }
  }];
  assert.equal(matchFixturesToPremierLeague(fixtures, teams, matches)[0].match_id, 999);
  assert.throws(() => matchFixturesToPremierLeague(fixtures, teams, []),
    /PENALTY_SOURCE_MATCH_MAPPING_AMBIGUOUS/);
  assert.throws(() => matchFixturesToPremierLeague(fixtures, teams, [{
    matchId: 1000,
    kickoff: "2026-12-12 15:00:00",
    period: "SecondHalf",
    homeTeam: { id: 3 },
    awayTeam: { id: 14 }
  }]), /PENALTY_SOURCE_MATCH_MAPPING_AMBIGUOUS/);
});

test("official Premier League event lookup returns FPL element IDs only after full fixture coverage", async () => {
  const fixtures = [{
    id: 7,
    team_h: 1,
    team_a: 2,
    kickoff_time: "2026-12-12T15:00:00.000Z"
  }];
  const teams = [
    { id: 1, code: 3 },
    { id: 2, code: 14 }
  ];
  const elements = [{ id: 10, code: 12345 }];
  const responses = [
    {
      data: [{
        matchId: 999,
        kickoff: "2026-12-12 15:00:00",
        period: "FullTime",
        homeTeam: { id: 3 },
        awayTeam: { id: 14 }
      }]
    },
    {
      homeTeam: {
        goals: [{ goalType: "Penalty", playerId: 12345 }]
      },
      awayTeam: { goals: [] }
    }
  ];
  const fetchImpl = async () => ({
    ok: true,
    status: 200,
    json: async () => responses.shift()
  });
  const result = await getPenaltyScorerElementIds({
    fixtures, teams, elements, fetchImpl, deadline: Date.now() + 10000
  });
  assert.equal(result.verified, true);
  assert.equal(result.matched_fixtures, 1);
  assert.deepEqual(result.penalty_scorer_element_ids, [10]);
});

test("official event source fails closed when match events cannot be fetched", async () => {
  const fixtures = [{
    id: 7,
    team_h: 1,
    team_a: 2,
    kickoff_time: "2026-12-12T15:00:00.000Z"
  }];
  const teams = [{ id: 1, code: 3 }, { id: 2, code: 14 }];
  const responses = [{
    data: [{
      matchId: 999,
      kickoff: "2026-12-12 15:00:00",
      period: "FullTime",
      homeTeam: { id: 3 },
      awayTeam: { id: 14 }
    }]
  }];
  const fetchImpl = async () => {
    if (responses.length) return { ok: true, json: async () => responses.shift() };
    return { ok: false, status: 503, json: async () => ({}) };
  };
  const result = await getPenaltyScorerElementIds({
    fixtures, teams, elements: [{ id: 10, code: 12345 }],
    fetchImpl, deadline: Date.now() + 10000
  });
  assert.equal(result.verified, false);
  assert.match(result.error, /PENALTY_SOURCE_HTTP_503/);
  assert.deepEqual(result.penalty_scorer_element_ids, []);
});
