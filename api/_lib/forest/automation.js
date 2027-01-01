"use strict";

// Scheduled Chapter III Forest orchestration endpoint.
// Protected by a dedicated cron secret; it does not accept browser admin JWTs.
// Every write is delegated to existing transactional, idempotent Supabase RPCs.

const crypto = require("crypto");
const { requireAppEnv } = require("../env");
const { serviceRoleHeaders } = require("../supabase-headers");
const { invokeLiveHandler } = require("../invoke-live-handler");
const liveHandler = require("../../live");
const FPL_LINKS = require("../../../data/fpl-links.json");
const { evaluateChallengeAssignment } = require("./challenge-evaluator");

const APP_ENV = requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;
if (!SERVICE_ROLE_KEY) throw new Error("SERVICE_ROLE_KEY_REQUIRED");
const CHAPTER = "CHAPTER III — THE FOREST";
const CHAPTER_KEY = "CHAPTER_III_FOREST";
const ACTOR = "FPL_AUTOMATION";

function send(res, status, body) {
  return res.status(status).json(body);
}

function constantTimeEqual(left, right) {
  const a = Buffer.from(String(left || ""));
  const b = Buffer.from(String(right || ""));
  return a.length === b.length && a.length > 0 && crypto.timingSafeEqual(a, b);
}

function isAuthorized(req) {
  const expected = process.env.FOREST_AUTOMATION_SECRET;
  if (!expected) return false;
  const header = req.headers["x-forest-automation-secret"];
  const authorization = String(req.headers.authorization || "");
  const bearer = authorization.startsWith("Bearer ") ? authorization.slice(7).trim() : "";
  return constantTimeEqual(header, expected) || constantTimeEqual(bearer, expected);
}

async function dbRequest(path, options = {}) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    method: options.method || "GET",
    headers: serviceRoleHeaders(SERVICE_ROLE_KEY, {
      "Content-Type": "application/json",
      ...(options.headers || {})
    }),
    body: options.body ? JSON.stringify(options.body) : undefined
  });
  const data = await response.json().catch(() => null);
  if (!response.ok) {
    const error = new Error("FOREST_DATABASE_REQUEST_FAILED");
    error.status = response.status;
    error.detail = data;
    throw error;
  }
  return data;
}

async function callRpc(name, payload) {
  return dbRequest(`rpc/${name}`, {
    method: "POST",
    body: payload
  });
}

function parseBody(req) {
  if (req.body && typeof req.body === "object") return req.body;
  if (typeof req.body === "string" && req.body.trim()) return JSON.parse(req.body);
  return {};

}

function requireFinalLive(payload, gwNumber) {
  if (!payload || payload.ok !== true) {
    throw new Error(`FPL_LIVE_UNAVAILABLE_GW${gwNumber}`);
  }
  if (Number(payload.gw) !== Number(gwNumber)) throw new Error("FPL_GAMEWEEK_MISMATCH");
  if (payload.final !== true || payload.data_checked !== true ||
      payload.fixtures_finished !== true || payload.stale === true) {
    const error = new Error("FPL_GAMEWEEK_NOT_FULLY_FINAL");
    error.detail = {
      gw: payload.gw,
      status: payload.status,
      final: payload.final,
      data_checked: payload.data_checked,
      fixtures_finished: payload.fixtures_finished,
      stale: payload.stale,
      unfinished_fixtures_count: payload.unfinished_fixtures_count
    };
    throw error;
  }
  return payload;
}

async function loadGameweek(gwNumber) {
  const rows = await dbRequest(
    `gameweeks?select=id,gw_number,chapter,status&gw_number=eq.${Number(gwNumber)}`
  );
  if (!Array.isArray(rows) || rows.length !== 1) throw new Error("FOREST_GAMEWEEK_NOT_UNIQUE");
  const gameweek = rows[0];
  if (gameweek.chapter !== CHAPTER || Number(gameweek.gw_number) < 15 || Number(gameweek.gw_number) > 22) {
    throw new Error("FOREST_GAMEWEEK_OUTSIDE_CHAPTER_III");
  }
  return gameweek;
}

async function markGameweekCompleted(gameweek) {
  const status = String(gameweek.status || "").toUpperCase();
  if (status === "COMPLETED") return { changed: false };
  if (!["PENDING", "IN_PROGRESS"].includes(status)) {
    throw new Error("FOREST_GAMEWEEK_STATUS_NOT_COMPLETABLE");
  }
  const rows = await dbRequest(
    `gameweeks?select=id,gw_number,status&id=eq.${gameweek.id}&status=eq.${encodeURIComponent(status)}`,
    {
      method: "PATCH",
      headers: { Prefer: "return=representation" },
      body: { status: "COMPLETED" }
    }
  );
  if (Array.isArray(rows) && rows.length === 1) return { changed: true };
  const current = await loadGameweek(gameweek.gw_number);
  if (String(current.status).toUpperCase() === "COMPLETED") return { changed: false, idempotent: true };
  throw new Error("FOREST_GAMEWEEK_STATUS_RACE");
}

function getLivePlayer(live, playerId) {
  const player = live.players && live.players[String(playerId)];
  const expectedEntryId = FPL_LINKS[String(playerId)];
  if (!player || !expectedEntryId || Number(player.fpl_entry_id) !== Number(expectedEntryId)) {
    throw new Error(`FPL_PLAYER_MAPPING_OR_DATA_MISSING_${playerId}`);
  }
  if (player.stale === true || player.points === null || !Number.isInteger(Number(player.points)) || player.error) {
    throw new Error(`FPL_PLAYER_SCORE_UNAVAILABLE_${playerId}`);
  }
  return player;
}

