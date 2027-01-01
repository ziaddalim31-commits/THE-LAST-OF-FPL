"use strict";

// CHAPTER III — THE FOREST: public read-only endpoint (P24, P6 TEST-approved scope).
// GET only. Returns ONLY the owner-approved public fields: player names/ids,
// survival + infection status, hearts, medkits/antidotes (+pending), critical
// wins, Survival Points totals (summed server-side from the authoritative
// survival_points_ledger), and challenge information with PROCESSED results
// only (result_recorded_at IS NOT NULL). Includes scheduled challenges from
// forest_challenge_schedule merged with assignments. Never exposes:
// service-role secrets, admin/actor ids, idempotency keys, raw ledger/transaction
// rows, result notes, or any admin-only metadata. No writes; no Forest admin
// gating (public by design) but the strict TEST/production env selection of
// _lib/env applies.

const APP_ENV = require("./_lib/env").requireAppEnv();
const { serviceRoleHeaders } = require("./_lib/supabase-headers");

const SUPABASE_URL = APP_ENV.url;
const SUPABASE_KEY = APP_ENV.serviceRoleKey;
if (!SUPABASE_KEY) {
  throw new Error("SERVICE_ROLE_KEY_REQUIRED");
}

const CHAPTER_KEY = "CHAPTER_III_FOREST";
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

function applyAuditedCorrection(entry, correction) {
  if (!entry || !correction ||
      correction.correction_code !== "GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1" ||
      !Array.isArray(correction.corrected_results)) {
    return null;
  }
  const corrected = correction.corrected_results.find(
    (item) => Number(item && item.player_id) === Number(entry.player_id)
  );
  if (!corrected || typeof corrected.achieved !== "boolean" ||
      typeof corrected.competitive_win !== "boolean") {
    return null;
  }
  return {
    player_id: Number(entry.player_id),
    entry_status: corrected.achieved ? "ACHIEVED" : "FAILED",
    achieved: corrected.achieved,
    competitive_win: corrected.competitive_win
  };
}

function shouldExposeChallengeResults(assignment, status) {
  return Boolean(assignment && assignment.results_processed_at && status === "COMPLETED");
}

function computeChallengeStatus(assignment, scheduleOpensAt, scheduleDeadlineAt, now = Date.now(), hasAuditedCorrection = false) {
  const opensAt = assignment?.opens_at || scheduleOpensAt;
  const deadlineAt = assignment?.deadline_at || scheduleDeadlineAt;
  const opensMs = opensAt ? new Date(opensAt).getTime() : NaN;
  const deadlineMs = deadlineAt ? new Date(deadlineAt).getTime() : NaN;
  const nowMs = Number(now);

  if (!assignment) {
    return Number.isFinite(opensMs) && nowMs < opensMs ? "SCHEDULED" : "UNASSIGNED";
  }

  if (assignment.results_processed_at) {
    const processedMs = new Date(assignment.results_processed_at).getTime();
    if (!Number.isFinite(deadlineMs) || !Number.isFinite(processedMs)) {
      return hasAuditedCorrection && Number.isFinite(deadlineMs) && nowMs >= deadlineMs
        ? "COMPLETED"
        : "REVIEW_REQUIRED";
    }
    if (nowMs < deadlineMs) return "WAITING_FOR_DEADLINE";
    if (processedMs < deadlineMs && !hasAuditedCorrection) return "REVIEW_REQUIRED";
    return "COMPLETED";
  }

  if (!Number.isFinite(deadlineMs)) return "DEADLINE_UNAVAILABLE";
  if (Number.isFinite(opensMs) && nowMs < opensMs) return "SCHEDULED";
  return "ACTIVE";
}

