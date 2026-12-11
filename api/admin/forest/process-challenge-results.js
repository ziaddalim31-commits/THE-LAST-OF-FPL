"use strict";

const {
  send,
  parseJsonBody,
  parsePositiveInt,
  requireForestAdmin,
  callForestRpc
} = require("../../_lib/forest-admin");

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "POST" });
  if (!admin) return;

  try {
    const body = parseJsonBody(req);

    const assignmentId = parsePositiveInt(body.assignment_id);
    if (!assignmentId) {
      return send(res, 400, {
        error: "INVALID_ASSIGNMENT_ID",
        detail: "assignment_id must be a positive integer."
      });
    }

    if (!Array.isArray(body.results)) {
      return send(res, 400, {
        error: "INVALID_RESULTS",
        detail: "results must be an array."
      });
    }

    const seenEntryIds = new Set();
    const normalizedResults = [];
    let competitiveWinnerCount = 0;

    for (const item of body.results) {
      if (!item || typeof item !== "object" || Array.isArray(item)) {
        return send(res, 400, {
          error: "INVALID_RESULT_ENTRY",
          detail: "Each result must be an object."
        });
      }

      const entryId = parsePositiveInt(item.entry_id);
      if (!entryId) {
        return send(res, 400, {
          error: "INVALID_ENTRY_ID",
          detail: "entry_id must be a positive integer."
        });
      }
      if (seenEntryIds.has(entryId)) {
        return send(res, 400, {
          error: "DUPLICATE_ENTRY_ID",
          detail: `Duplicate entry_id: ${entryId}`
        });
      }
      seenEntryIds.add(entryId);

      if (typeof item.achieved !== "boolean") {
        return send(res, 400, {
          error: "INVALID_ACHIEVED",
          detail: "achieved must be a boolean."
        });
      }

      if (typeof item.competitive_win !== "boolean") {
        return send(res, 400, {
          error: "INVALID_COMPETITIVE_WIN",
          detail: "competitive_win must be a boolean."
        });
      }

      if (item.competitive_win && !item.achieved) {
        return send(res, 400, {
          error: "COMPETITIVE_WIN_REQUIRES_ACHIEVEMENT",
          detail: "competitive_win requires achieved to be true."
        });
      }

      if (item.competitive_win) {
        competitiveWinnerCount++;
        if (competitiveWinnerCount > 1) {
          return send(res, 400, {
            error: "MULTIPLE_COMPETITIVE_WINNERS",
            detail: "At most one competitive winner is allowed."
          });
        }
      }

      normalizedResults.push({
        entry_id: entryId,
        achieved: item.achieved,
        competitive_win: item.competitive_win
      });
    }

    const rpcPayload = {
      p_assignment_id: assignmentId,
      p_results: normalizedResults,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    };

    if (body.idempotency_key !== undefined && body.idempotency_key !== null) {
      if (typeof body.idempotency_key !== "string" || body.idempotency_key.trim().length === 0) {
        return send(res, 400, {
          error: "INVALID_IDEMPOTENCY_KEY",
          detail: "idempotency_key must be a non-empty string if provided."
        });
      }
      rpcPayload.p_idempotency_key = body.idempotency_key.trim();
    }

    const rpc = await callForestRpc("forest_process_challenge_results", rpcPayload);

    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_PROCESS_CHALLENGE_FAILED",
        detail: rpc.data
      });
    }

    return send(res, 200, {
      success: true,
      result: rpc.data
    });
  } catch (error) {
    console.error("Forest process challenge results failed:", error);
    return send(res, 500, { error: "FOREST_PROCESS_CHALLENGE_ERROR" });
  }
};
