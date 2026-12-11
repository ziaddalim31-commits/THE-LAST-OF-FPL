"use strict";

const { requireAppEnv } = require("../../_lib/env");

const APP_ENV = requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SUPABASE_SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;

const {
  send,
  requireForestAdmin,
  resolveForestGameweek,
  parsePositiveInt
} = require("../../_lib/forest-admin");

const VALID_RESOURCE_TYPES = new Set(["MEDKIT", "ANTIDOTE"]);
const VALID_TRANSACTION_TYPES = new Set([
  "EARNED", "USED", "PENDING_EARNED", "PENDING_PROMOTED", "CORRECTION"
]);

async function supabaseRequest(path) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    headers: {
      apikey: SUPABASE_SERVICE_ROLE_KEY,
      Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
      "Content-Type": "application/json"
    }
  });
  const result = await response.json().catch(() => null);
  if (!response.ok) {
    throw new Error("DATABASE_REQUEST_FAILED");
  }
  return result;
}

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "GET" });
  if (!admin) return;

  try {
    const rawGwNumber = req.query?.gw_number;
    const resolved = await resolveForestGameweek(rawGwNumber);
    if (!resolved.ok) {
      return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
    }

    // Validate optional player_id
    let playerId = null;
    const rawPlayerId = req.query?.player_id;
    if (rawPlayerId !== undefined && rawPlayerId !== null && rawPlayerId !== "") {
      playerId = parsePositiveInt(rawPlayerId);
      if (!playerId) {
        return send(res, 400, { error: "INVALID_PLAYER_ID", detail: "player_id must be a positive integer." });
      }
    }

    // Validate optional resource_type
    const rawResourceType = req.query?.resource_type;
    let resourceType = null;
    if (rawResourceType !== undefined && rawResourceType !== null && rawResourceType !== "") {
      if (!VALID_RESOURCE_TYPES.has(String(rawResourceType).trim().toUpperCase())) {
        return send(res, 400, { error: "INVALID_RESOURCE_TYPE", detail: "resource_type must be MEDKIT or ANTIDOTE." });
      }
      resourceType = String(rawResourceType).trim().toUpperCase();
    }

    // Validate optional transaction_type
    const rawTxType = req.query?.transaction_type;
    let txType = null;
    if (rawTxType !== undefined && rawTxType !== null && rawTxType !== "") {
      if (!VALID_TRANSACTION_TYPES.has(String(rawTxType).trim().toUpperCase())) {
        return send(res, 400, { error: "INVALID_TRANSACTION_TYPE", detail: "transaction_type must be one of EARNED, USED, PENDING_EARNED, PENDING_PROMOTED, CORRECTION." });
      }
      txType = String(rawTxType).trim().toUpperCase();
    }

    // Validate limit
    let limit = 50;
    const rawLimit = req.query?.limit;
    if (rawLimit !== undefined && rawLimit !== null && rawLimit !== "") {
      const parsed = Number(String(rawLimit).trim());
      if (!Number.isInteger(parsed) || parsed < 1 || parsed > 200) {
        return send(res, 400, { error: "INVALID_LIMIT", detail: "limit must be an integer between 1 and 200." });
      }
      limit = parsed;
    }

    // Validate offset
    let offset = 0;
    const rawOffset = req.query?.offset;
    if (rawOffset !== undefined && rawOffset !== null && rawOffset !== "") {
      const parsed = Number(String(rawOffset).trim());
      if (!Number.isInteger(parsed) || parsed < 0) {
        return send(res, 400, { error: "INVALID_OFFSET", detail: "offset must be a nonnegative integer." });
      }
      offset = parsed;
    }

    // Build query string
    const selectFields = "id,chapter_key,player_id,gameweek_id,resource_type,transaction_type,inventory_bucket,quantity,inventory_direction,source_type,reason,idempotency_key,related_transaction_id,actor_user_id,actor_label,created_at";
    let query = `player_resource_transactions?select=${selectFields}&gameweek_id=eq.${resolved.gameweekId}&order=created_at.desc,id.desc&limit=${limit}&offset=${offset}`;

    // Get total count
    let countQuery = `player_resource_transactions?select=id&gameweek_id=eq.${resolved.gameweekId}`;

    if (playerId) {
      query += `&player_id=eq.${playerId}`;
      countQuery += `&player_id=eq.${playerId}`;
    }
    if (resourceType) {
      query += `&resource_type=eq.${resourceType}`;
      countQuery += `&resource_type=eq.${resourceType}`;
    }
    if (txType) {
      query += `&transaction_type=eq.${txType}`;
      countQuery += `&transaction_type=eq.${txType}`;
    }

    // Fetch transactions and count
    let transactions;
    let countRows;
    try {
      transactions = await supabaseRequest(query);
    } catch (error) {
      console.error("Forest resource history load failed:", error);
      return send(res, 502, { error: "FOREST_RESOURCE_HISTORY_LOAD_FAILED" });
    }

    if (!Array.isArray(transactions)) {
      return send(res, 502, { error: "FOREST_RESOURCE_HISTORY_LOAD_FAILED" });
    }

    try {
      countRows = await supabaseRequest(countQuery);
    } catch (error) {
      console.error("Forest resource history count failed:", error);
      return send(res, 502, { error: "FOREST_RESOURCE_HISTORY_COUNT_FAILED" });
    }

    const totalCount = Array.isArray(countRows) ? countRows.length : 0;

    // Load players for name enrichment
    let players = [];
    try {
      players = await supabaseRequest("players?select=id,name");
    } catch (error) {
      console.error("Forest players load failed:", error);
      return send(res, 502, { error: "FOREST_PLAYERS_LOAD_FAILED" });
    }

    const playerMap = new Map();
    if (Array.isArray(players)) {
      for (const p of players) {
        playerMap.set(String(p.id), p.name);
      }
    }

    // Load gameweeks for number (already resolved, but need number for display)
    const gwNumber = resolved.gwNumber;

    const history = transactions.map((t) => ({
      transaction_id: t.id,
      gameweek_number: gwNumber,
      player_id: t.player_id,
      player_name: playerMap.get(String(t.player_id)) || null,
      resource_type: t.resource_type,
      transaction_type: t.transaction_type,
      inventory_bucket: t.inventory_bucket,
      inventory_direction: t.inventory_direction,
      quantity: t.quantity,
      source_type: t.source_type,
      reason: t.reason,
      actor_user_id: t.actor_user_id,
      actor_label: t.actor_label,
      related_transaction_id: t.related_transaction_id,
      created_at: t.created_at
    }));

    return send(res, 200, {
      success: true,
      gw_number: resolved.gwNumber,
      gameweek_id: resolved.gameweekId,
      history,
      total_count: totalCount,
      limit,
      offset
    });
  } catch (error) {
    console.error("Forest resource history endpoint error:", error);
    return send(res, 500, { error: "FOREST_RESOURCE_HISTORY_ERROR" });
  }
};
