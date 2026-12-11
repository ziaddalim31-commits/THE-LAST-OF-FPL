"use strict";

// P1 — Chapter III official Forest ranking (pure logic in forest-ranking.js).
// Order: Survival Points desc, then Hearts desc; equal SP+Hearts share a
// rank (1, 2, 2, 4). Exactly the 14-player cohort or null (no partial
// ranking, no Chapter II fallback). 0 hearts stays ranked.

const test = require("node:test");
const assert = require("node:assert/strict");

const { computeForestRanking, buildRankMap } = require("../forest-ranking");

function player(id, survival_points, hearts, extra = {}) {
  return {
    player_id: id,
    name: `Player ${id}`,
    survival_status: "STABLE",
    infection_status: "CLEAN",
    hearts,
    medkits: 0,
    antidotes: 0,
    pending_antidotes: 0,
    critical_h2h_wins: 0,
    survival_points,
    ...extra
  };
}

function cohort(overrides = {}) {
  // Default: ids 1..14 with strictly decreasing SP (140, 130, ... 10), 3 hearts.
  return Array.from({ length: 14 }, (_, i) => {
    const id = i + 1;
    const o = overrides[id] || {};
    return player(id, o.sp !== undefined ? o.sp : 140 - i * 10, o.hearts !== undefined ? o.hearts : 3, o.extra || {});
  });
}

test("more Survival Points ranks ahead even with fewer hearts", () => {
  const ranked = computeForestRanking(cohort({
    1: { sp: 50, hearts: 3 },
    2: { sp: 60, hearts: 0 }
  }));
  assert.ok(ranked);
  const byId = new Map(ranked.map((e) => [e.id, e]));
  assert.equal(byId.get(2).survival_points, 60);
  assert.ok(byId.get(2).rank < byId.get(1).rank, "60 SP / 0 hearts must outrank 50 SP / 3 hearts");
  assert.ok(ranked.findIndex((e) => e.id === 2) < ranked.findIndex((e) => e.id === 1));
});

function lowRest(fromId, sp = 0, hearts = 0) {
  const overrides = {};
  for (let id = fromId; id <= 14; id++) overrides[id] = { sp, hearts };
  return overrides;
}

test("on equal SP, more hearts ranks ahead", () => {
  const ranked = computeForestRanking(cohort({
    1: { sp: 100, hearts: 1 },
    2: { sp: 100, hearts: 3 },
    ...lowRest(3)
  }));
  const byId = new Map(ranked.map((e) => [e.id, e]));
  assert.ok(byId.get(2).rank < byId.get(1).rank);
  assert.equal(byId.get(2).rank, 1);
});

test("equal SP and hearts share a rank (1, 2, 2, 4 pattern)", () => {
  const ranked = computeForestRanking(cohort({
    1: { sp: 120, hearts: 3 },
    2: { sp: 100, hearts: 2 },
    3: { sp: 100, hearts: 2 },
    4: { sp: 90, hearts: 3 },
    ...lowRest(5)
  }));
  const byId = new Map(ranked.map((e) => [e.id, e]));
  assert.equal(byId.get(1).rank, 1);
  assert.equal(byId.get(2).rank, 2);
  assert.equal(byId.get(3).rank, 2);
  assert.equal(byId.get(4).rank, 4, "rank after a shared rank skips the tied slots");

  const ranks = buildRankMap(cohort({
    1: { sp: 120, hearts: 3 },
    2: { sp: 100, hearts: 2 },
    3: { sp: 100, hearts: 2 },
    4: { sp: 90, hearts: 3 },
    ...lowRest(5)
  }));
  assert.equal(ranks.get("2"), 2);
  assert.equal(ranks.get("3"), 2);
  assert.equal(ranks.get("4"), 4);
});

test("no player outside the 14-player cohort is ranked (exact-14 gate)", () => {
  assert.equal(computeForestRanking(cohort().slice(0, 13)), null, "13 players -> null");
  assert.equal(computeForestRanking([...cohort(), player(99, 999, 3)]), null, "15 players -> null");
  assert.equal(computeForestRanking(null), null);
  assert.equal(computeForestRanking("not-an-array"), null);

  const duplicate = cohort();
  duplicate[13] = player(1, 5, 1);
  assert.equal(computeForestRanking(duplicate), null, "duplicate id -> null");

  const withBadId = cohort();
  withBadId[13] = { name: "No id", hearts: 2, survival_points: 5 };
  assert.equal(computeForestRanking(withBadId), null, "missing id -> null");

  assert.equal(buildRankMap(cohort().slice(0, 13)).size, 0);
});

test("a player with 0 hearts stays in the ranking (no elimination)", () => {
  const ranked = computeForestRanking(cohort({
    14: { sp: 10, hearts: 0 }
  }));
  assert.ok(ranked);
  assert.equal(ranked.length, 14);
  const last = ranked[13];
  assert.equal(last.id, 14);
  assert.equal(last.hearts, 0);
  assert.equal(last.rank, 14);
  assert.ok(buildRankMap(cohort({ 14: { sp: 10, hearts: 0 } })).has("14"));
});

test("legacy Chapter II fields never affect Forest ranking or exclusion", () => {
  const ranked = computeForestRanking(cohort({
    1: { sp: 200, hearts: 3, extra: { status: "ELIMINATED", is_infected: true, fpl_points: 0, h2h_wins: 0 } },
    2: { sp: 190, hearts: 3, extra: { status: "SAFE", is_infected: false, fpl_points: 999, h2h_wins: 99 } }
  }));
  const byId = new Map(ranked.map((e) => [e.id, e]));
  assert.equal(byId.get(1).rank, 1, "ELIMINATED legacy status must not demote/exclude");
  assert.equal(byId.get(2).rank, 2, "high legacy FPL/H2H must not break SP order");
});

test("input cohort is not mutated (historical/public data untouched)", () => {
  const input = cohort({ 1: { sp: 1, hearts: 0 } });
  const before = input.map((p) => ({ ...p }));
  const ranked = computeForestRanking(input);
  assert.ok(ranked);
  assert.deepEqual(input, before);
  assert.ok(ranked !== input);
  assert.ok(!("rank" in input[0]), "rank is added only to returned copies");
});

test("missing/invalid SP and hearts normalize safely", () => {
  const input = cohort();
  input[0] = player(1, undefined, undefined);
  input[0].survival_points = "not-a-number";
  input[0].hearts = 99;
  const ranked = computeForestRanking(input);
  assert.ok(ranked);
  const first = ranked.find((e) => e.id === 1);
  assert.equal(first.survival_points, 0);
  assert.equal(first.hearts, 3, "hearts clamp to max 3");
});
