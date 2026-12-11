"use strict";

const {
  send,
  parseJsonBody,
  parsePositiveInt,
  requireForestAdmin,
  resolveForestGameweek,
  callForestRpc
} = require("../../_lib/forest-admin");

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "POST" });
  if (!admin) return;

  try {
    const body = parseJsonBody(req);
    const resolved = await resolveForestGameweek(body.gw_number);
    if (!resolved.ok) {
      return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
    }

    if (!Array.isArray(body.stats) || body.stats.length !== 14) {
      return send(res, 400, {
        error: "INVALID_TIEBREAK_STATS",
        detail: "stats must be an array of 14 player entries."
      });
    }

    const normalizedStats = [];
    const seenPlayers = new Set();
    for (const item of body.stats) {
      const playerId = parsePositiveInt(item?.player_id);
      const viceCaptainPoints = Number(item?.vice_captain_points);
      const benchPoints = Number(item?.bench_points);
      if (
        !playerId ||
        seenPlayers.has(playerId) ||
        !Number.isFinite(viceCaptainPoints) ||
        !Number.isFinite(benchPoints)
      ) {
        return send(res, 400, {
          error: "INVALID_TIEBREAK_STAT_ENTRY",
          detail: "Each entry must have a unique player_id and numeric vice_captain_points and bench_points."
        });
      }
      seenPlayers.add(playerId);
      normalizedStats.push({
        player_id: playerId,
        vice_captain_points: viceCaptainPoints,
        bench_points: benchPoints
      });
    }

    const rpc = await callForestRpc("forest_record_fpl_tiebreak_stats", {
      p_gameweek_id: resolved.gameweekId,
      p_stats: normalizedStats,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });

    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_TIEBREAK_STATS_FAILED",
        detail: rpc.data
      });
    }

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      result: rpc.data
    });
  } catch (error) {
    console.error("Forest tie-break stats recording failed:", error);
    return send(res, 500, { error: "FOREST_TIEBREAK_STATS_ERROR" });
  }
};
