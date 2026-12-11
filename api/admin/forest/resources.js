"use strict";

const { requireAppEnv } = require("../../_lib/env");

const APP_ENV = requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SUPABASE_SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;

const {
  send,
  requireForestAdmin,
  resolveForestGameweek
} = require("../../_lib/forest-admin");

async function supabaseRequest(path) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    headers: {
      apikey: SUPABASE_SERVICE_ROLE_KEY,
      Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
      "Content-Type": "application/json"
    }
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

    // Load all Chapter III player states
    let states;
    try {
      states = await supabaseRequest(
        "chapter_player_state?select=player_id,chapter_key,entered_infected,survival_status,infection_status,hearts,medkits,antidotes,pending_antidotes,critical_h2h_wins,win_streak_wins,consecutive_losses,initial_gw14_fpl_points,created_at,updated_at&chapter_key=eq.CHAPTER_III_FOREST&order=player_id.asc"
      );
    } catch (error) {
      console.error("Forest resources load failed:", error);
      return send(res, 502, { error: "FOREST_RESOURCES_LOAD_FAILED" });
    }

    if (!Array.isArray(states)) {
      return send(res, 502, { error: "FOREST_RESOURCES_LOAD_FAILED" });
    }

    if (states.length !== 14) {
      return send(res, 404, {
        error: "FOREST_COHORT_INCOMPLETE",
        detail: `Expected 14 Chapter III player states, found ${states.length}.`
      });
    }

    // Load players for name enrichment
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

    const enrichedStates = states.map((s) => ({
      player_id: s.player_id,
      player_name: playerMap.get(String(s.player_id)) || null,
      entered_infected: s.entered_infected,
      survival_status: s.survival_status,
      infection_status: s.infection_status,
      hearts: s.hearts,
      medkits: s.medkits,
      antidotes: s.antidotes,
      pending_antidotes: s.pending_antidotes,
      critical_h2h_wins: s.critical_h2h_wins,
      win_streak_wins: s.win_streak_wins,
      consecutive_losses: s.consecutive_losses,
      initial_gw14_fpl_points: s.initial_gw14_fpl_points
    }));

    // Verify all players have names
    const missingNames = enrichedStates.filter((s) => !s.player_name);
    if (missingNames.length > 0) {
      return send(res, 502, {
        error: "FOREST_PLAYER_NAMES_MISSING",
        detail: `${missingNames.length} player(s) could not be resolved to names.`
      });
    }

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      player_count: enrichedStates.length,
      players: enrichedStates
    });
  } catch (error) {
    console.error("Forest resources endpoint error:", error);
    return send(res, 500, { error: "FOREST_RESOURCES_ERROR" });
  }
};
