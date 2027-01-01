"use strict";

const {
  send,
  parseJsonBody,
  parsePositiveInt,
  requireForestAdmin,
  callForestRpc
} = require("../forest-admin");

const EXPECTED_ENTRY_IDS = Array.from({ length: 14 }, (_, index) => 75 + index);

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "POST" });
  if (!admin) return;

  try {
    const body = parseJsonBody(req);
    const assignmentId = parsePositiveInt(body.assignment_id);
    if (!assignmentId || !Array.isArray(body.results)) {
      return send(res, 400, { error: "GW18_REPAIR_INVALID_INPUT" });
    }

    const byId = new Map();
    for (const item of body.results) {
      if (!item || typeof item !== "object" || Array.isArray(item)) {
        return send(res, 400, { error: "GW18_REPAIR_INVALID_RESULT" });
      }
      const entryId = parsePositiveInt(item.entry_id);
      if (!entryId || typeof item.achieved !== "boolean" ||
          typeof item.competitive_win !== "boolean" || byId.has(entryId)) {
        return send(res, 400, { error: "GW18_REPAIR_INVALID_RESULT" });
      }
      byId.set(entryId, {
        entry_id: entryId,
        achieved: item.achieved,
        competitive_win: item.competitive_win
      });
    }

    const actualIds = [...byId.keys()].sort((a, b) => a - b);
    if (actualIds.length !== EXPECTED_ENTRY_IDS.length ||
        actualIds.some((id, index) => id !== EXPECTED_ENTRY_IDS[index])) {
      return send(res, 409, { error: "GW18_REPAIR_ENTRY_SET_MISMATCH" });
    }

    const results = [...byId.values()].sort((a, b) => a.entry_id - b.entry_id);
    const achievers = results.filter(item => item.achieved);
    const winners = results.filter(item => item.competitive_win);
    if (achievers.length !== 12 || winners.length !== 1 ||
        winners[0].entry_id !== 87 || !winners[0].achieved) {
      return send(res, 409, { error: "GW18_REPAIR_EXPECTED_OUTCOME_MISMATCH" });
    }

    const rpc = await callForestRpc("forest_repair_gw18_bench_challenge", {
      p_assignment_id: assignmentId,
      p_results: results,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });
    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "GW18_REPAIR_FAILED",
        detail: rpc.data
      });
    }
    return send(res, 200, { success: true, result: rpc.data });
  } catch (error) {
    console.error("GW18 Bench of Legends repair failed:", error);
    return send(res, 500, { error: "GW18_REPAIR_ERROR" });
  }
};

module.exports._test = { EXPECTED_ENTRY_IDS };
