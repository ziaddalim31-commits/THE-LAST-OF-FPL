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

    // Resolve the gameweek by number (preferred) or by id.
    let gameweekId = null;
    if (body.gw_number !== undefined && body.gw_number !== null) {
      const resolved = await resolveForestGameweek(body.gw_number);
      if (!resolved.ok) {
        return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
      }
      gameweekId = resolved.gameweekId;
    } else {
      gameweekId = parsePositiveInt(body.gameweek_id);
    }
    if (!gameweekId) {
      return send(res, 400, {
        error: "INVALID_GAMEWEEK",
        detail: "gw_number or gameweek_id must be provided."
      });
    }

    const challengeId = parsePositiveInt(body.challenge_id);
    if (!challengeId) {
      return send(res, 400, {
        error: "INVALID_CHALLENGE_ID",
        detail: "challenge_id must be a positive integer."
      });
    }

    if (!Array.isArray(body.player_ids) || body.player_ids.length === 0) {
      return send(res, 400, {
        error: "INVALID_PLAYER_IDS",
        detail: "player_ids must be a non-empty array."
      });
    }

    const seenPlayerIds = new Set();
    const normalizedPlayerIds = [];
    for (const raw of body.player_ids) {
      const playerId = parsePositiveInt(raw);
      if (!playerId) {
        return send(res, 400, {
          error: "INVALID_PLAYER_ID",
          detail: "Every player_id must be a positive integer."
        });
      }
      if (seenPlayerIds.has(playerId)) {
        return send(res, 400, {
          error: "DUPLICATE_PLAYER_ID",
          detail: `Duplicate player_id: ${playerId}`
        });
      }
      seenPlayerIds.add(playerId);
      normalizedPlayerIds.push(playerId);
    }

    const optionalTimestamp = (value, field) => {
      if (value === undefined || value === null) return { ok: true, value: null };
      if (typeof value !== "string" || Number.isNaN(Date.parse(value))) {
        return { ok: false, value: null, field };
      }
      return { ok: true, value };
    };

    const opensAt = optionalTimestamp(body.opens_at, "opens_at");
    if (!opensAt.ok) {
      return send(res, 400, { error: "INVALID_OPENS_AT", detail: "opens_at must be an ISO timestamp if provided." });
    }
    const deadlineAt = optionalTimestamp(body.deadline_at, "deadline_at");
    if (!deadlineAt.ok) {
      return send(res, 400, { error: "INVALID_DEADLINE_AT", detail: "deadline_at must be an ISO timestamp if provided." });
    }

    let idempotencyKey = null;
    if (body.idempotency_key !== undefined && body.idempotency_key !== null) {
      if (typeof body.idempotency_key !== "string" || body.idempotency_key.trim().length === 0) {
        return send(res, 400, {
          error: "INVALID_IDEMPOTENCY_KEY",
          detail: "idempotency_key must be a non-empty string if provided."
        });
      }
      idempotencyKey = body.idempotency_key.trim();
    }

    const rpc = await callForestRpc("forest_create_challenge_assignment", {
      p_gameweek_id: gameweekId,
      p_challenge_id: challengeId,
      p_player_ids: normalizedPlayerIds,
      p_opens_at: opensAt.value,
      p_deadline_at: deadlineAt.value,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label,
      p_idempotency_key: idempotencyKey
    });

    if (!rpc.ok) {
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_CREATE_CHALLENGE_ASSIGNMENT_FAILED",
        detail: rpc.data
      });
    }

    return send(res, 200, {
      success: true,
      result: rpc.data
    });
  } catch (error) {
    console.error("Forest create challenge assignment failed:", error);
    return send(res, 500, { error: "FOREST_CREATE_CHALLENGE_ASSIGNMENT_ERROR" });
  }
};
