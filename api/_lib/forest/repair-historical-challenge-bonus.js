"use strict";

const {
  send,
  parseJsonBody,
  parsePositiveInt,
  requireForestAdmin,
  callForestRpc
} = require("../forest-admin");

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "POST" });
  if (!admin) return;

  try {
    const body = parseJsonBody(req);
    const assignmentId = parsePositiveInt(body.assignment_id);
    if (!assignmentId) {
      return send(res, 400, { error: "HISTORICAL_CHALLENGE_REPAIR_ASSIGNMENT_INVALID" });
    }
    if (typeof body.reason !== "string" || body.reason.trim().length === 0 || body.reason.trim().length > 500) {
      return send(res, 400, { error: "HISTORICAL_CHALLENGE_REPAIR_REASON_REQUIRED" });
    }

    const rpc = await callForestRpc("forest_apply_historical_challenge_bonus_correction", {
      p_assignment_id: assignmentId,
      p_reason: body.reason.trim(),
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });
    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "HISTORICAL_CHALLENGE_REPAIR_FAILED",
        detail: rpc.data
      });
    }
    return send(res, 200, { success: true, result: rpc.data });
  } catch (error) {
    console.error("Historical Forest challenge bonus repair failed:", error);
    return send(res, 500, { error: "HISTORICAL_CHALLENGE_REPAIR_ERROR" });
  }
};
