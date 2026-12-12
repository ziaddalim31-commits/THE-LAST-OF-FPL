"use strict";

// CHAPTER III — THE FOREST: public read-only endpoint.
// Returns only approved public player state, ranking totals and scheduled
// challenges. No writes and no admin-only metadata.

const APP_ENV = require("./_lib/env").requireAppEnv();
const { serviceRoleHeaders } = require("./_lib/supabase-headers");

const SUPABASE_URL = APP_ENV.url;
const SUPABASE_KEY = APP_ENV.serviceRoleKey;
if (!SUPABASE_KEY) throw new Error("SERVICE_ROLE_KEY_REQUIRED");

const CHAPTER_KEY = "CHAPTER_III_FOREST";
const CHAPTER_LABEL = "CHAPTER III — THE FOREST";
const SURVIVAL_STATUSES = new Set(["STABLE", "CRITICAL"]);
const INFECTION_STATUSES = new Set(["CLEAN", "INFECTED", "MUTATED"]);
const ENTRY_STATUSES = new Set(["REGISTERED", "ACHIEVED", "FAILED", "DISQUALIFIED"]);

function send(res, status, data) {
  return res.status(status).json(data);
}

async function supabaseRequest(path) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    headers: serviceRoleHeaders(SUPABASE_KEY, { "Content-Type": "application/json" })
  });
  const result = await response.json().catch(() => null);
  if (!response.ok) {
    console.error("Supabase request failed:", response.status, result);
    throw new Error("DATABASE_REQUEST_FAILED");
  }
  return result;
}

function clampInt(value, min, max) {
  const n = Number(value);
  if (!Number.isFinite(n)) return min;
  return Math.max(min, Math.min(max, Math.trunc(n)));
}

function nonNegativeInt(value) {
  const n = Number(value);
  return Number.isFinite(n) && n > 0 ? Math.trunc(n) : 0;
}

function computeChallengeStatus(assignment, scheduleOpensAt) {
  if (!assignment) return "UNASSIGNED";
  if (assignment.results_processed_at) return "COMPLETED";
  const opensAt = assignment.opens_at || scheduleOpensAt;
  if (opensAt && new Date(opensAt) > new Date()) return "SCHEDULED";
  return "ACTIVE";
}

