"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { evaluateChallengeAssignment } = require("../api/_lib/forest/challenge-evaluator");

function makeTeam() {
  const picks = [];
  const liveElements = {};
  const elementTypes = {};
  const elementNames = {};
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
  }
  return {
    teamsByPlayerId: { "7": { picksPayload: { picks, entry_history: { event_transfers_cost: 0 } } } },
    liveElements,
    elementTypes,
    elementNames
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