function buildH2HResults(matches, live, states) {
  if (!Array.isArray(matches) || matches.length !== 7) throw new Error("FOREST_H2H_FIXTURE_COUNT_INVALID");
  if (!Array.isArray(states) || states.length !== 14) throw new Error("FOREST_COHORT_COUNT_INVALID");

  const cohort = new Set(states.map(row => String(row.player_id)));
  const seen = new Set();
  return matches.map(match => {
    const a = String(match.player_a_id);
    const b = String(match.player_b_id);
    if (a === b || !cohort.has(a) || !cohort.has(b) || seen.has(a) || seen.has(b)) {
      throw new Error("FOREST_H2H_FIXTURE_COVERAGE_INVALID");
    }
    seen.add(a);
    seen.add(b);
    const playerA = getLivePlayer(live, a);
    const playerB = getLivePlayer(live, b);
    return {
      match_id: Number(match.id),
      points_a: Number(playerA.points),
      points_b: Number(playerB.points)
    };
  });
}

function buildChallengeData(entries, live) {
  const teamsByPlayerId = {};
  const liveElements = {};
  const elementTypes = {};
  const elementNames = {};
  const elementPhotos = {};

  for (const entry of entries) {
    const playerId = String(entry.player_id);
    const player = getLivePlayer(live, playerId);
    const data = player.challenge_data;
    if (!data || !data.picksPayload || !data.liveElements || !data.elementTypes) {
      throw new Error(`FOREST_CHALLENGE_PLAYER_DATA_INCOMPLETE_${playerId}`);
    }
    teamsByPlayerId[playerId] = { picksPayload: data.picksPayload };
    Object.assign(liveElements, data.liveElements);
    Object.assign(elementTypes, data.elementTypes);
    Object.assign(elementNames, data.elementNames || {});
    Object.assign(elementPhotos, data.elementPhotos || {});
  }
  const penaltySource = live.penalty_source || {};
  return {
    teamsByPlayerId,
    liveElements,
    elementTypes,
    elementNames,
    elementPhotos,
    penaltyScorerElementIds: Array.isArray(penaltySource.penalty_scorer_element_ids)
      ? penaltySource.penalty_scorer_element_ids
      : null,
    penaltySourceVerified: penaltySource.verified === true
  };
}

function hasCompleteScheduledAssignments(scheduleRows, assignments) {
  if (!Array.isArray(scheduleRows) || scheduleRows.length === 0 || !Array.isArray(assignments)) return false;
  const expected = scheduleRows.map(row => Number(row.challenge_id)).sort((a, b) => a - b);
  const actual = assignments.map(row => Number(row.challenge_id)).sort((a, b) => a - b);
  if (expected.some(id => !Number.isSafeInteger(id) || id <= 0)) return false;
  if (new Set(expected).size !== expected.length || new Set(actual).size !== actual.length) return false;
  return expected.length === actual.length && expected.every((id, index) => id === actual[index]);
}

async function getScheduledChallengesByGameweek() {
  const rows = await dbRequest(
    `forest_challenge_schedule?select=gw_number,challenge_id&gw_number=gte.15&gw_number=lte.22&order=gw_number.asc,challenge_id.asc`
  );
  const map = new Map();
  for (const row of Array.isArray(rows) ? rows : []) {
    const gw = Number(row.gw_number);
    if (!map.has(gw)) map.set(gw, []);
    map.get(gw).push(row);
  }
  return map;
}

function getChallengeDeadlineStatus(deadlineAt, now = Date.now()) {
  if (deadlineAt === null || deadlineAt === undefined || String(deadlineAt).trim() === "") {
    return "DEADLINE_UNAVAILABLE";
  }
  const deadline = new Date(deadlineAt).getTime();
  if (!Number.isFinite(deadline)) return "DEADLINE_UNAVAILABLE";
  return Number(now) < deadline ? "WAITING_FOR_DEADLINE" : "READY";
}

function buildChallengeReviewNote(evaluation) {
  return JSON.stringify({
    type: "COMPETITIVE_WINNER_REVIEW",
    status: "REVIEW_REQUIRED",
    challenge_code: evaluation.challenge_code,
    exception: evaluation.exception,
    comparison_order: evaluation.scoring?.competitive_order || [],
    competitive_winner_entry_id: null
  });
}

async function recordChallengeReview(assignmentId, entries, evaluation, request = dbRequest) {
  const evaluationAudit = {
    status: "REVIEW_REQUIRED",
    competitive_resolution: "UNRESOLVED",
    exception: evaluation.exception || null,
    comparison_order: evaluation.scoring?.competitive_order || [],
    candidate_entry_ids: evaluation.exception?.candidate_entry_ids || [],
    competitive_winner_entry_id: null
  };
  const resultPayload = evaluation.results.map((item, index) => ({
    entry_id: Number(item.entry_id),
    achieved: item.achieved === true,
    competitive_win: false,
    ...(index === 0 ? { evaluation_audit: evaluationAudit } : {})
  }));
  const note = buildChallengeReviewNote(evaluation);
  for (const entry of entries) {
    const updated = await request(
      `forest_challenge_entries?id=eq.${Number(entry.id)}&assignment_id=eq.${Number(assignmentId)}`,
      { method: "PATCH", headers: { Prefer: "return=representation" }, body: { result_notes: note } }
    );
    if (!Array.isArray(updated) || updated.length !== 1) throw new Error("FOREST_CHALLENGE_REVIEW_ENTRY_AUDIT_FAILED");
  }
  const updatedAssignment = await request(
    `forest_challenge_assignments?id=eq.${Number(assignmentId)}`,
    { method: "PATCH", headers: { Prefer: "return=representation" }, body: { results_payload: resultPayload } }
  );
  if (!Array.isArray(updatedAssignment) || updatedAssignment.length !== 1) throw new Error("FOREST_CHALLENGE_REVIEW_ASSIGNMENT_AUDIT_FAILED");
  return { status: "REVIEW_REQUIRED", exception: evaluation.exception };
}

