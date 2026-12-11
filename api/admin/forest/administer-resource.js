"use strict";

const {
  send,
  parseJsonBody,
  parsePositiveInt,
  requireForestAdmin,
  resolveForestGameweek,
  callForestRpc
} = require("../../_lib/forest-admin");

const VALID_RESOURCE_TYPES = ["MEDKIT", "ANTIDOTE"];
const VALID_USE_CASES = ["HEART_RECOVERY", "CURE_INFECTION", "EXIT_CRITICAL", "CURE_MUTATED"];

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "POST" });
  if (!admin) return;

  try {
    const body = parseJsonBody(req);

    const resolved = await resolveForestGameweek(body.gw_number);
    if (!resolved.ok) {
      return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
    }

    const playerId = parsePositiveInt(body.player_id);
    if (!playerId) {
      return send(res, 400, {
        error: "INVALID_PLAYER_ID",
        detail: "player_id must be a positive integer."
      });
    }

    if (typeof body.resource_type !== "string" || !VALID_RESOURCE_TYPES.includes(body.resource_type)) {
      return send(res, 400, {
        error: "INVALID_RESOURCE_TYPE",
        detail: "resource_type must be MEDKIT or ANTIDOTE."
      });
    }

    if (typeof body.use_case !== "string" || !VALID_USE_CASES.includes(body.use_case)) {
      return send(res, 400, {
        error: "INVALID_USE_CASE",
        detail: "use_case must be one of: HEART_RECOVERY, CURE_INFECTION, EXIT_CRITICAL, CURE_MUTATED."
      });
    }

    const quantity = body.quantity;
    if (typeof quantity !== "number" || !Number.isInteger(quantity) || quantity <= 0) {
      return send(res, 400, {
        error: "INVALID_QUANTITY",
        detail: "quantity must be a positive integer."
      });
    }

    if (typeof body.idempotency_key !== "string" || body.idempotency_key.trim().length === 0) {
      return send(res, 400, {
        error: "IDEMPOTENCY_KEY_REQUIRED",
        detail: "idempotency_key must be a non-empty string."
      });
    }
    if (body.idempotency_key.trim().length > 256) {
      return send(res, 400, {
        error: "IDEMPOTENCY_KEY_TOO_LONG",
        detail: "idempotency_key must be 256 characters or fewer."
      });
    }

    const idempotencyKey = body.idempotency_key.trim();

    const rpc = await callForestRpc("forest_administer_resource", {
      p_gameweek_id: resolved.gameweekId,
      p_player_id: playerId,
      p_resource_type: body.resource_type,
      p_use_case: body.use_case,
      p_quantity: quantity,
      p_idempotency_key: idempotencyKey,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });

    if (!rpc.ok) {
      console.error("Forest administer resource RPC failed:", rpc.data);
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_ADMINISTER_RESOURCE_FAILED",
        detail: "Resource administration failed. Check server logs for details."
      });
    }

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      result: rpc.data
    });
  } catch (error) {
    console.error("Forest administer resource failed:", error);
    return send(res, 500, { error: "FOREST_ADMINISTER_RESOURCE_ERROR" });
  }
};
