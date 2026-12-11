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
    const topPlayerId = parsePositiveInt(body.top_player_id);
    const bottomPlayerId = parsePositiveInt(body.bottom_player_id);
    const reason = typeof body.reason === "string" ? body.reason.trim() : "";

    if (!topPlayerId || !bottomPlayerId || topPlayerId === bottomPlayerId) {
      return send(res, 400, {
        error: "INVALID_TIE_RESOLUTION_PLAYERS",
        detail: "top_player_id and bottom_player_id must be distinct valid player IDs."
      });
    }
    if (!reason) {
      return send(res, 400, {
        error: "REASON_REQUIRED",
        detail: "An administrative decision reason is required."
      });
    }

    const resolved = await resolveForestGameweek(body.gw_number);
    if (!resolved.ok) {
      return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
    }

    const rpc = await callForestRpc("forest_record_ranking_tie_resolution", {
      p_target_gameweek_id: resolved.gameweekId,
      p_top_player_id: topPlayerId,
      p_bottom_player_id: bottomPlayerId,
      p_reason: reason,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });

    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_TIE_RESOLUTION_FAILED",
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
    console.error("Forest tie resolution failed:", error);
    return send(res, 500, { error: "FOREST_TIE_RESOLUTION_ERROR" });
  }
};
