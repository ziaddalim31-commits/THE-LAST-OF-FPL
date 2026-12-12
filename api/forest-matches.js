"use strict";

const APP_ENV = require("./_lib/env").requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SUPABASE_KEY = APP_ENV.publishableKey;
if (!SUPABASE_KEY) throw new Error("PUBLISHABLE_KEY_REQUIRED");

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

module.exports = async function handler(req, res) {
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return send(res, 405, { error: "METHOD_NOT_ALLOWED" });
  }

  res.setHeader("Cache-Control", "public, max-age=30, s-maxage=30, stale-while-revalidate=60");

  try {
    const rawGwNumber = req.query && req.query.gw_number;
    const gwNumber = rawGwNumber === undefined || rawGwNumber === null || rawGwNumber === ""
      ? null
      : Number(rawGwNumber);

    if (gwNumber !== null && (!Number.isInteger(gwNumber) || gwNumber < 15 || gwNumber > 22)) {
      return send(res, 400, { error: "INVALID_GAMEWEEK", allowed_range: [15, 22] });
    }

    const gameweekParams = new URLSearchParams();
    gameweekParams.set("select", "id,gw_number,status,chapter");
    gameweekParams.set("chapter", `eq.${CHAPTER_LABEL}`);
    if (gwNumber === null) {
      gameweekParams.set("and", "(gw_number.gte.15,gw_number.lte.22)");
    } else {
      gameweekParams.set("gw_number", `eq.${gwNumber}`);
    }
    gameweekParams.set("order", "gw_number.asc");
    const gameweeks = await supabaseRequest(`gameweeks?${gameweekParams.toString()}`);

    const validGameweeks = (Array.isArray(gameweeks) ? gameweeks : []).filter((row) =>
      row && Number.isFinite(Number(row.id)) && Number.isFinite(Number(row.gw_number))
    );

    if (!validGameweeks.length) {
      return send(res, 200, {
        success: true,
        chapter_key: CHAPTER_KEY,
        gameweeks: [],
        matches: [],
        meta: {
          total_gameweeks: 0,
          total_matches: 0,
          completed_gameweeks: 0,
          completed_matches: 0,
          requested_gw: gwNumber
        }
      });
    }

    const gameweekIds = validGameweeks.map((row) => Number(row.id));
    const idsFilter = gameweekIds.join(",");
    const matchRows = await supabaseRequest(
      `matches?select=id,gameweek_id,player_a_id,player_b_id,points_a,points_b,status,winner_id&gameweek_id=in.(${idsFilter})&order=gameweek_id.asc,id.asc`
    );
    const matches = Array.isArray(matchRows) ? matchRows : [];

    const gwNumberById = new Map();
    const gameweekStatusById = new Map();
    validGameweeks.forEach((gw) => {
      const id = Number(gw.id);
      const number = Number(gw.gw_number);
      const status = String(gw.status || "PENDING").trim().toUpperCase();
      if (!GAMEWEEK_STATUSES.has(status)) throw new Error("UNKNOWN_GAMEWEEK_STATUS");
      gwNumberById.set(id, number);
      gameweekStatusById.set(id, status);
    });

    const validPlayerIds = new Set();
    matches.forEach((match) => {
      if (!match || !MATCH_STATUSES.has(String(match.status || "").trim().toUpperCase())) {
        throw new Error("UNKNOWN_MATCH_STATUS");
      }
      if (Number.isFinite(Number(match.player_a_id))) validPlayerIds.add(Number(match.player_a_id));
      if (Number.isFinite(Number(match.player_b_id))) validPlayerIds.add(Number(match.player_b_id));
    });

    const nameByPlayerId = new Map();
    if (validPlayerIds.size) {
      const ids = Array.from(validPlayerIds).join(",");
      const playerRows = await supabaseRequest(`players?select=id,name&id=in.(${ids})`);
      (Array.isArray(playerRows) ? playerRows : []).forEach((row) => {
        const id = Number(row && row.id);
        if (Number.isFinite(id)) {
          const name = typeof row.name === "string" ? row.name.trim() : "";
          nameByPlayerId.set(id, name || null);
        }
      });
    }

    const matchesByGameweek = new Map();
    matches.forEach((match) => {
      const gwId = Number(match.gameweek_id);
      if (!gwNumberById.has(gwId)) return;
      if (!matchesByGameweek.has(gwId)) matchesByGameweek.set(gwId, []);

      const status = String(match.status || "PENDING").trim().toUpperCase();
      const pointsA = match.points_a === null || match.points_a === undefined ? null : Number(match.points_a);
      const pointsB = match.points_b === null || match.points_b === undefined ? null : Number(match.points_b);
      const bothScored = pointsA !== null && Number.isFinite(pointsA) && pointsB !== null && Number.isFinite(pointsB);
      const isCompleted = status === "COMPLETED";
      const isDraw = isCompleted && bothScored && pointsA === pointsB;
      let winnerId = match.winner_id === null || match.winner_id === undefined ? null : String(match.winner_id);

      if (!winnerId && isCompleted && bothScored && !isDraw) {
        winnerId = pointsA > pointsB ? String(match.player_a_id) : String(match.player_b_id);
      }

      matchesByGameweek.get(gwId).push({
        match_id: Number(match.id),
        player_a_id: Number(match.player_a_id),
        player_a_name: nameByPlayerId.get(Number(match.player_a_id)) || null,
        player_b_id: Number(match.player_b_id),
        player_b_name: nameByPlayerId.get(Number(match.player_b_id)) || null,
        status,
        points_a: pointsA,
        points_b: pointsB,
        winner_id: winnerId,
        is_draw: isDraw,
        gameweek_number: gwNumberById.get(gwId),
        gameweek_status: gameweekStatusById.get(gwId)
      });
    });

    const gameweekSummaries = validGameweeks.map((gw) => {
      const gwId = Number(gw.id);
      const gwNum = Number(gw.gw_number);
      const status = gameweekStatusById.get(gwId);
      const gwMatches = matchesByGameweek.get(gwId) || [];
      const completedMatches = gwMatches.filter((match) => match.status === "COMPLETED").length;
      const totalMatches = gwMatches.length;
      const hasFixtures = totalMatches > 0;

      return {
        gameweek_id: gwId,
        gw_number: gwNum,
        status,
        has_fixtures: hasFixtures,
        match_count: totalMatches,
        completed_match_count: completedMatches,
        is_complete: status === "COMPLETED" || status === "FINISHED" ||
          (hasFixtures && completedMatches === totalMatches),
        matches: gwMatches
      };
    });

    const totalMatches = matches.length;
    const completedMatches = matches.filter((match) =>
      String(match.status || "").trim().toUpperCase() === "COMPLETED"
    ).length;
    const completedGameweeks = gameweekSummaries.filter((gameweek) => gameweek.is_complete).length;

    return send(res, 200, {
      success: true,
      chapter_key: CHAPTER_KEY,
      gameweeks: gameweekSummaries,
      matches,
      meta: {
        total_gameweeks: validGameweeks.length,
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
