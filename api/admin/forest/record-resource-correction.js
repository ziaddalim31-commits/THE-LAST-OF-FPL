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
const VALID_INVENTORY_BUCKETS = ["ACTUAL", "PENDING"];
const VALID_DIRECTIONS = ["INCREASE", "DECREASE"];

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

    if (typeof body.inventory_bucket !== "string" || !VALID_INVENTORY_BUCKETS.includes(body.inventory_bucket)) {
      return send(res, 400, {
        error: "INVALID_INVENTORY_BUCKET",
        detail: "inventory_bucket must be ACTUAL or PENDING."
      });
    }

    if (typeof body.direction !== "string" || !VALID_DIRECTIONS.includes(body.direction)) {
      return send(res, 400, {
        error: "INVALID_DIRECTION",
        detail: "direction must be INCREASE or DECREASE."
      });
    }

    const quantity = body.quantity;
    if (typeof quantity !== "number" || !Number.isInteger(quantity) || quantity <= 0) {
      return send(res, 400, {
        error: "INVALID_QUANTITY",
        detail: "quantity must be a positive integer."
      });
    }

    if (typeof body.reason !== "string" || body.reason.trim().length === 0) {
      return send(res, 400, {
        error: "REASON_REQUIRED",
        detail: "reason must be a non-empty string."
      });
    }
    if (body.reason.trim().length > 500) {
      return send(res, 400, {
        error: "REASON_TOO_LONG",
        detail: "reason must be 500 characters or fewer."
      });
    }
    const reason = body.reason.trim();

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

    const rpc = await callForestRpc("forest_record_resource_correction", {
      p_player_id: playerId,
      p_resource_type: body.resource_type,
      p_inventory_bucket: body.inventory_bucket,
      p_direction: body.direction,
      p_quantity: quantity,
      p_reason: reason,
      p_idempotency_key: idempotencyKey,
      p_gameweek_id: resolved.gameweekId,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });

    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_RECORD_CORRECTION_FAILED",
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
    console.error("Forest record resource correction failed:", error);
    return send(res, 500, { error: "FOREST_RECORD_CORRECTION_ERROR" });
  }
};
