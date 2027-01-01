"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const migrationPath = path.join(
  __dirname, "..", "supabase", "migrations",
  "20270101130000_forest_chapter_iii_deadline_and_rewards_guards.sql"
);
const sql = fs.readFileSync(migrationPath, "utf8");
const gw18RepairMigrationPath = path.join(
  __dirname, "..", "supabase", "migrations",
  "20270101090000_gw18_bench_challenge_audited_repair.sql"
);
const gw18RepairSql = fs.readFileSync(gw18RepairMigrationPath, "utf8");

test("challenge result RPC enforces the deadline at the database boundary", () => {
  const start = sql.indexOf("create or replace function public.forest_process_challenge_results");
  const end = sql.indexOf("$function$;", start);
  const body = sql.slice(start, end);
  assert.match(body, /v_assignment\.deadline_at is null or clock_timestamp\(\) < v_assignment\.deadline_at/);
  assert.match(body, /FOREST_CHALLENGE_DEADLINE_NOT_REACHED/);
});

test("configured challenge bonus points and resources are awarded to every achiever", () => {
  const start = sql.indexOf("create or replace function public.forest_process_challenge_results");
  const end = sql.indexOf("$function$;", start);
  const body = sql.slice(start, end);
  const achievedBlock = body.slice(body.indexOf("if v_item.achieved then"), body.indexOf("if v_item.competitive_win then"));
  assert.match(achievedBlock, /reward_achievement_points/);
  assert.match(achievedBlock, /reward_bonus_points/);
  assert.match(achievedBlock, /forest_award_resource/);
  assert.match(achievedBlock, /:entry:/);
  assert.doesNotMatch(achievedBlock, /competitive_win/);
  const competitiveBlock = body.slice(body.indexOf("if v_item.competitive_win then"));
  assert.match(competitiveBlock, /reward_competitive_win_points/);
  assert.doesNotMatch(competitiveBlock, /, 3,/);
});

test("treatment closure and snapshot both enforce elapsed deadlines and valid processing timestamps", () => {
  assert.equal((sql.match(/perform public\.forest_assert_challenge_deadlines_elapsed\(p_gameweek_id\)/g) || []).length, 2);
  assert.match(sql, /a\.results_processed_at < a\.deadline_at/);
  assert.match(sql, /forest_challenge_result_corrections/);
  assert.match(sql, /FOREST_CHALLENGE_DEADLINE_OR_PROCESSING_TIME_INVALID/);
  assert.match(sql, /a\.chapter_key is distinct from 'CHAPTER_III_FOREST'/);
  assert.match(sql, /e\.result_recorded_at is null/);
  assert.match(sql, /count\(distinct \(x->>'entry_id'\)::bigint\)/);
  assert.match(sql, /competitive_win.*is true/);
  assert.match(sql, /e\.entry_status is distinct from case when/);
  assert.match(sql, /jsonb_array_elements/);
  assert.match(sql, /FOREST_CHALLENGE_SCHEDULE_MISSING/);
  assert.match(sql, /FOREST_CHALLENGE_ASSIGNMENTS_DO_NOT_MATCH_SCHEDULE/);
});

test("direct assignment result writes and finalization transitions are deadline-guarded", () => {
  assert.match(sql, /create or replace function public\.forest_guard_assignment_results_deadline/);
  assert.match(sql, /trg_forest_assignment_results_deadline/);
  assert.match(sql, /FOREST_CHALLENGE_RESULTS_IMMUTABLE/);
  assert.match(sql, /FOREST_CHALLENGE_ASSIGNMENT_IDENTITY_IMMUTABLE/);
  assert.match(sql, /FOREST_CHALLENGE_DEADLINE_IMMUTABLE/);
  assert.match(sql, /if new\\.deadline_at is distinct from old\\.deadline_at then[\\s\\S]*FOREST_CHALLENGE_DEADLINE_IMMUTABLE/);
  assert.doesNotMatch(sql, /FOREST_CHALLENGE_DEADLINE_IMMUTABLE_AFTER_PROCESSING/);
  assert.match(sql, /before update of chapter_key, gameweek_id, challenge_id, deadline_at,[\s\S]*results_idempotency_key/);
  assert.match(sql, /create or replace function public\.forest_guard_finalization_transition/);
  assert.match(sql, /perform public\.forest_assert_challenge_deadlines_elapsed\(new\.gameweek_id\)/);
  assert.match(sql, /FOREST_SNAPSHOT_INSERT_COUNT_INVALID/);
  assert.match(sql, /FOREST_H2H_CONFIRMATION_IMMUTABLE/);
  assert.match(sql, /FOREST_SNAPSHOT_TIMESTAMP_IMMUTABLE/);
  assert.match(sql, /FOREST_FINALIZATION_TIMESTAMP_STATUS_MISMATCH/);
});


test("GW18 audited correction cannot award points or Antidotes before the real deadline", () => {
  const start = gw18RepairSql.indexOf("create or replace function public.forest_repair_gw18_bench_challenge");
  const end = gw18RepairSql.indexOf("$function$;", start);
  const body = gw18RepairSql.slice(start, end);
  assert.match(body, /clock_timestamp\(\) < v_assignment\.deadline_at/);
  assert.match(body, /GW18_REPAIR_DEADLINE_NOT_REACHED/);
});


test("GW18 repair validates the exact audited achievers, not just the achiever count", () => {
  assert.match(gw18RepairSql, /player_id in \(4,15\) and achieved is distinct from false/);
  assert.match(gw18RepairSql, /player_id not in \(4,15\) and achieved is distinct from true/);
});