async function processChallenges(gameweekId, live, dependencies = {}) {
  const request = dependencies.dbRequest || dbRequest;
  const rpcCall = dependencies.callRpc || callRpc;
  const buildData = dependencies.buildChallengeData || buildChallengeData;
  const evaluate = dependencies.evaluateChallengeAssignment || evaluateChallengeAssignment;
  const saveReview = dependencies.recordChallengeReview || recordChallengeReview;
  const now = dependencies.now || Date.now;
  const assignments = await request(
    `forest_challenge_assignments?select=id,challenge_id,deadline_at,results_processed_at&gameweek_id=eq.${gameweekId}&order=id.asc`
  );
  if (!Array.isArray(assignments) || assignments.length === 0) throw new Error("FOREST_CHALLENGE_ASSIGNMENTS_MISSING");

  const outcomes = [];
  for (const assignment of assignments) {
    if (assignment.results_processed_at) {
      outcomes.push({ assignment_id: assignment.id, status: "ALREADY_PROCESSED" });
      continue;
    }
    const deadlineStatus = getChallengeDeadlineStatus(assignment.deadline_at, now());
    if (deadlineStatus !== "READY") {
      outcomes.push({
        assignment_id: assignment.id,
        status: deadlineStatus,
        deadline_at: assignment.deadline_at || null
      });
      continue;
    }
    const challengeRows = await request(
      `forest_challenges?select=id,challenge_code,challenge_type&id=eq.${assignment.challenge_id}`
    );
    if (!Array.isArray(challengeRows) || challengeRows.length !== 1) throw new Error("FOREST_CHALLENGE_DEFINITION_MISSING");
    const challenge = challengeRows[0];
    const entries = await request(
      `forest_challenge_entries?select=id,player_id,entry_status,result_notes&assignment_id=eq.${assignment.id}&order=id.asc`
    );
    if (!Array.isArray(entries) || entries.length === 0) throw new Error("FOREST_CHALLENGE_ENTRIES_MISSING");

    const evaluation = evaluate({
      challengeCode: challenge.challenge_code,
      entries,
      ...buildData(entries, live)
    });
    if (evaluation.status === "REVIEW_REQUIRED") {
      const review = await saveReview(Number(assignment.id), entries, evaluation, request);
      outcomes.push({
        assignment_id: assignment.id,
        challenge_code: challenge.challenge_code,
        status: "REVIEW_REQUIRED",
        competitive_winner_entry_id: null,
        exception: evaluation.exception || null,
        review
      });
      continue;
    }
    const rpcResult = await rpcCall("forest_process_challenge_results", {
      p_assignment_id: Number(assignment.id),
      p_results: evaluation.results,
      p_actor_user_id: null,
      p_actor_label: ACTOR,
      p_idempotency_key: `forest:auto:challenge:${assignment.id}`
    });
    outcomes.push({
      assignment_id: assignment.id,
      challenge_code: challenge.challenge_code,
      status: evaluation.status,
      competitive_winner_entry_id: evaluation.competitive_winner_entry_id,
      exception: evaluation.exception || null,
      database: rpcResult
    });
  }
  return outcomes;
}

function buildFinalStandings(history, players) {
  if (!Array.isArray(history) || !Array.isArray(players) ||
      history.length !== 14 || players.length !== 14) {
    throw new Error("FOREST_FINAL_STANDINGS_INPUT_INCOMPLETE");
  }
  const names = new Map(players.map(row => [Number(row.id), row.name]));
  const sorted = history.map(row => ({
    player_id: Number(row.player_id),
    player_name: names.get(Number(row.player_id)) || "Unknown",
    survival_points: Number(row.survival_points_total) || 0
  })).sort((a, b) => b.survival_points - a.survival_points);
  let rank = 0;
  let priorPoints = null;
  return sorted.map((row, index) => {
    if (priorPoints === null || row.survival_points !== priorPoints) rank = index + 1;
    priorPoints = row.survival_points;
    return { rank, ...row };
  });
}

async function finalizeChapter(gameweek) {
  if (Number(gameweek.gw_number) !== 22) throw new Error("FOREST_FINAL_CHAPTER_GAMEWEEK_REQUIRED");

  const rows = await dbRequest(
    `chapter_gameweek_finalizations?select=gameweek_id,status,h2h_confirmed_at,metadata&chapter_key=eq.${CHAPTER_KEY}&gameweek_id=eq.${Number(gameweek.id)}`
  );
  if (!Array.isArray(rows) || rows.length !== 1) throw new Error("FOREST_FINALIZATION_NOT_FOUND");
  let finalization = rows[0];
  if (!finalization.h2h_confirmed_at) throw new Error("FOREST_FINAL_CHAPTER_H2H_NOT_CONFIRMED");

  const assignments = await dbRequest(
    `forest_challenge_assignments?select=id,challenge_id,results_processed_at&gameweek_id=eq.${Number(gameweek.id)}`
  );
  const expectedChallenges = await dbRequest(
    `forest_challenge_schedule?select=challenge_id&gw_number=eq.22`
  );
  if (!hasCompleteScheduledAssignments(expectedChallenges, assignments) ||
      assignments.some(row => !row.results_processed_at)) {
    throw new Error("FOREST_FINAL_CHAPTER_CHALLENGES_INCOMPLETE");
  }

  if (finalization.status === "OPEN") {
    await callRpc("forest_close_treatment_window", {
      p_gameweek_id: Number(gameweek.id),
      p_actor_user_id: null,
      p_actor_label: ACTOR
    });
  } else if (!["TREATMENT_CLOSED", "SNAPSHOTTED"].includes(finalization.status)) {
    throw new Error("FOREST_FINAL_CHAPTER_FINALIZATION_STATE_INVALID");
  }

  let snapshot = null;
  if (finalization.status !== "SNAPSHOTTED") {
    snapshot = await callRpc("forest_finalize_gameweek_snapshot", {
      p_gameweek_id: Number(gameweek.id),
      p_actor_user_id: null,
      p_actor_label: ACTOR
    });
  }

  const history = await dbRequest(
    `chapter_player_gameweek_history?select=player_id,survival_points_total&gameweek_id=eq.${Number(gameweek.id)}&chapter_key=eq.${CHAPTER_KEY}`
  );
  if (!Array.isArray(history) || history.length !== 14) {
    throw new Error("FOREST_FINAL_CHAPTER_SNAPSHOT_INCOMPLETE");
  }
  const playerIds = history.map(row => Number(row.player_id));
  const players = await dbRequest(
    `players?select=id,name&id=in.(${playerIds.join(",")})`
  );
  if (!Array.isArray(players) || players.length !== 14) {
    throw new Error("FOREST_FINAL_CHAPTER_PLAYER_NAMES_INCOMPLETE");
  }
  const standings = buildFinalStandings(history, players);

  finalization = (await dbRequest(
    `chapter_gameweek_finalizations?select=gameweek_id,status,metadata&chapter_key=eq.${CHAPTER_KEY}&gameweek_id=eq.${Number(gameweek.id)}`
  ))[0];
  const metadata = {
    ...(finalization.metadata || {}),
    chapter_status: "PAUSED_WAITING_FOR_NEXT_CHAPTER_RULES",
    chapter_paused_at: new Date().toISOString(),
    final_gameweek: 22,
    all_challenge_rewards_processed: true,
    final_standings: standings
  };
  const updated = await dbRequest(
    `chapter_gameweek_finalizations?chapter_key=eq.${CHAPTER_KEY}&gameweek_id=eq.${Number(gameweek.id)}`,
    {
      method: "PATCH",
      headers: { Prefer: "return=representation" },
      body: { metadata }
    }
  );
  if (!Array.isArray(updated) || updated.length !== 1) {
    throw new Error("FOREST_FINAL_CHAPTER_PAUSE_MARKER_FAILED");
  }
  const cronPause = await callRpc("forest_pause_chapter_iii_automation", {});
  return {
    status: "CHAPTER_COMPLETE_PAUSED",
    cron: cronPause,
    snapshot,
    final_standings: standings,
    next_action: "WAIT_FOR_NEXT_CHAPTER_RULES"
  };
}