module.exports = async function handler(req, res) {
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return send(res, 405, { error: "METHOD_NOT_ALLOWED" });
  }

  res.setHeader(
    "Cache-Control",
    "public, max-age=30, s-maxage=30, stale-while-revalidate=60"
  );

  try {
    const [states, ledger, assignments, entries, gameweekRows, scheduleRows] = await Promise.all([
      supabaseRequest(
        "chapter_player_state?select=player_id,survival_status,infection_status,hearts,medkits,antidotes,pending_antidotes,critical_h2h_wins,win_streak_wins,consecutive_losses" +
          `&chapter_key=eq.${CHAPTER_KEY}&order=player_id.asc`
      ),
      supabaseRequest(
        `survival_points_ledger?select=player_id,points&chapter_key=eq.${CHAPTER_KEY}`
      ),
      supabaseRequest(
        "forest_challenge_assignments?select=id,gameweek_id,challenge_id,opens_at,deadline_at,results_processed_at," +
          "challenge:challenge_id(challenge_code,title,description,challenge_type,reward_medkits,reward_antidotes,reward_achievement_points,reward_competitive_win_points,is_active)" +
          `&chapter_key=eq.${CHAPTER_KEY}&order=gameweek_id.asc`
      ),
      supabaseRequest(
        "forest_challenge_entries?select=assignment_id,player_id,entry_status,achieved,competitive_win" +
          `&chapter_key=eq.${CHAPTER_KEY}&result_recorded_at=not.is.null`
      ),
      supabaseRequest("gameweeks?select=id,gw_number&gw_number=gte.15&gw_number=lte.22"),
      supabaseRequest(
        "forest_challenge_schedule?select=gw_number,challenge_id,opens_at,deadline_at," +
          "challenge:challenge_id(challenge_code,title,description,challenge_type,reward_medkits,reward_antidotes,reward_achievement_points,reward_competitive_win_points,is_active)" +
          `&order=gw_number.asc,challenge_id.asc`
      )
    ]);

    // Audited corrections are optional until the dedicated migration is applied.
    // A missing table must not take down the public read-only endpoint.
    let correctionRows = [];
    try {
      correctionRows = await supabaseRequest(
        "forest_challenge_result_corrections?select=assignment_id,correction_code,corrected_results"
      );
    } catch (error) {
      correctionRows = [];
    }
    const correctionByAssignment = new Map();
    (Array.isArray(correctionRows) ? correctionRows : []).forEach((row) => {
      if (row && Number.isFinite(Number(row.assignment_id))) {
        correctionByAssignment.set(Number(row.assignment_id), row);
      }
    });

    const stateRows = Array.isArray(states) ? states : [];
    const validStates = stateRows.filter(
      (row) =>
        row &&
        Number.isFinite(Number(row.player_id)) &&
        SURVIVAL_STATUSES.has(row.survival_status) &&
        INFECTION_STATUSES.has(row.infection_status)
    );

    // Player display names from the public players registry (id -> name only).
    const nameByPlayerId = new Map();
    if (validStates.length > 0) {
      const ids = validStates.map((row) => Number(row.player_id)).join(",");
      const playerRows = await supabaseRequest(`players?select=id,name&id=in.(${ids})`);
      (Array.isArray(playerRows) ? playerRows : []).forEach((row) => {
        const name = typeof row.name === "string" ? row.name.trim() : "";
        if (row && Number.isFinite(Number(row.id))) {
          nameByPlayerId.set(Number(row.id), name || null);
        }
      });
    }

    // Survival Points: authoritative total is the ledger sum per player.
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
      if (row && Number.isFinite(Number(row.id)) && Number.isFinite(Number(row.gw_number))) {
        gwNumberById.set(Number(row.id), Number(row.gw_number));
      }
    });

    // Map assignments by (gameweek_id, challenge_id) for quick lookup
    const assignmentsByKey = new Map();
    (Array.isArray(assignments) ? assignments : []).forEach((row) => {
      if (!row || !row.challenge) return;
      const challengeId = row.challenge.id || Number(row.challenge_id);
      const gameweekId = Number(row.gameweek_id);
      if (!Number.isFinite(challengeId) || !Number.isFinite(gameweekId)) return;
      const key = `${gameweekId}:${challengeId}`;
      assignmentsByKey.set(key, row);
    });

    // Group processed results by assignment id
    const resultsByAssignment = new Map();
    (Array.isArray(entries) ? entries : []).forEach((row) => {
      if (!row || !ENTRY_STATUSES.has(row.entry_status)) return;
      if (!Number.isFinite(Number(row.assignment_id)) || !Number.isFinite(Number(row.player_id))) return;
      const key = Number(row.assignment_id);
      if (!resultsByAssignment.has(key)) resultsByAssignment.set(key, []);
      const correction = correctionByAssignment.get(key);
      const corrected = applyAuditedCorrection(row, correction);
      resultsByAssignment.get(key).push(corrected || {
        player_id: Number(row.player_id),
        entry_status: row.entry_status,
        achieved: row.achieved === true,
        competitive_win: row.competitive_win === true
      });
    });

    // Build challenges array by iterating schedule (authoritative source)
    const challenges = (Array.isArray(scheduleRows) ? scheduleRows : [])
      .filter((row) => row && row.challenge && row.challenge.is_active === true)
      .map((row) => {
        const challengeId = row.challenge.id || Number(row.challenge_id);
        const gwNumber = Number(row.gw_number);
        if (!Number.isFinite(challengeId) || !Number.isFinite(gwNumber)) return null;

        // Find gameweek_id for this gw_number
        let gameweekId = null;
        for (const [id, num] of gwNumberById.entries()) {
          if (num === gwNumber) {
            gameweekId = id;
            break;
          }
        }

        // Look up assignment for this (gameweek, challenge)
        const assignmentKey = gameweekId ? `${gameweekId}:${challengeId}` : null;
        const assignment = assignmentKey ? assignmentsByKey.get(assignmentKey) : null;

        const scheduleOpensAt = row.opens_at || null;
        const scheduleDeadlineAt = row.deadline_at || null;
        const correction = assignment ? correctionByAssignment.get(Number(assignment.id)) : null;
        const status = computeChallengeStatus(
          assignment, scheduleOpensAt, scheduleDeadlineAt, Date.now(), Boolean(correction)
        );

        const challenge = {
          code: String(row.challenge.challenge_code || ""),
          title: String(row.challenge.title || ""),
          description: String(
            row.challenge.challenge_code === "THE_BENCH_OF_LEGENDS"
              ? "The combined total of all four bench players must be at least 7 FPL points."
              : (row.challenge.description || "")
          ),
          type: String(row.challenge.challenge_type || ""),
          reward_medkits: clampInt(row.challenge.reward_medkits, 0, 2),
          reward_antidotes: clampInt(row.challenge.reward_antidotes, 0, 1),
          reward_achievement_points: clampInt(row.challenge.reward_achievement_points, 0, 2),
          reward_competitive_win_points: clampInt(row.challenge.reward_competitive_win_points, 0, 3)
        };

        const result = {
          gameweek_id: gameweekId,
          gw_number: gwNumber,
          opens_at: assignment?.opens_at || scheduleOpensAt || null,
          deadline_at: assignment?.deadline_at || scheduleDeadlineAt || null,
          challenge: challenge,
          status: status,
          assignment: assignment ? {
            assignment_id: assignment.id,
            opens_at: assignment.opens_at || null,
            deadline_at: assignment.deadline_at || null,
            results_processed_at: assignment.results_processed_at || null
          } : null,
          // Only include results if assignment exists AND results have been processed
          results: shouldExposeChallengeResults(assignment, status)
            ? (resultsByAssignment.get(Number(assignment.id)) || [])
            : []
        };

        return result;
      })
      .filter(Boolean);

    return send(res, 200, {
      success: true,
      chapter_key: CHAPTER_KEY,
      initialized: players.length === 14,
      generated_at: new Date().toISOString(),
      meta: {
        player_count: players.length,
        total_hearts: players.reduce((sum, p) => sum + p.hearts, 0),
        infected_count: players.filter((p) => p.infection_status === "INFECTED").length,
        mutated_count: players.filter((p) => p.infection_status === "MUTATED").length,
        clean_count: players.filter((p) => p.infection_status === "CLEAN").length,
        critical_count: players.filter((p) => p.survival_status === "CRITICAL").length
      },
      players,
      challenges
    });
  } catch (error) {
    console.error("Could not load public Forest state:", error);
    return send(res, 500, { error: "FOREST_PUBLIC_LOAD_FAILED" });
  }
};

module.exports._test = { applyAuditedCorrection, computeChallengeStatus, shouldExposeChallengeResults };
