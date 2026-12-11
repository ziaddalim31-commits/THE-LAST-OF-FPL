"use strict";

// CHAPTER III — THE FOREST: read-only current-state endpoint.
// Returns the initialized Chapter III cohort (if any) without requiring
// a gameweek. GET only; protected by requireForestAdmin (server-side
// ENABLE_FOREST_ADMIN flag + authenticated site-admin token).
// Chapter III only: chapter_key = 'CHAPTER_III_FOREST'.

const { requireAppEnv } = require("../../_lib/env");

const APP_ENV = requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SUPABASE_SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;

const {
  send,
  requireForestAdmin
} = require("../../_lib/forest-admin");

const CHAPTER_KEY = "CHAPTER_III_FOREST";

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
    let states;
    try {
      states = await supabaseRequest(
        "chapter_player_state?select=player_id,entered_infected,infection_status,survival_status,hearts,initial_gw14_fpl_points&chapter_key=eq.CHAPTER_III_FOREST&order=player_id.asc"
      );
    } catch (error) {
      console.error("Forest state load failed:", error);
      return send(res, 502, { error: "FOREST_STATE_LOAD_FAILED" });
    }

    if (!Array.isArray(states)) {
      return send(res, 502, { error: "FOREST_STATE_LOAD_FAILED" });
    }

    const initialized = states.length === 14;

    if (states.length === 0) {
      return send(res, 200, {
        success: true,
        chapter_key: CHAPTER_KEY,
        initialized: false,
        player_count: 0,
        infected_count: 0,
        clean_count: 0,
        mutated_count: 0,
        total_hearts: 0,
        players: []
      });
    }

    let players = [];
    try {
      players = await supabaseRequest("players?select=id,name");
    } catch (error) {
      console.error("Forest state players load failed:", error);
      return send(res, 502, { error: "FOREST_PLAYERS_LOAD_FAILED" });
    }

    const playerMap = new Map();
    if (Array.isArray(players)) {
      for (const p of players) {
        playerMap.set(String(p.id), p.name);
      }
    }

    const enriched = states.map((s) => ({
      player_id: s.player_id,
      player_name: playerMap.get(String(s.player_id)) || null,
      infection_status: s.infection_status,
      survival_status: s.survival_status,
      entered_infected: s.entered_infected,
      hearts: s.hearts,
      initial_gw14_fpl_points: s.initial_gw14_fpl_points
    }));

    const missingNames = enriched.filter((s) => !s.player_name);
    if (missingNames.length > 0) {
      return send(res, 502, {
        error: "FOREST_PLAYER_NAMES_MISSING",
        detail: `${missingNames.length} player(s) could not be resolved to names.`
      });
    }

    const countStatus = (value) =>
      enriched.filter((p) => String(p.infection_status || "").toUpperCase() === value).length;

    return send(res, 200, {
      success: true,
      chapter_key: CHAPTER_KEY,
      initialized,
      player_count: enriched.length,
      infected_count: countStatus("INFECTED"),
      clean_count: countStatus("CLEAN"),
      mutated_count: countStatus("MUTATED"),
      total_hearts: enriched.reduce((sum, p) => sum + (Number(p.hearts) || 0), 0),
      players: enriched
    });
  } catch (error) {
    console.error("Forest state endpoint error:", error);
    return send(res, 500, { error: "FOREST_STATE_ERROR" });
  }
};
