"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { evaluateChallengeAssignment } = require("../api/_lib/forest/challenge-evaluator");

function makeTeam(baseId, scores = {}, options = {}) {
  const picks = [];
  const liveElements = {};
  const elementTypes = {};
  const typeByPosition = [1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 1, 2, 3, 4];

  for (let i = 0; i < 15; i++) {
    const element = baseId + i;
    const position = i + 1;
    const typeId = typeByPosition[i];
    const points = scores[position] ?? 2;
    picks.push({
      element,
      position,
      multiplier: position === 1 ? 2 : position <= 11 ? 1 : 0,
      is_captain: position === 1,
      is_vice_captain: position === 2
    });
    elementTypes[String(element)] = typeId;
    liveElements[String(element)] = {
      stats: {
        total_points: points,
        goals_scored: options.goals?.[position] || 0,
        assists: options.assists?.[position] || 0,
        clean_sheets: options.cleanSheets?.[position] || 0
      }
    };
  }

  return {
    team: {
      picksPayload: { picks, entry_history: { event_transfers_cost: options.transferCost || 0 } }
    },
    liveElements,
    elementTypes
  };
}

function combineTeams(teams) {
  const teamsByPlayerId = {};
  const liveElements = {};
  const elementTypes = {};
  for (const [playerId, baseId, scores, options] of teams) {
    const team = makeTeam(baseId, scores, options);
    teamsByPlayerId[String(playerId)] = team.team;
    Object.assign(liveElements, team.liveElements);
    Object.assign(elementTypes, team.elementTypes);
  }
  return { teamsByPlayerId, liveElements, elementTypes };
}

test("awards achievement to every achiever and competitive win to the highest tournament score", () => {
  const data = combineTeams([
    [1, 100, { 3: 11, 1: 6 }],
    [2, 200, { 3: 10, 1: 8 }]
  ]);
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_PERFECT_HUNT",
    entries: [{ id: 11, player_id: 1 }, { id: 12, player_id: 2 }],
    ...data
  });

  assert.equal(result.status, "READY");
  assert.deepEqual(result.results.map(x => x.achieved), [true, true]);
  assert.deepEqual(result.results.map(x => x.competitive_win), [false, true]);
  assert.equal(result.competitive_winner_entry_id, 12);
});

test("competitive winner tie-break uses vice-captain points before bench points", () => {
  const data = combineTeams([
    [1, 100, { 1: 5, 2: 5, 3: 11, 12: 4 }],
    [2, 200, { 1: 5, 2: 5, 3: 11, 12: 3 }]
  ]);
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_PERFECT_HUNT",
    entries: [{ id: 11, player_id: 1 }, { id: 12, player_id: 2 }],
    ...data
  });

  assert.equal(result.competitive_winner_entry_id, 11);
  assert.deepEqual(result.results.map(x => x.competitive_win), [true, false]);
});

test("unresolved competitive tie is recorded and awards no competitive win", () => {
  const data = combineTeams([
    [1, 100, { 1: 5, 2: 5, 3: 11, 12: 4 }],
    [2, 200, { 1: 5, 2: 5, 3: 11, 12: 4 }]
  ]);
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_PERFECT_HUNT",
    entries: [{ id: 11, player_id: 1 }, { id: 12, player_id: 2 }],
    ...data
  });

  assert.equal(result.status, "REVIEW_REQUIRED");
  assert.equal(result.competitive_winner_entry_id, null);
  assert.deepEqual(result.results.map(x => x.achieved), [true, true]);
  assert.deepEqual(result.results.map(x => x.competitive_win), [false, false]);
  assert.equal(result.exception.code, "COMPETITIVE_WINNER_UNRESOLVED_TIE");
  assert.deepEqual(result.exception.candidate_entry_ids, [11, 12]);
});

test("Final Predator awards achievement to all top scorers but no unique bonus on a full tie", () => {
  const data = combineTeams([
    [1, 100, { 1: 5, 2: 5 }],
    [2, 200, { 1: 5, 2: 5 }],
    [3, 300, { 1: 4, 2: 4 }]
  ]);
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_FINAL_PREDATOR",
    entries: [
      { id: 11, player_id: 1 },
      { id: 12, player_id: 2 },
      { id: 13, player_id: 3 }
    ],
    ...data
  });

  assert.deepEqual(result.results.map(x => x.achieved), [true, true, false]);
  assert.deepEqual(result.results.map(x => x.competitive_win), [false, false, false]);
  assert.equal(result.status, "REVIEW_REQUIRED");
});