function getEventDeadlineMap(live) {
  const map = new Map();
  if (!live || live.event_deadlines_stale === true || !Array.isArray(live.event_deadlines)) return map;
  for (const event of live.event_deadlines) {
    const gw = Number(event && event.gw);
    const time = event && event.deadline_time;
    const parsed = new Date(time).getTime();
    if (Number.isInteger(gw) && gw >= 1 && gw <= 38 && Number.isFinite(parsed)) {
      map.set(gw, new Date(parsed).toISOString());
    }
  }
  return map;
}

function eligiblePlayersForChallenge(challengeType, states) {
  if (!Array.isArray(states) || states.length !== 14) {
    throw new Error("FOREST_COHORT_COUNT_INVALID");
  }
  let eligible;
  if (challengeType === "ALL_SURVIVORS") {
    eligible = states;
  } else if (challengeType === "INFECTED_ONLY") {
    eligible = states.filter(row => ["INFECTED", "MUTATED"].includes(String(row.infection_status || "").toUpperCase()));
  } else {
    throw new Error("FOREST_CHALLENGE_TYPE_UNSUPPORTED");
  }
  const ids = eligible.map(row => Number(row.player_id)).sort((x, y) => x - y);
  if (!ids.length || ids.some(id => !Number.isSafeInteger(id) || id <= 0) || new Set(ids).size !== ids.length) {
    throw new Error("FOREST_CHALLENGE_ELIGIBILITY_INVALID");
  }
  return ids;
}

async function createAssignmentsFromSchedule(gameweekId, live, dependencies = {}) {
  const request = dependencies.dbRequest || dbRequest;
  const rpcCall = dependencies.callRpc || callRpc;
  const gameweeks = await request(
    `gameweeks?select=id,gw_number,chapter&id=eq.${Number(gameweekId)}`
  );
  if (!Array.isArray(gameweeks) || gameweeks.length !== 1 ||
      gameweeks[0].chapter !== CHAPTER ||
      Number(gameweeks[0].gw_number) < 15 || Number(gameweeks[0].gw_number) > 22) {
    throw new Error("FOREST_ASSIGNMENT_TARGET_GAMEWEEK_INVALID");
  }
  const gameweek = gameweeks[0];
  const gwNumber = Number(gameweek.gw_number);
  const deadlines = getEventDeadlineMap(live);
  const scheduleRows = await request(
    `forest_challenge_schedule?select=gw_number,challenge_id,opens_at,deadline_at&gw_number=eq.${gwNumber}&order=challenge_id.asc`
  );
  if (!Array.isArray(scheduleRows) || scheduleRows.length === 0) {
    throw new Error("FOREST_CHALLENGE_SCHEDULE_MISSING");
  }
  if (scheduleRows.some(row => !row.opens_at) && !deadlines.has(gwNumber)) {
    throw new Error("FOREST_FPL_GAMEWEEK_DEADLINE_UNAVAILABLE");
  }
  if (gwNumber < 22 && scheduleRows.some(row => !row.deadline_at) && !deadlines.has(gwNumber + 1)) {
    throw new Error("FOREST_NEXT_FPL_GAMEWEEK_DEADLINE_UNAVAILABLE");
  }
  const challengeIds = scheduleRows.map(row => Number(row.challenge_id));
  if (new Set(challengeIds).size !== challengeIds.length) {
    throw new Error("FOREST_CHALLENGE_SCHEDULE_DUPLICATE");
  }
  const challenges = await request(
    `forest_challenges?select=id,challenge_type,is_active&id=in.(${challengeIds.join(",")})`
  );
  if (!Array.isArray(challenges) || challenges.length !== challengeIds.length) {
    throw new Error("FOREST_CHALLENGE_DEFINITION_MISSING");
  }
  const challengeById = new Map(challenges.map(row => [Number(row.id), row]));
  const states = await request(
    `chapter_player_state?select=player_id,infection_status&chapter_key=eq.${CHAPTER_KEY}&order=player_id.asc`
  );
  if (!Array.isArray(states) || states.length !== 14) throw new Error("FOREST_COHORT_INCOMPLETE");

  const created = [];
  for (const schedule of scheduleRows) {
    const challengeId = Number(schedule.challenge_id);
    const challenge = challengeById.get(challengeId);
    if (!challenge || challenge.is_active !== true) throw new Error("FOREST_CHALLENGE_INACTIVE_OR_MISSING");
    const playerIds = eligiblePlayersForChallenge(challenge.challenge_type, states);
    const opensAt = schedule.opens_at || deadlines.get(gwNumber);
    const deadlineAt = schedule.deadline_at || (gwNumber < 22 ? deadlines.get(gwNumber + 1) : null);
    if (!opensAt || (deadlineAt && new Date(deadlineAt).getTime() <= new Date(opensAt).getTime())) {
      throw new Error("FOREST_ASSIGNMENT_WINDOW_INVALID");
    }
    if (gwNumber < 22 && !deadlineAt) throw new Error("FOREST_ASSIGNMENT_DEADLINE_UNAVAILABLE");

    const result = await rpcCall("forest_create_challenge_assignment", {
      p_gameweek_id: Number(gameweek.id),
      p_challenge_id: challengeId,
      p_player_ids: playerIds,
      p_opens_at: opensAt,
      p_deadline_at: deadlineAt,
      p_actor_user_id: null,
      p_actor_label: ACTOR,
      p_idempotency_key: `forest:auto:assignment:${gameweek.id}:${challengeId}`
    });
    created.push({
      challenge_id: challengeId,
      challenge_type: challenge.challenge_type,
      eligible_players: playerIds.length,
      database: result
    });
  }
  return { success: true, summary: { errors: [], created } };
}

