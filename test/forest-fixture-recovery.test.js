"use strict";

process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://example.supabase.co";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test";
process.env.FOREST_AUTOMATION_SECRET = "forest-test-secret";

const test = require("node:test");
const assert = require("node:assert/strict");
const { hasCompleteH2HFixtures, ensureNextGameweek } =
  require("../api/_lib/forest/automation")._test;

const states = Array.from({ length: 14 }, (_, index) => ({ player_id: index + 1 }));
const fixtures = Array.from({ length: 7 }, (_, index) => ({
  id: 200 + index,
  player_a_id: index + 1,
  player_b_id: 14 - index
}));

function makeDependencies({ initialMatches = [], finalMatches = fixtures, rpcError = null } = {}) {
  const calls = [];
  let matchReads = 0;
  const request = async path => {
    calls.push({ type: "read", path });
    if (path.startsWith("chapter_gameweek_finalizations?")) return [{ status: "SNAPSHOTTED" }];
    if (path.startsWith("matches?")) {
      matchReads++;
      return matchReads === 1 ? initialMatches : finalMatches;
    }
    if (path.startsWith("chapter_player_state?")) return states;
    if (path.startsWith("forest_challenge_schedule?")) return [{ challenge_id: 31 }, { challenge_id: 32 }];
    if (path.startsWith("forest_challenge_assignments?")) {
      return [{ id: 501, challenge_id: 31 }, { id: 502, challenge_id: 32 }];
    }
    throw new Error("Unexpected read: " + path);
  };
  const rpc = async name => {
    calls.push({ type: "rpc", name });
    if (rpcError) throw rpcError;
    return { created: 7 };
  };
  const createAssignments = async () => {
    calls.push({ type: "assignments" });
    return { success: true, summary: { errors: [], created: [] } };
  };
  return {
    calls,
    dependencies: {
      dbRequest: request,
      callRpc: rpc,
      loadGameweek: async number => ({ id: 77, gw_number: number, chapter: "CHAPTER III — THE FOREST" }),
      createAssignmentsFromSchedule: createAssignments
    }
  };
}

test("complete Forest fixtures cover the fourteen-player cohort exactly once", () => {
  assert.equal(hasCompleteH2HFixtures(fixtures, states), true);
  assert.equal(hasCompleteH2HFixtures(fixtures.slice(0, 6), states), false);
  assert.equal(hasCompleteH2HFixtures(fixtures.map((row, index) =>
    index === 6 ? { ...row, player_a_id: 1 } : row), states), false);
  assert.equal(hasCompleteH2HFixtures(fixtures.map((row, index) =>
    index === 6 ? { ...row, player_b_id: 99 } : row), states), false);
  assert.equal(hasCompleteH2HFixtures(fixtures, states.slice(0, 13)), false);
});

test("next gameweek creates missing fixtures and verifies all fourteen players", async () => {
  const { calls, dependencies } = makeDependencies({ initialMatches: [] });
  const result = await ensureNextGameweek({ id: 76, gw_number: 16 }, {}, dependencies);
  assert.equal(result.next_gw, 17);
  assert.equal(result.verified_fixture_count, 7);
  assert.equal(result.verified_player_count, 14);
  assert.equal(calls.filter(call => call.type === "rpc").length, 1);
  assert.equal(calls.filter(call => call.type === "assignments").length, 1);
});

test("existing complete fixtures are reused without calling the generator again", async () => {
  const { calls, dependencies } = makeDependencies({
    initialMatches: fixtures,
    finalMatches: fixtures
  });
  const result = await ensureNextGameweek({ id: 76, gw_number: 16 }, {}, dependencies);
  assert.equal(result.fixtures.status, "ALREADY_PRESENT");
  assert.equal(calls.filter(call => call.type === "rpc").length, 0);
  assert.equal(result.verified_player_count, 14);
});

test("partial or invalid fixtures stop the workflow before challenge assignments", async () => {
  const { calls, dependencies } = makeDependencies({
    initialMatches: [],
    finalMatches: fixtures.slice(0, 6)
  });
  await assert.rejects(
    ensureNextGameweek({ id: 76, gw_number: 16 }, {}, dependencies),
    /FOREST_NEXT_GAMEWEEK_FIXTURES_INCOMPLETE_OR_INVALID/
  );
  assert.equal(calls.filter(call => call.type === "assignments").length, 0);
});

test("a concurrent idempotent fixture generation is recovered by re-reading the database", async () => {
  const { calls, dependencies } = makeDependencies({
    initialMatches: [],
    finalMatches: fixtures,
    rpcError: new Error("duplicate or concurrent request")
  });
  const result = await ensureNextGameweek({ id: 76, gw_number: 16 }, {}, dependencies);
  assert.equal(result.fixtures.status, "RECOVERED_AFTER_CONCURRENT_GENERATION");
  assert.equal(result.verified_fixture_count, 7);
  assert.equal(calls.filter(call => call.type === "assignments").length, 1);
});

test("next gameweek remains blocked until the previous snapshot is complete", async () => {
  const { calls, dependencies } = makeDependencies();
  dependencies.dbRequest = async path => {
    calls.push({ type: "read", path });
    if (path.startsWith("chapter_gameweek_finalizations?")) return [{ status: "TREATMENT_CLOSED" }];
    throw new Error("No further reads are expected");
  };
  const result = await ensureNextGameweek({ id: 76, gw_number: 16 }, {}, dependencies);
  assert.equal(result.status, "WAITING_FOR_TREATMENT_WINDOW");
  assert.equal(calls.filter(call => call.type === "rpc").length, 0);
});
