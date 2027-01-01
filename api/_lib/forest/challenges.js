"use strict";

const { requireAppEnv } = require("../env");
const { serviceRoleHeaders } = require("../supabase-headers");

const APP_ENV = requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SUPABASE_SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;

const {
  send,
  requireForestAdmin,
  resolveForestGameweek
} = require("../forest-admin");

function enrichChallengeEntries(entries, playerMap, assignment, correction = null) {
  const proposedResults = new Map();
  if (Array.isArray(assignment?.results_payload)) {
    for (const result of assignment.results_payload) {
      if (result && Number.isInteger(Number(result.entry_id))) {
        proposedResults.set(Number(result.entry_id), result);
      }
    }
  }
  const correctedResults = new Map();
  if (Array.isArray(correction?.corrected_results)) {
    for (const result of correction.corrected_results) {
      if (result && Number.isInteger(Number(result.player_id))) correctedResults.set(Number(result.player_id), result);
    }
  }
  return entries.map((entry) => {
    const proposed = proposedResults.get(Number(entry.id));
    const corrected = correctedResults.get(Number(entry.player_id));
    return {
      entry_id: entry.id,
      player_id: entry.player_id,
      player_name: playerMap.get(String(entry.player_id)) || null,
      eligibility_status_at_entry: entry.eligibility_status_at_entry,
      entry_status: corrected ? (corrected.achieved ? "ACHIEVED" : "FAILED") : entry.entry_status,
      achieved: corrected ? corrected.achieved === true : (typeof entry.achieved === "boolean" ? entry.achieved : (proposed?.achieved === true)),
      competitive_win: corrected ? corrected.competitive_win === true : (typeof entry.competitive_win === "boolean" ? entry.competitive_win : (proposed?.competitive_win === true)),
      achievement_evidence: proposed?.achievement_evidence || (corrected?.achieved ? { summary_ar: "مجموع نقاط اللاعبين الأربعة في الاحتياط بلغ 7 نقاط أو أكثر (الشرط 7)", players: [] } : null),
      result_recorded_at: entry.result_recorded_at,
      result_recorded_by: entry.result_recorded_by
    };
  });
}