function hasCompleteH2HFixtures(matches, states) {
  if (!Array.isArray(matches) || matches.length !== 7 ||
      !Array.isArray(states) || states.length !== 14) return false;

  const playerIds = states.map(row => row && row.player_id);
  if (playerIds.some(id => id === null || id === undefined || String(id).trim() === "")) return false;
  const cohort = new Set(playerIds.map(String));
  if (cohort.size !== 14) return false;

  const seen = new Set();
  for (const match of matches) {
    const a = String(match.player_a_id);
    const b = String(match.player_b_id);
    if (a === b || !cohort.has(a) || !cohort.has(b) || seen.has(a) || seen.has(b)) return false;
    seen.add(a);
    seen.add(b);
  }
  return seen.size === 14;
}

async function ensureNextGameweek(gameweek, live, dependencies = {}) {
  if (Number(gameweek.gw_number) >= 22) return { status: "CHAPTER_COMPLETE" };

  const request = dependencies.dbRequest || dbRequest;
  const rpcCall = dependencies.callRpc || callRpc;
  const load = dependencies.loadGameweek || loadGameweek;
  const createAssignments = dependencies.createAssignmentsFromSchedule || createAssignmentsFromSchedule;

  const previousFinalization = await request(
    `chapter_gameweek_finalizations?select=status&chapter_key=eq.${CHAPTER_KEY}&gameweek_id=eq.${Number(gameweek.id)}`
  );
  if (!Array.isArray(previousFinalization) || previousFinalization.length !== 1 ||
      previousFinalization[0].status !== "SNAPSHOTTED") {
    return { status: "WAITING_FOR_TREATMENT_WINDOW" };
  }

  const next = await load(Number(gameweek.gw_number) + 1);
  const matchesPath = `matches?select=id,player_a_id,player_b_id&gameweek_id=eq.${Number(next.id)}&order=id.asc`;
  let matches = await request(matchesPath);
  let fixtureResult = { status: "ALREADY_PRESENT" };

  if (Array.isArray(matches) && matches.length === 0) {
    try {
      fixtureResult = await rpcCall("forest_generate_h2h_fixtures", {
        p_gameweek_id: Number(next.id),
        p_actor_user_id: null,
        p_actor_label: ACTOR
      });
    } catch (error) {
      // A concurrent Cron invocation may have completed the same idempotent RPC.
      // Re-read before deciding that fixture generation failed.
      matches = await request(matchesPath);
      if (!Array.isArray(matches) || matches.length === 0) throw error;
      fixtureResult = { status: "RECOVERED_AFTER_CONCURRENT_GENERATION" };
    }
    matches = await request(matchesPath);
  }

  const states = await request(
    `chapter_player_state?select=player_id&chapter_key=eq.${CHAPTER_KEY}&order=player_id.asc`
  );
  if (!hasCompleteH2HFixtures(matches, states)) {
    throw new Error("FOREST_NEXT_GAMEWEEK_FIXTURES_INCOMPLETE_OR_INVALID");
  }

  const assignmentResult = await createAssignments(Number(next.id), live);
  const expectedChallenges = await request(
    `forest_challenge_schedule?select=challenge_id&gw_number=eq.${Number(next.gw_number)}`
  );
  const createdAssignments = await request(
    `forest_challenge_assignments?select=id,challenge_id&gameweek_id=eq.${Number(next.id)}&order=id.asc`
  );
  if (!hasCompleteScheduledAssignments(expectedChallenges, createdAssignments)) {
    throw new Error("FOREST_NEXT_GAMEWEEK_ASSIGNMENTS_INCOMPLETE");
  }
  if (!assignmentResult || assignmentResult.success !== true ||
      !assignmentResult.summary || !Array.isArray(assignmentResult.summary.errors) ||
      assignmentResult.summary.errors.length > 0) {
    throw new Error("FOREST_NEXT_GAMEWEEK_ASSIGNMENT_ERRORS");
  }

  return {
    next_gw: Number(next.gw_number),
    fixtures: fixtureResult,
    verified_fixture_count: matches.length,
    verified_player_count: states.length,
    assignments: assignmentResult
  };
}

