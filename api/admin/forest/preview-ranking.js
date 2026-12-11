"use strict";

const {
  send,
  parseJsonBody,
  requireForestAdmin,
  resolveForestGameweek,
  callForestRpc
} = require("../../_lib/forest-admin");

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { methods: ["GET", "POST"] });
  if (!admin) return;

  try {
    const body = req.method === "POST" ? parseJsonBody(req) : {};
    const rawGwNumber = req.method === "GET" ? req.query?.gw_number : body.gw_number;
    const resolved = await resolveForestGameweek(rawGwNumber);
    if (!resolved.ok) {
      return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
    }

    const rpc = await callForestRpc("forest_preview_survival_ranking", {
      p_gameweek_id: resolved.gameweekId
    });

    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_PREVIEW_FAILED",
        detail: rpc.data
      });
    }

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      preview: rpc.data
    });
  } catch (error) {
    console.error("Forest preview ranking failed:", error);
    return send(res, 500, { error: "FOREST_PREVIEW_ERROR" });
  }
};