async function supabaseRequest(path) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    headers: serviceRoleHeaders(SUPABASE_SERVICE_ROLE_KEY, { "Content-Type": "application/json" })
  });
  const result = await response.json().catch(() => null);
  if (!response.ok) {
    throw new Error("DATABASE_REQUEST_FAILED");
  }
  return result;
}

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "GET" });
  if (!admin) return;

  try {
    const rawGwNumber = req.query?.gw_number;
    const resolved = await resolveForestGameweek(rawGwNumber);
    if (!resolved.ok) {
      return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
    }

    // Query all challenge assignments for this gameweek (a gameweek may
    // have more than one challenge assignment).
    let assignments;
    try {
      assignments = await supabaseRequest(
        `forest_challenge_assignments?select=id,chapter_key,gameweek_id,challenge_id,opens_at,deadline_at,assigned_by,created_at,results_processed_at,results_payload,results_recorded_by,results_idempotency_key&gameweek_id=eq.${resolved.gameweekId}&order=id.asc`
      );
    } catch (error) {
      console.error("Forest challenges load failed:", error);
      return send(res, 502, { error: "FOREST_CHALLENGES_LOAD_FAILED" });
    }

    if (!Array.isArray(assignments)) {
      return send(res, 502, { error: "FOREST_CHALLENGES_LOAD_FAILED" });
    }

    if (assignments.length === 0) {
      return send(res, 404, {
        error: "FOREST_NO_CHALLENGE_ASSIGNMENT",
        detail: "No challenge assignment found for this gameweek."
      });
    }

    // Load players once for name enrichment.
    let players = [];
    try {
      players = await supabaseRequest("players?select=id,name");
    } catch (error) {
      console.error("Forest players load failed:", error);
      return send(res, 502, { error: "FOREST_PLAYERS_LOAD_FAILED" });
    }

    const playerMap = new Map();
    if (Array.isArray(players)) {
      for (const p of players) {
        playerMap.set(String(p.id), p.name);
      }
    }

    const challengeItems = [];

    for (const assignment of assignments) {
      let challenge = null;
      try {
        const challenges = await supabaseRequest(
          `forest_challenges?select=id,challenge_code,title,description,challenge_type,reward_medkits,reward_antidotes,reward_bonus_points,reward_achievement_points,reward_competitive_win_points,is_active&id=eq.${assignment.challenge_id}`
        );
        if (Array.isArray(challenges) && challenges.length > 0) {
          challenge = challenges[0];
        }
      } catch (error) {
        console.error("Forest challenge detail load failed:", error);
        return send(res, 502, { error: "FOREST_CHALLENGE_DETAIL_LOAD_FAILED" });
      }

      if (!challenge) {
        return send(res, 404, {
          error: "FOREST_CHALLENGE_NOT_FOUND",
          detail: "Challenge definition not found."
        });
      }

      let entries = [];
      try {
        entries = await supabaseRequest(
          `forest_challenge_entries?select=id,chapter_key,assignment_id,gameweek_id,player_id,eligibility_status_at_entry,entered_at,entry_status,achieved,competitive_win,result_recorded_at,result_recorded_by,result_notes,idempotency_key&assignment_id=eq.${assignment.id}&order=id.asc`
        );
      } catch (error) {
        console.error("Forest challenge entries load failed:", error);
        return send(res, 502, { error: "FOREST_CHALLENGE_ENTRIES_LOAD_FAILED" });
      }

      if (!Array.isArray(entries)) {
        return send(res, 502, { error: "FOREST_CHALLENGE_ENTRIES_LOAD_FAILED" });
      }

      let correction = null;
      try {
        const corrections = await supabaseRequest(
          "forest_challenge_result_corrections?select=correction_code,corrected_results,created_at,actor_user_id&assignment_id=eq." + assignment.id
        );
        if (Array.isArray(corrections) && corrections.length === 1) correction = corrections[0];
      } catch (error) {
        // Before the audited-repair migration is installed, keep the existing
        // challenge response available. The correction table is read-only here.
        correction = null;
      }

      const enrichedEntries = enrichChallengeEntries(entries, playerMap, assignment, correction);

      challengeItems.push({
        assignment: {
          assignment_id: assignment.id,
          gameweek_id: assignment.gameweek_id,
          challenge_id: assignment.challenge_id,
          opens_at: assignment.opens_at,
          deadline_at: assignment.deadline_at,
          created_at: assignment.created_at,
          results_processed_at: assignment.results_processed_at,
          results_payload: assignment.results_payload,
          results_idempotency_key: assignment.results_idempotency_key
        },
        challenge: {
          challenge_id: challenge.id,
          challenge_code: challenge.challenge_code,
          title: challenge.title,
          description: correction?.correction_code === "GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1"
            ? "مجموع نقاط اللاعبين الأربعة في الاحتياط يجب أن يبلغ 7 نقاط على الأقل."
            : challenge.description,
          challenge_type: challenge.challenge_type,
          reward_medkits: challenge.reward_medkits,
          reward_antidotes: challenge.reward_antidotes,
          reward_bonus_points: challenge.reward_bonus_points ?? 0,
          reward_achievement_points: challenge.reward_achievement_points,
          reward_competitive_win_points: challenge.reward_competitive_win_points,
          is_active: challenge.is_active
        },
        entry_count: enrichedEntries.length,
        entries: enrichedEntries
      });
    }

    const first = challengeItems[0];

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      assignment_count: challengeItems.length,
      challenges: challengeItems,
      // Legacy singular fields mirror the first assignment for
      // backward compatibility with single-challenge gameweeks.
      assignment: first.assignment,
      challenge: first.challenge,
      entry_count: first.entry_count,
      entries: first.entries
    });
  } catch (error) {
    console.error("Forest challenges endpoint error:", error);
    return send(res, 500, { error: "FOREST_CHALLENGES_ERROR" });
  }
};

module.exports._test = { enrichChallengeEntries };
