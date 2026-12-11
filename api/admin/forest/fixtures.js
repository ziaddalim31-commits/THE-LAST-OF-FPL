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

    let matches;
    try {
      matches = await supabaseRequest(
        `matches?select=id,gameweek_id,player_a_id,player_b_id,points_a,points_b,status&gameweek_id=eq.${resolved.gameweekId}&order=id.asc`
      );
    } catch (error) {
      console.error("Forest fixtures load failed:", error);
      return send(res, 502, { error: "FOREST_FIXTURES_LOAD_FAILED" });
    }

    if (!Array.isArray(matches)) {
      return send(res, 502, { error: "FOREST_FIXTURES_LOAD_FAILED" });
    }

    if (matches.length === 0) {
      return send(res, 404, {
        error: "FOREST_NO_FIXTURES",
        detail: "No fixtures have been generated for this gameweek."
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

    const enrichedMatches = matches.map((m) => ({
      match_id: m.id,
      player_a_id: m.player_a_id,
      player_a_name: playerMap.get(String(m.player_a_id)) || null,
      player_b_id: m.player_b_id,
      player_b_name: playerMap.get(String(m.player_b_id)) || null,
      status: m.status,
      points_a: m.points_a,
      points_b: m.points_b
    }));

    // Check for already-confirmed results
    const alreadyConfirmed = enrichedMatches.some(
      (m) => m.status === "COMPLETED" || m.points_a !== null || m.points_b !== null
    );

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      match_count: enrichedMatches.length,
      already_confirmed: alreadyConfirmed,
      matches: enrichedMatches
    });
  } catch (error) {
    console.error("Forest fixtures endpoint error:", error);
    return send(res, 500, { error: "FOREST_FIXTURES_ERROR" });
  }
};