function latestValidDeadline(scheduleRows) {
  if (!Array.isArray(scheduleRows) || scheduleRows.length === 0) return null;
  const timestamps = scheduleRows
    .map(row => new Date(row && row.deadline_at).getTime())
    .filter(value => Number.isFinite(value));
  return timestamps.length ? new Date(Math.max(...timestamps)) : null;
}

async function closeEligibleTreatmentWindows(gameweeks, dependencies = {}) {
  const request = dependencies.dbRequest || dbRequest;
  const rpcCall = dependencies.callRpc || callRpc;
  const now = dependencies.now || Date.now;
  const finalizations = await request(
    `chapter_gameweek_finalizations?select=gameweek_id,status&chapter_key=eq.${CHAPTER_KEY}&status=in.(OPEN,TREATMENT_CLOSED)&order=gameweek_id.asc`
  );
  const outcomes = [];

  for (const finalization of Array.isArray(finalizations) ? finalizations : []) {
    const gameweek = gameweeks.find(row => Number(row.id) === Number(finalization.gameweek_id));
    if (!gameweek) continue;
    const gwNumber = Number(gameweek.gw_number);

    if (gwNumber >= 22) {
      outcomes.push({ gw_number: gwNumber, status: "FINAL_CHAPTER_CLOSE_POLICY_REQUIRED" });
      continue;
    }

    const assignmentWindows = await request(
      `forest_challenge_assignments?select=id,challenge_id,deadline_at,results_processed_at&gameweek_id=eq.${Number(gameweek.id)}&order=id.asc`
    );
    const scheduledWindows = await request(
      `forest_challenge_schedule?select=challenge_id,deadline_at&gw_number=eq.${gwNumber}`
    );
    if (!hasCompleteScheduledAssignments(scheduledWindows, assignmentWindows) ||
        assignmentWindows.some(row => !row.results_processed_at)) {
      outcomes.push({ gw_number: gwNumber, status: "WAITING_FOR_CHALLENGE_RESULTS" });
      continue;
    }
    const hasInvalidWindow = assignmentWindows.some(row => {
      const deadlineAt = new Date(row.deadline_at).getTime();
      const processedAt = new Date(row.results_processed_at).getTime();
      return !Number.isFinite(deadlineAt) || !Number.isFinite(processedAt);
    });
    if (hasInvalidWindow) {
      outcomes.push({ gw_number: gwNumber, status: "CHALLENGE_DEADLINE_OR_PROCESSING_TIME_UNAVAILABLE" });
      continue;
    }
    const processedBeforeDeadline = assignmentWindows.some(row =>
      new Date(row.results_processed_at).getTime() < new Date(row.deadline_at).getTime()
    );
    if (processedBeforeDeadline) {
      outcomes.push({ gw_number: gwNumber, status: "CHALLENGE_RESULTS_PROCESSED_BEFORE_DEADLINE_REVIEW_REQUIRED" });
      continue;
    }
    const deadline = latestValidDeadline(assignmentWindows) || latestValidDeadline(scheduledWindows);
    if (!deadline || !Number.isFinite(deadline.getTime()) || now() < deadline.getTime()) {
      outcomes.push({ gw_number: gwNumber, status: "TREATMENT_WINDOW_OPEN" });
      continue;
    }

    if (finalization.status === "OPEN") {
      await rpcCall("forest_close_treatment_window", {
        p_gameweek_id: Number(gameweek.id),
        p_actor_user_id: null,
        p_actor_label: ACTOR
      });
    }
    const snapshot = await rpcCall("forest_finalize_gameweek_snapshot", {
      p_gameweek_id: Number(gameweek.id),
      p_actor_user_id: null,
      p_actor_label: ACTOR
    });
    outcomes.push({ gw_number: gwNumber, status: "SNAPSHOTTED", snapshot });
  }
  return outcomes;
}

