"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const migrationPath = path.join(
  __dirname, "..", "supabase", "migrations",
  "20270101150000_forest_historical_challenge_bonus_repair.sql"
);
const sql = fs.readFileSync(migrationPath, "utf8");

test("historical bonus repair is allowlisted to the three audited Chapter III assignments", () => {
  assert.match(sql, /v_gameweek\.gw_number = 15 and v_challenge\.challenge_code = 'THE_PERFECT_HUNT'/);
  assert.match(sql, /v_gameweek\.gw_number = 16 and v_challenge\.challenge_code = 'THE_PLAYMAKER'/);
  assert.match(sql, /v_gameweek\.gw_number = 17 and v_challenge\.challenge_code = 'INFECTED_HUNT'/);
  assert.match(sql, /FOREST_HISTORICAL_CORRECTION_ASSIGNMENT_NOT_ALLOWLISTED/);
});

test("historical bonus repair verifies the stored evidence and exact expected missing totals", () => {
  assert.match(sql, /competitive_resolution/);
  assert.match(sql, /evaluation_audit/);
  assert.match(sql, /FOREST_HISTORICAL_CORRECTION_ENTRY_MISMATCH/);
  assert.match(sql, /v_total_points <> 52/);
  assert.match(sql, /v_total_points <> 22/);
  assert.match(sql, /v_total_points <> 32/);
});

test("historical bonus repair is append-only, idempotent, and does not grant resources", () => {
  assert.match(sql, /assignment_id bigint not null unique references public\.forest_challenge_assignments/);
  assert.match(sql, /idempotent/);
  assert.match(sql, /FOREST_HISTORICAL_CHALLENGE_CORRECTION_APPEND_ONLY/);
  assert.match(sql, /resource_proposals/);
  assert.doesNotMatch(sql, /forest_award_resource\s*\(/i);
  assert.doesNotMatch(sql, /update public\.chapter_player_state/i);
  assert.doesNotMatch(sql, /update public\.chapter_player_gameweek_history/i);
  assert.doesNotMatch(sql, /update public\.matches/i);
});

test("the repair only appends missing bonus points to the ledger", () => {
  assert.match(sql, /insert into public\.survival_points_ledger/);
  assert.match(sql, /CHALLENGE_COMPETITIVE_BONUS/);
  assert.match(sql, /forest:historical-challenge-bonus-correction:/);
  assert.doesNotMatch(sql, /delete from public\.survival_points_ledger/i);
  assert.doesNotMatch(sql, /update public\.survival_points_ledger/i);
});
