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

    if (!Array.isArray(body.results) || body.results.length !== 7) {
      return send(res, 400, {
        error: "INVALID_RESULTS",
        detail: "results must be an array of exactly 7 entries."
      });
    }

    const seenMatchIds = new Set();
    const normalizedResults = [];

    for (const item of body.results) {
      const matchId = parsePositiveInt(item?.match_id);
      if (!matchId) {
        return send(res, 400, {
          error: "INVALID_MATCH_ID",
          detail: "match_id must be a positive integer."
        });
      }
      if (seenMatchIds.has(matchId)) {
        return send(res, 400, {
          error: "DUPLICATE_MATCH_ID",
          detail: `Duplicate match_id: ${matchId}`
        });
      }
      seenMatchIds.add(matchId);

      const pointsA = item?.points_a;
      if (typeof pointsA !== "number" || !Number.isInteger(pointsA) || pointsA < 0) {
        return send(res, 400, {
          error: "INVALID_POINTS_A",
          detail: "points_a must be a non-negative integer."
        });
      }

      const pointsB = item?.points_b;
      if (typeof pointsB !== "number" || !Number.isInteger(pointsB) || pointsB < 0) {
        return send(res, 400, {
          error: "INVALID_POINTS_B",
          detail: "points_b must be a non-negative integer."
        });
      }

      normalizedResults.push({
        match_id: matchId,
        points_a: pointsA,
        points_b: pointsB
      });
    }

    // Validate optional idempotency key
    let cleanKey = null;
    if (body.idempotency_key !== undefined && body.idempotency_key !== null) {
      if (typeof body.idempotency_key !== "string" || body.idempotency_key.trim().length === 0) {
        return send(res, 400, {
          error: "INVALID_IDEMPOTENCY_KEY",
          detail: "idempotency_key must be a non-empty string."
        });
      }
      if (body.idempotency_key.trim().length > 256) {
        return send(res, 400, {
          error: "IDEMPOTENCY_KEY_TOO_LONG",
          detail: "idempotency_key must be 256 characters or fewer."
        });
      }
      cleanKey = body.idempotency_key.trim();
    }

    const rpc = await callForestRpc("forest_confirm_h2h_results", {
      p_gameweek_id: resolved.gameweekId,
      p_results: normalizedResults,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label,
      p_idempotency_key: cleanKey
    });

    if (!rpc.ok) {
      const rpcError = rpc.data?.error || rpc.data?.message || "";
      if (rpcError === "FOREST_H2H_IDEMPOTENCY_KEY_CONFLICT") {
        return send(res, 409, {
          error: "FOREST_H2H_IDEMPOTENCY_KEY_CONFLICT",
          detail: "A different idempotency key was already used for this gameweek."
        });
      }
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_CONFIRM_H2H_FAILED",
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
    console.error("Forest confirm H2H failed:", error);
    return send(res, 500, { error: "FOREST_CONFIRM_H2H_ERROR" });
  }
};