module.exports = async function handler(req, res) {
  if (req.method !== "POST") {
    res.setHeader("Allow", "POST");
    return send(res, 405, { error: "METHOD_NOT_ALLOWED" });
  }
  if (!isAuthorized(req)) return send(res, 401, { error: "AUTOMATION_AUTH_REQUIRED" });

  try {
    const body = parseBody(req);
    const gameweeks = await dbRequest(
      `gameweeks?select=id,gw_number,chapter,status&gw_number=gte.15&gw_number=lte.22&order=gw_number.asc`
    );
    const forestGameweeks = (Array.isArray(gameweeks) ? gameweeks : [])
      .filter(row => row.chapter === CHAPTER);
    if (forestGameweeks.length !== 8) throw new Error("FOREST_GAMEWEEK_SCHEDULE_INCOMPLETE");
    const snapshots = await closeEligibleTreatmentWindows(forestGameweeks);

    const chapterFinalization = await dbRequest(
      `chapter_gameweek_finalizations?select=gameweek_id,status,h2h_confirmed_at,metadata&chapter_key=eq.${CHAPTER_KEY}&gameweek_id=eq.${Number(forestGameweeks.find(row => Number(row.gw_number) === 22)?.id)}`
    );
    const chapterMeta = Array.isArray(chapterFinalization) && chapterFinalization[0]
      ? chapterFinalization[0].metadata || {}
      : {};
    if (chapterMeta.chapter_status === "PAUSED_WAITING_FOR_NEXT_CHAPTER_RULES") {
      const cronPause = await callRpc("forest_pause_chapter_iii_automation", {});
      return send(res, 200, {
        success: true,
        status: "CHAPTER_PAUSED",
        cron: cronPause,
        chapter: CHAPTER_KEY,
        completed_gameweek: 22,
        paused_at: chapterMeta.chapter_paused_at || null,
        reason: "Awaiting approved rules for the next chapter."
      });
    }

    const finalizationRow = Array.isArray(chapterFinalization) ? chapterFinalization[0] : null;
    if (finalizationRow && finalizationRow.h2h_confirmed_at &&
        ["OPEN", "TREATMENT_CLOSED", "SNAPSHOTTED"].includes(finalizationRow.status)) {
      const finalAssignments = await dbRequest(
        `forest_challenge_assignments?select=id,results_processed_at&gameweek_id=eq.${Number(finalizationRow.gameweek_id)}`
      );
      if (Array.isArray(finalAssignments) && finalAssignments.length > 0 &&
          finalAssignments.every(row => Boolean(row.results_processed_at))) {
        const finalGameweek = forestGameweeks.find(row => Number(row.id) === Number(finalizationRow.gameweek_id));
        if (!finalGameweek) throw new Error("FOREST_FINAL_GAMEWEEK_ROW_MISSING");
        const completed = await finalizeChapter(finalGameweek);
        return send(res, 200, {
          success: true,
          status: "CHAPTER_COMPLETE_PAUSED",
          chapter: CHAPTER_KEY,
          completed_gameweek: 22,
          finalization: completed
        });
      }
    }


    const finalizations = await dbRequest(
      `chapter_gameweek_finalizations?select=gameweek_id,status,h2h_confirmed_at,metadata&chapter_key=eq.${CHAPTER_KEY}&order=gameweek_id.asc`
    );
    const allAssignments = await dbRequest(
      `forest_challenge_assignments?select=id,gameweek_id,challenge_id,results_processed_at&chapter_key=eq.${CHAPTER_KEY}&order=gameweek_id.asc,id.asc`
    );
    const scheduledChallengesByGameweek = await getScheduledChallengesByGameweek();
    const finalizationByGameweek = new Map(
      (Array.isArray(finalizations) ? finalizations : []).map(row => [Number(row.gameweek_id), row])
    );
    const assignmentsByGameweek = new Map();
    for (const assignment of Array.isArray(allAssignments) ? allAssignments : []) {
      const id = Number(assignment.gameweek_id);
      if (!assignmentsByGameweek.has(id)) assignmentsByGameweek.set(id, []);
      assignmentsByGameweek.get(id).push(assignment);
    }

    let candidate = null;
    for (const row of forestGameweeks.slice().sort((a, b) => Number(a.gw_number) - Number(b.gw_number))) {
      const status = String(row.status || "").toUpperCase();
      const finalization = finalizationByGameweek.get(Number(row.id));
      const assignments = assignmentsByGameweek.get(Number(row.id)) || [];
      const scheduledChallenges = scheduledChallengesByGameweek.get(Number(row.gw_number)) || [];
      const finalChapterNeedsPause = Number(row.gw_number) === 22 &&
        (!finalization || finalization.status !== "SNAPSHOTTED" ||
         (finalization.metadata || {}).chapter_status !== "PAUSED_WAITING_FOR_NEXT_CHAPTER_RULES");

      const roundAlreadySettled = status === "COMPLETED" && finalization &&
        Boolean(finalization.h2h_confirmed_at) &&
        hasCompleteScheduledAssignments(scheduledChallenges, assignments) &&
        assignments.length > 0 && assignments.every(item => Boolean(item.results_processed_at));
      if (roundAlreadySettled && finalization.status !== "SNAPSHOTTED" && Number(row.gw_number) < 22) {
        const next = forestGameweeks.find(item => Number(item.gw_number) === Number(row.gw_number) + 1);
        if (next) {
          const nextMatches = await dbRequest(`matches?select=id&gameweek_id=eq.${Number(next.id)}`);
          if (!Array.isArray(nextMatches) || nextMatches.length !== 7) {
            const currentWindows = await dbRequest(
              `forest_challenge_assignments?select=deadline_at&gameweek_id=eq.${Number(row.id)}`
            );
            return send(res, 200, {
              success: true,
              status: "WAITING_FOR_TREATMENT_WINDOW",
              gw_number: Number(row.gw_number),
              treatment_deadline_at: latestValidDeadline(currentWindows)?.toISOString() || null,
              treatment_windows: snapshots,
              next_action: "WAIT_FOR_TREATMENT_DEADLINE_BEFORE_SNAPSHOT_AND_NEXT_FIXTURES"
            });
          }
        }
      }

      if (["PENDING", "IN_PROGRESS"].includes(status) ||
          !finalization || !finalization.h2h_confirmed_at ||
          !hasCompleteScheduledAssignments(scheduledChallenges, assignments) ||
          assignments.some(item => !item.results_processed_at) ||
          finalChapterNeedsPause) {
        candidate = row;
        break;
      }

      if (Number(row.gw_number) < 22) {
        const next = forestGameweeks.find(item => Number(item.gw_number) === Number(row.gw_number) + 1);
        if (next) {
          const nextMatches = await dbRequest(
            `matches?select=id&gameweek_id=eq.${Number(next.id)}`
          );
          const nextAssignments = assignmentsByGameweek.get(Number(next.id)) || [];
          const nextSchedule = scheduledChallengesByGameweek.get(Number(next.gw_number)) || [];
          if (!Array.isArray(nextMatches) || nextMatches.length !== 7 ||
              !hasCompleteScheduledAssignments(nextSchedule, nextAssignments)) {
            candidate = row;
            break;
          }
        }
      }
    }

    if (!candidate) {
      return send(res, 200, {
        success: true,
        status: "NO_PENDING_GAMEWEEK",
        treatment_windows: snapshots
      });
    }

    const targetGw = body.gw_number ? Number(body.gw_number) : Number(candidate.gw_number);
    const gameweek = await loadGameweek(targetGw);
    if (!["PENDING", "IN_PROGRESS", "COMPLETED"].includes(String(gameweek.status || "").toUpperCase())) {
      throw new Error("FOREST_GAMEWEEK_STATUS_INVALID");
    }

    let matches = await dbRequest(
      `matches?select=id,gameweek_id,player_a_id,player_b_id,status,points_a,points_b&gameweek_id=eq.${gameweek.id}&order=id.asc`
    );
    if (Array.isArray(matches) && matches.length === 0) {
      await callRpc("forest_generate_h2h_fixtures", {
        p_gameweek_id: Number(gameweek.id),
        p_actor_user_id: null,
        p_actor_label: ACTOR
      });
      matches = await dbRequest(
        `matches?select=id,gameweek_id,player_a_id,player_b_id,status,points_a,points_b&gameweek_id=eq.${gameweek.id}&order=id.asc`
      );
    }
    if (!Array.isArray(matches) || matches.length !== 7) {
      throw new Error("FOREST_H2H_FIXTURES_MISSING_OR_INVALID");
    }

    const liveResponse = await invokeLiveHandler(liveHandler, targetGw);
    const livePayload = liveResponse && liveResponse.payload;
    if (!livePayload || livePayload.ok !== true) {
      throw new Error(`FPL_LIVE_UNAVAILABLE_GW${targetGw}`);
    }

    const currentAssignments = await dbRequest(
      `forest_challenge_assignments?select=id,challenge_id&gameweek_id=eq.${gameweek.id}`
    );
    const currentSchedule = scheduledChallengesByGameweek.get(Number(gameweek.gw_number)) || [];
    if (!hasCompleteScheduledAssignments(currentSchedule, currentAssignments)) {
      await createAssignmentsFromSchedule(Number(gameweek.id), livePayload);
    }
    const verifiedCurrentAssignments = await dbRequest(
      `forest_challenge_assignments?select=id,challenge_id&gameweek_id=eq.${gameweek.id}`
    );
    if (!hasCompleteScheduledAssignments(currentSchedule, verifiedCurrentAssignments)) {
      throw new Error("FOREST_CURRENT_GAMEWEEK_ASSIGNMENTS_INCOMPLETE");
    }

    const states = await dbRequest(
      `chapter_player_state?select=player_id,infection_status,survival_status,hearts&chapter_key=eq.${CHAPTER_KEY}&order=player_id.asc`
    );
    if (!Array.isArray(states) || states.length !== 14) throw new Error("FOREST_COHORT_INCOMPLETE");

    const live = requireFinalLive(livePayload, targetGw);
    const h2hResults = buildH2HResults(matches, live, states);

    await markGameweekCompleted(gameweek);
    const h2h = await callRpc("forest_confirm_h2h_results", {
      p_gameweek_id: Number(gameweek.id),
      p_results: h2hResults,
      p_actor_user_id: null,
      p_actor_label: ACTOR,
      p_idempotency_key: `forest:auto:h2h:${gameweek.id}`
    });

    const verifiedAssignments = await dbRequest(
      `forest_challenge_assignments?select=id,challenge_id&gameweek_id=eq.${gameweek.id}`
    );
    if (!hasCompleteScheduledAssignments(currentSchedule, verifiedAssignments)) {
      throw new Error("FOREST_CURRENT_GAMEWEEK_ASSIGNMENTS_INCOMPLETE");
    }
    const challengeResults = await processChallenges(Number(gameweek.id), live);
    const waitingForDeadline = challengeResults.filter(item => item.status === "WAITING_FOR_DEADLINE");
    const unavailableDeadlines = challengeResults.filter(item => item.status === "DEADLINE_UNAVAILABLE");
    if (waitingForDeadline.length > 0 || unavailableDeadlines.length > 0) {
      return send(res, 200, {
        success: true,
        status: unavailableDeadlines.length > 0
          ? "CHALLENGE_DEADLINE_UNAVAILABLE"
          : "WAITING_FOR_CHALLENGE_DEADLINE",
        gw_number: targetGw,
        gameweek_id: Number(gameweek.id),
        challenges: challengeResults,
        next_action: unavailableDeadlines.length > 0
          ? "VERIFY_ASSIGNMENT_DEADLINE_BEFORE_PROCESSING"
          : "WAIT_UNTIL_ALL_CHALLENGE_DEADLINES_PASS"
      });
    }
    const pendingReviews = challengeResults.filter(item => item.status === "REVIEW_REQUIRED");
    if (pendingReviews.length > 0) {
      return send(res, 200, {
        success: true,
        status: "REVIEW_REQUIRED",
        error: "FOREST_CHALLENGE_REVIEW_REQUIRED",
        gw_number: targetGw,
        gameweek_id: Number(gameweek.id),
        challenges: challengeResults,
        review_required: pendingReviews,
        next_action: "ADMIN_MUST_RESOLVE_TIE_AND_SUBMIT_FINAL_RESULTS"
      });
    }
    const nextGameweek = Number(gameweek.gw_number) === 22
      ? await finalizeChapter(gameweek)
      : await ensureNextGameweek(gameweek, live);

    return send(res, 200, {
      success: true,
      gw_number: targetGw,
      gameweek_id: Number(gameweek.id),
      fpl_finality: {
        final: live.final,
        data_checked: live.data_checked,
        fixtures_finished: live.fixtures_finished,
        stale: live.stale,
        updated_at: live.updated_at
      },
      h2h,
      challenges: challengeResults,
      next_gameweek: nextGameweek,
      treatment_windows: snapshots
    });
  } catch (error) {
    console.error("Forest automation failed:", error);
    return send(res, error.status && error.status >= 400 ? error.status : 409, {
      success: false,
      error: error.message || "FOREST_AUTOMATION_FAILED",
      detail: error.detail || null
    });
  }
};


module.exports._test = {
  constantTimeEqual,
  isAuthorized,
  requireFinalLive,
  getLivePlayer,
  buildH2HResults,
  buildChallengeData,
  hasCompleteScheduledAssignments,
  latestValidDeadline,
  getChallengeDeadlineStatus,
  closeEligibleTreatmentWindows,
  getEventDeadlineMap,
  eligiblePlayersForChallenge,
  createAssignmentsFromSchedule,
  buildFinalStandings,
  buildChallengeReviewNote,
  recordChallengeReview,
  processChallenges,
  hasCompleteH2HFixtures,
  ensureNextGameweek
};