module.exports = async function handler(req, res) {
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return send(res, 405, { error: "METHOD_NOT_ALLOWED" });
  }

  res.setHeader("Cache-Control", "public, max-age=30, s-maxage=30, stale-while-revalidate=60");

  try {
    const chapterFilter = encodeURIComponent(CHAPTER_LABEL);
    const [states, ledger, assignments, entries, gameweekRows, scheduleRows] = await Promise.all([
      supabaseRequest(
        "chapter_player_state?select=player_id,survival_status,infection_status,hearts,medkits,antidotes,pending_antidotes,critical_h2h_wins,win_streak_wins,consecutive_losses" +
        `&chapter_key=eq.${CHAPTER_KEY}&order=player_id.asc`
      ),
      supabaseRequest(
        `survival_points_ledger?select=player_id,points&chapter_key=eq.${CHAPTER_KEY}`
      ),
      supabaseRequest(
        "forest_challenge_assignments?select=id,gameweek_id,challenge_id,opens_at,deadline_at,results_processed_at" +
        `&chapter_key=eq.${CHAPTER_KEY}&order=gameweek_id.asc`
      ),
      supabaseRequest(
        "forest_challenge_entries?select=assignment_id,player_id,entry_status,achieved,competitive_win" +
        `&chapter_key=eq.${CHAPTER_KEY}&result_recorded_at=not.is.null`
      ),
      supabaseRequest(
        `gameweeks?select=id,gw_number&chapter=eq.${chapterFilter}&gw_number=gte.15&gw_number=lte.22&order=gw_number.asc`
      ),
      supabaseRequest(
        "forest_challenge_schedule?select=gw_number,challenge_id,opens_at,deadline_at," +
        "challenge:challenge_id(id,challenge_code,title,description,challenge_type,reward_medkits,reward_antidotes,reward_achievement_points,reward_competitive_win_points,reward_bonus_points,is_active)" +
        "&order=gw_number.asc,challenge_id.asc"
      )
    ]);

    const validStates = (Array.isArray(states) ? states : []).filter((row) =>
      row &&
      Number.isFinite(Number(row.player_id)) &&
      SURVIVAL_STATUSES.has(row.survival_status) &&
      INFECTION_STATUSES.has(row.infection_status)
    );

    const nameByPlayerId = new Map();
    if (validStates.length) {
      const ids = validStates.map((row) => Number(row.player_id)).join(",");
      const playerRows = await supabaseRequest(`players?select=id,name&id=in.(${ids})`);
      (Array.isArray(playerRows) ? playerRows : []).forEach((row) => {
        const id = Number(row && row.id);
        if (Number.isFinite(id)) {
          const name = typeof row.name === "string" ? row.name.trim() : "";
          nameByPlayerId.set(id, name || null);
        }
      });
    }

    const pointsByPlayerId = new Map();
    (Array.isArray(ledger) ? ledger : []).forEach((row) => {
      const playerId = Number(row && row.player_id);
      const points = Number(row && row.points);
      if (!Number.isFinite(playerId) || !Number.isFinite(points)) return;
      pointsByPlayerId.set(playerId, (pointsByPlayerId.get(playerId) || 0) + Math.trunc(points));
    });

    const players = validStates.map((row) => {
      const playerId = Number(row.player_id);
      return {
        player_id: playerId,
        name: nameByPlayerId.get(playerId) || null,
        survival_status: row.survival_status,
        infection_status: row.infection_status,
        hearts: clampInt(row.hearts, 0, 3),
        medkits: clampInt(row.medkits, 0, 2),
        antidotes: clampInt(row.antidotes, 0, 1),
        pending_antidotes: nonNegativeInt(row.pending_antidotes),
        critical_h2h_wins: clampInt(row.critical_h2h_wins, 0, 3),
        win_streak_wins: nonNegativeInt(row.win_streak_wins),
        consecutive_losses: nonNegativeInt(row.consecutive_losses),
        survival_points: pointsByPlayerId.get(playerId) || 0
      };
    });

    const gwNumberById = new Map();
    (Array.isArray(gameweekRows) ? gameweekRows : []).forEach((row) => {
      const id = Number(row && row.id);
      const number = Number(row && row.gw_number);
      if (Number.isFinite(id) && Number.isFinite(number)) gwNumberById.set(id, number);
    });

    // The FK id is selected explicitly. Do not infer it from the nested
    // relation: PostgREST only returns fields listed in the select clause.
    const assignmentsByKey = new Map();
    (Array.isArray(assignments) ? assignments : []).forEach((row) => {
      const gameweekId = Number(row && row.gameweek_id);
      const challengeId = Number(row && row.challenge_id);
      if (!Number.isFinite(gameweekId) || !Number.isFinite(challengeId)) return;
      assignmentsByKey.set(`${gameweekId}:${challengeId}`, row);
    });

    const resultsByAssignment = new Map();
    (Array.isArray(entries) ? entries : []).forEach((row) => {
      if (!row || !ENTRY_STATUSES.has(row.entry_status)) return;
      const assignmentId = Number(row.assignment_id);
      const playerId = Number(row.player_id);
      if (!Number.isFinite(assignmentId) || !Number.isFinite(playerId)) return;
      if (!resultsByAssignment.has(assignmentId)) resultsByAssignment.set(assignmentId, []);
      resultsByAssignment.get(assignmentId).push({
        player_id: playerId,
        entry_status: row.entry_status,
        achieved: row.achieved === true,
        competitive_win: row.competitive_win === true
      });
    });

    const challenges = (Array.isArray(scheduleRows) ? scheduleRows : [])
      .filter((row) => row && row.challenge && row.challenge.is_active === true)
      .map((row) => {
        const challengeId = Number(row.challenge_id);
        const gwNumber = Number(row.gw_number);
        if (!Number.isFinite(challengeId) || !Number.isFinite(gwNumber)) return null;

        let gameweekId = null;
        for (const [id, number] of gwNumberById.entries()) {
          if (number === gwNumber) {
            gameweekId = id;
            break;
          }
        }

        const assignment = gameweekId === null
          ? null
          : assignmentsByKey.get(`${gameweekId}:${challengeId}`) || null;
        const challenge = row.challenge;

        return {
          gameweek_id: gameweekId,
          gw_number: gwNumber,
          opens_at: (assignment && assignment.opens_at) || row.opens_at || null,
          deadline_at: (assignment && assignment.deadline_at) || row.deadline_at || null,
          challenge: {
            code: String(challenge.challenge_code || ""),
            title: String(challenge.title || ""),
            description: String(challenge.description || ""),
            type: String(challenge.challenge_type || ""),
            reward_medkits: clampInt(challenge.reward_medkits, 0, 2),
            reward_antidotes: clampInt(challenge.reward_antidotes, 0, 1),
            reward_achievement_points: clampInt(challenge.reward_achievement_points, 0, 2),
            reward_competitive_win_points: clampInt(challenge.reward_competitive_win_points, 0, 3),
            reward_bonus_points: clampInt(challenge.reward_bonus_points, 0, 10)
          },
          status: computeChallengeStatus(assignment, row.opens_at || null),
          assignment: assignment ? {
            assignment_id: assignment.id,
            opens_at: assignment.opens_at || null,
            deadline_at: assignment.deadline_at || null,
            results_processed_at: assignment.results_processed_at || null
          } : null,
          results: (assignment && assignment.results_processed_at)
            ? (resultsByAssignment.get(Number(assignment.id)) || [])
            : []
        };
      })
      .filter(Boolean);

    return send(res, 200, {
      success: true,
      chapter_key: CHAPTER_KEY,
      initialized: players.length === 14,
      generated_at: new Date().toISOString(),
      meta: {
        player_count: players.length,
        total_hearts: players.reduce((sum, player) => sum + player.hearts, 0),
        infected_count: players.filter((player) => player.infection_status === "INFECTED").length,
        mutated_count: players.filter((player) => player.infection_status === "MUTATED").length,
        clean_count: players.filter((player) => player.infection_status === "CLEAN").length,
        critical_count: players.filter((player) => player.survival_status === "CRITICAL").length
      },
      players,
      challenges
    });
  } catch (error) {
    console.error("Could not load public Forest state:", error);
    return send(res, 500, { error: "FOREST_PUBLIC_LOAD_FAILED" });
  }
};
