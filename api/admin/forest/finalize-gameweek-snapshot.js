"use strict";

const {
  send,
  parseJsonBody,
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

    const rpc = await callForestRpc("forest_finalize_gameweek_snapshot", {
      p_gameweek_id: resolved.gameweekId,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });

    if (!rpc.ok) {
      console.error("Forest finalize snapshot RPC failed:", rpc.data);
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_FINALIZE_SNAPSHOT_FAILED",
        detail: "Finalize snapshot failed. Check server logs for details."
      });
    }

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      result: rpc.data
    });
  } catch (error) {
    console.error("Forest finalize gameweek snapshot failed:", error);
    return send(res, 500, { error: "FOREST_FINALIZE_SNAPSHOT_ERROR" });
  }
};