test("Penalty Hunter identifies a starting-XI player from verified penalty scorer element IDs", () => {
  const data = combineTeams([
    [1, 100, {}],
    [2, 200, {}]
  ]);
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_PENALTY_HUNTER",
    entries: [{ id: 11, player_id: 1 }, { id: 12, player_id: 2 }],
    ...data,
    penaltyScorerElementIds: [103],
    penaltySourceVerified: true
  });

  assert.deepEqual(result.results.map(item => item.achieved), [true, false]);
  assert.equal(result.results[0].competitive_win, true);
  assert.equal(result.competitive_winner_entry_id, 11);
});

test("Penalty Hunter fails closed when the Premier League event feed is unverified", () => {
  const data = combineTeams([[1, 100, {}]]);
  assert.throws(() => evaluateChallengeAssignment({
    challengeCode: "THE_PENALTY_HUNTER",
    entries: [{ id: 11, player_id: 1 }],
    ...data,
    penaltyScorerElementIds: [],
    penaltySourceVerified: false
  }), /FOREST_PENALTY_DATA_UNVERIFIED/);
});

test("missing picks or live elements block evaluation", () => {
  assert.throws(() => evaluateChallengeAssignment({
    challengeCode: "THE_PERFECT_HUNT",
    entries: [{ id: 11, player_id: 1 }],
    teamsByPlayerId: {},
    liveElements: {},
    elementTypes: {}
  }), /FOREST_CHALLENGE_TEAM_MISSING/);

  const data = combineTeams([[1, 100, { 3: 11 }]]);
  delete data.liveElements["100"];
  assert.throws(() => evaluateChallengeAssignment({
    challengeCode: "THE_PERFECT_HUNT",
    entries: [{ id: 11, player_id: 1 }],
    ...data
  }), /FOREST_CHALLENGE_LIVE_ELEMENT_MISSING/);
});

test("Bench of Legends uses the combined points of all four bench players", () => {
  const data = combineTeams([
    [1, 100, { 12: 2, 13: 2, 14: 2, 15: 1 }]
  ]);
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_BENCH_OF_LEGENDS",
    entries: [{ id: 11, player_id: 1 }],
    ...data
  });

  assert.deepEqual(result.results.map(item => item.achieved), [true]);
  assert.equal(result.results[0].achievement_evidence.summary_ar,
    "مجموع نقاط اللاعبين الأربعة في الاحتياط بلغ 7 نقطة (الشرط 7)");
});

test("Bench of Legends fails when the combined bench points are below seven", () => {
  const data = combineTeams([
    [1, 100, { 12: 2, 13: 2, 14: 1, 15: 1 }]
  ]);
  const result = evaluateChallengeAssignment({
    challengeCode: "THE_BENCH_OF_LEGENDS",
    entries: [{ id: 11, player_id: 1 }],
    ...data
  });

  assert.deepEqual(result.results.map(item => item.achieved), [false]);
  assert.equal(result.results[0].achievement_evidence, null);
});


test("every remaining scheduled Forest challenge has a direct achievement-rule regression test", () => {
  const cases = [
    {
      code: "THE_INFECTED_ASSIST",
      options: { goals: { 2: 1 } }
    },
    {
      code: "THE_DOUBLE_CLEANSE",
      options: { cleanSheets: { 1: 1, 2: 1 } }
    },
    {
      code: "THE_PLAYMAKER",
      options: { assists: { 3: 1 } }
    },
    {
      code: "THE_CAPTAINS_DOMINANCE",
      scores: { 1: 14 }
    },
    {
      code: "INFECTED_HUNT",
      scores: { 3: 12 }
    },
    {
      code: "THE_BLOODLINE",
      options: { goals: { 3: 1 } }
    },
    {
      code: "THE_LAST_STAND",
      scores: { 1: 15, 2: 10, 3: 10, 4: 10, 5: 10, 6: 10, 7: 10, 8: 10, 9: 10, 10: 10, 11: 10 }
    },
    {
      code: "THE_DOUBLE_IMPACT",
      scores: { 3: 15 }
    }
  ];

  for (const item of cases) {
    const data = combineTeams([[1, 100, item.scores || {}, item.options || {}]]);
    const result = evaluateChallengeAssignment({
      challengeCode: item.code,
      entries: [{ id: 11, player_id: 1 }],
      ...data
    });
    assert.equal(result.results[0].achieved, true, item.code);
    assert.ok(result.results[0].achievement_evidence, item.code);
  }
});

test("unsupported Forest challenge codes fail closed", () => {
  const data = combineTeams([[1, 100, {}]]);
  assert.throws(() => evaluateChallengeAssignment({
    challengeCode: "NOT_A_FOREST_CHALLENGE",
    entries: [{ id: 11, player_id: 1 }],
    ...data
  }), /FOREST_CHALLENGE_CODE_UNSUPPORTED/);
});
