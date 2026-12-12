"use strict";

const APP_ENV = require("./_lib/env").requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SUPABASE_KEY = APP_ENV.publishableKey;
if (!SUPABASE_KEY) {
  throw new Error("PUBLISHABLE_KEY_REQUIRED");
}

const CHAPTER_KEY = "CHAPTER_III_FOREST";
const CHAPTER_LABEL = "CHAPTER III — THE FOREST";
const MATCH_STATUSES = new Set(["PENDING", "IN_PROGRESS", "COMPLETED", "CANCELLED"]);
const GAMEWEEK_STATUSES = new Set(["PENDING", "IN_PROGRESS", "COMPLETED", "FINISHED"]);

function send(res, status, data) {
  return res.status(status).json(data);
}

async function supabaseRequest(path) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    headers: { apikey: SUPABASE_KEY, "Content-Type": "application/json" }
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
    const rawGwNumber = req.query?.gw_number;
    const gwNumber = rawGwNumber === undefined || rawGwNumber === null || rawGwNumber === ""
      ? null
      : Number(rawGwNumber);
    if (gwNumber !== null && (!Number.isInteger(gwNumber) || gwNumber < 15 || gwNumber > 22)) {
      return send(res, 400, { error: "INVALID_GAMEWEEK", allowed_range: [15, 22] });
    }

    const gameweekParams = new URLSearchParams();
    gameweekParams.set("select", "id,gw_number,status,chapter");
    gameweekParams.set("chapter", `eq.${CHAPTER_LABEL}`);
    gameweekParams.set("order", "gw_number.asc");
    const gameweekRows = await supabaseRequest(`gameweeks?${gameweekParams.toString()}`);
    const gameweeks = (Array.isArray(gameweekRows) ? gameweekRows : []).filter((gw) => {
      const number = Number(gw?.gw_number);
      if (!Number.isInteger(number) || number < 15 || number > 22) return false;
      return gwNumber === null || number === gwNumber;
    });
    const gameweekIds = gameweeks.map(gw => Number(gw.id))
      .filter(id => Number.isInteger(id) && id > 0);
    const matchRows = gameweekIds.length
      ? await supabaseRequest(
          `matches?select=id,gameweek_id,player_a_id,player_b_id,points_a,points_b,status,winner_id&gameweek_id=in.(${gameweekIds.join(",")})&order=gameweek_id.asc,id.asc`
        )
      : [];
    const matches = Array.isArray(matchRows) ? matchRows : [];

    if (gameweeks.length === 0) {
      return send(res, 200, {
        success: true,
        chapter_key: CHAPTER_KEY,
        gameweeks: [],
        matches: [],
        meta: {
          total_gameweeks: 0,
          total_matches: 0,
          completed_gameweeks: 0,
          completed_matches: 0
        }
      });
    }

    const gwNumberById = new Map();
    const gameweekStatusById = new Map();
    gameweeks.forEach((gw) => {
      if (gw && Number.isFinite(Number(gw.id)) && Number.isFinite(Number(gw.gw_number))) {
        gwNumberById.set(Number(gw.id), Number(gw.gw_number));
        gameweekStatusById.set(Number(gw.id), String(gw.status || "PENDING").trim().toUpperCase());
      }
    });

    const validPlayerIds = new Set();
    matches.forEach((match) => {
      if (Number.isFinite(Number(match.player_a_id))) validPlayerIds.add(Number(match.player_a_id));
      if (Number.isFinite(Number(match.player_b_id))) validPlayerIds.add(Number(match.player_b_id));
    });

    const nameByPlayerId = new Map();
    if (validPlayerIds.size > 0) {
      const ids = Array.from(validPlayerIds).join(",");
      const playerRows = await supabaseRequest(`players?select=id,name&id=in.(${ids})`);
      (Array.isArray(playerRows) ? playerRows : []).forEach((row) => {
        const name = typeof row.name === "string" ? row.name.trim() : "";
        if (row && Number.isFinite(Number(row.id))) {
          nameByPlayerId.set(Number(row.id), name || null);
        }
      });
    }

    const matchesByGameweek = new Map();
    matches.forEach((match) => {
      const gwId = Number(match.gameweek_id);
      if (!Number.isFinite(gwId)) return;
      if (!matchesByGameweek.has(gwId)) matchesByGameweek.set(gwId, []);
      const gwNum = gwNumberById.get(gwId) || null;
      const gwStatus = gameweekStatusById.get(gwId) || "PENDING";
      const status = String(match.status || "PENDING").trim().toUpperCase();
      const pointsA = match.points_a === null || match.points_a === undefined ? null : Number(match.points_a);
      const pointsB = match.points_b === null || match.points_b === undefined ? null : Number(match.points_b);
      const bothScored = pointsA !== null && pointsB !== null;
      let winnerId = match.winner_id === null || match.winner_id === undefined ? null : String(match.winner_id);
      const isCompleted = status === "COMPLETED";
      const isDraw = isCompleted && bothScored && pointsA === pointsB;

      if (!winnerId && isCompleted && bothScored && !isDraw) {
        winnerId = pointsA > pointsB ? String(match.player_a_id) : String(match.player_b_id);
      }

      matchesByGameweek.get(gwId).push({
        match_id: Number(match.id),
        player_a_id: Number(match.player_a_id),
        player_a_name: nameByPlayerId.get(Number(match.player_a_id)) || null,
        player_b_id: Number(match.player_b_id),
        player_b_name: nameByPlayerId.get(Number(match.player_b_id)) || null,
        status: status,
        points_a: pointsA,
        points_b: pointsB,
        winner_id: winnerId,
        is_draw: isDraw,
        gameweek_number: gwNum,
        gameweek_status: gwStatus
      });
    });

    const gameweekSummaries = gameweeks.map((gw) => {
      const gwId = Number(gw.id);
      const gwNum = Number(gw.gw_number);
      const gwStatus = String(gw.status || "PENDING").trim().toUpperCase();
      const gwMatches = matchesByGameweek.get(gwId) || [];
      const completedMatches = gwMatches.filter((m) => m.status === "COMPLETED").length;
      const totalMatches = gwMatches.length;
      const hasFixtures = totalMatches > 0;

      return {
        gameweek_id: gwId,
        gw_number: gwNum,
        status: gwStatus,
        has_fixtures: hasFixtures,
        match_count: totalMatches,
        completed_match_count: completedMatches,
        is_complete: gwStatus === "COMPLETED" || gwStatus === "FINISHED" || (hasFixtures && completedMatches === totalMatches && totalMatches > 0),
        matches: gwMatches
      };
    });

    const totalMatches = matches.length;
    const completedMatches = matches.filter((m) => String(m.status || "").trim().toUpperCase() === "COMPLETED").length;
    const completedGameweeks = gameweekSummaries.filter((g) => g.is_complete).length;

    return send(res, 200, {
      success: true,
      chapter_key: CHAPTER_KEY,
      gameweeks: gameweekSummaries,
      matches: matches,
      meta: {
        total_gameweeks: gameweeks.length,
        total_matches: totalMatches,
        completed_gameweeks: completedGameweeks,
        completed_matches: completedMatches,
        requested_gw: gwNumber
      }
    });
  } catch (error) {
    console.error("Could not load public Forest matches:", error);
    return send(res, 500, { error: "FOREST_MATCHES_LOAD_FAILED" });
  }
};