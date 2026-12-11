"use strict";

const APP_ENV = require("./env").requireAppEnv();

const SUPABASE_URL = APP_ENV.url;
const SUPABASE_ANON_KEY = APP_ENV.publishableKey;
const SUPABASE_SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;

function send(res, status, data) {
  return res.status(status).json(data);
}

function isForestAdminEnabled(env = process.env) {
  return String(env.ENABLE_FOREST_ADMIN || "").trim().toLowerCase() === "true";
}

function parseJsonBody(req) {
  if (req.body && typeof req.body === "object") return req.body;
  if (typeof req.body === "string" && req.body.trim()) {
    return JSON.parse(req.body);
  }
  return {};
}

function parsePositiveInt(value) {
  if (typeof value === "number") {
    return Number.isInteger(value) && value > 0 ? value : null;
  }
  if (typeof value === "string" && /^\d+$/.test(value.trim())) {
    const parsed = Number(value.trim());
    return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
  }
  return null;
}

async function verifyAdminToken(token) {
  try {
    const auth = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
      headers: {
        apikey: SUPABASE_ANON_KEY,
        Authorization: `Bearer ${token}`
      }
    });
    if (!auth.ok) return { ok: false, status: 403, error: "ACCESS_DENIED" };

    const user = await auth.json().catch(() => null);
    if (!user || !user.id) return { ok: false, status: 403, error: "ACCESS_DENIED" };

    const roleCheck = await fetch(`${SUPABASE_URL}/rest/v1/rpc/is_site_admin`, {
      method: "POST",
      headers: {
        apikey: SUPABASE_ANON_KEY,
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json"
      },
      body: "{}"
    });

    if (!roleCheck.ok || (await roleCheck.json().catch(() => null)) !== true) {
      return { ok: false, status: 403, error: "ACCESS_DENIED" };
    }

    return {
      ok: true,
      admin: {
        id: String(user.id),
        label: String(user.email || user.user_metadata?.full_name || user.id)
      }
    };
  } catch (error) {
    console.error("Admin auth verification error:", error);
    return { ok: false, status: 502, error: "AUTH_VERIFICATION_FAILED" };
  }
}

async function requireForestAdmin(req, res, options = {}) {
  const allowedMethods = Array.isArray(options.methods)
    ? options.methods
    : [options.method || "POST"];

  if (!allowedMethods.includes(req.method)) {
    res.setHeader("Allow", allowedMethods.join(", "));
    send(res, 405, { error: "METHOD_NOT_ALLOWED" });
    return null;
  }

  if (!isForestAdminEnabled()) {
    send(res, 403, {
      error: "FOREST_ADMIN_DISABLED",
      detail: "Chapter III Forest admin actions are disabled by default."
    });
    return null;
  }

  if (!SUPABASE_URL || !SUPABASE_ANON_KEY || !SUPABASE_SERVICE_ROLE_KEY) {
    send(res, 500, { error: "SERVER_CONFIGURATION_ERROR" });
    return null;
  }

  const authorization = req.headers.authorization || "";
  const userToken = authorization.startsWith("Bearer ") ? authorization.slice(7).trim() : "";
  if (!userToken) {
    send(res, 401, { error: "AUTHENTICATION_REQUIRED" });
    return null;
  }

  const authResult = await verifyAdminToken(userToken);
  if (!authResult.ok) {
    send(res, authResult.status, { error: authResult.error });
    return null;
  }

  return authResult.admin;
}

function isChapterThree(chapter) {
  const normalized = String(chapter || "").trim().toUpperCase();
  return normalized === "CHAPTER III" || normalized === "THE FOREST" || normalized.startsWith("CHAPTER III");
}

async function resolveForestGameweek(rawGwNumber, fetchImpl = fetch) {
  const gwNumber = parsePositiveInt(rawGwNumber);
  if (!gwNumber || gwNumber < 15 || gwNumber > 22) {
    return {
      ok: false,
      status: 400,
      error: "INVALID_GW_NUMBER",
      detail: "gw_number must be an integer between 15 and 22."
    };
  }

  let response;
  try {
    response = await fetchImpl(
      `${SUPABASE_URL}/rest/v1/gameweeks?select=id,gw_number,chapter,status&gw_number=eq.${encodeURIComponent(gwNumber)}`,
      {
        headers: {
          apikey: SUPABASE_SERVICE_ROLE_KEY,
          Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
          "Content-Type": "application/json"
        }
      }
    );
  } catch (error) {
    console.error("Gameweek lookup network error:", error);
    return { ok: false, status: 502, error: "GAMEWEEK_LOOKUP_FAILED" };
  }

  const rows = await response.json().catch(() => null);
  if (!response.ok || !Array.isArray(rows)) {
    return { ok: false, status: 502, error: "GAMEWEEK_LOOKUP_FAILED" };
  }

  if (rows.length === 0) {
    return {
      ok: false,
      status: 404,
      error: "GAMEWEEK_NOT_FOUND",
      detail: `No gameweek found for GW${gwNumber}.`
    };
  }

  if (rows.length > 1) {
    return {
      ok: false,
      status: 409,
      error: "DUPLICATE_GAMEWEEK",
      detail: `Multiple gameweek records found for GW${gwNumber}.`
    };
  }

  const gameweek = rows[0];
  if (!isChapterThree(gameweek.chapter)) {
    return {
      ok: false,
      status: 400,
      error: "WRONG_CHAPTER",
      detail: `GW${gwNumber} does not belong to Chapter III.`
    };
  }

  const gameweekId = parsePositiveInt(gameweek.id);
  if (!gameweekId) {
    return { ok: false, status: 502, error: "GAMEWEEK_ID_INVALID" };
  }

  return {
    ok: true,
    gwNumber,
    gameweekId,
    gameweek
  };
}

async function callForestRpc(rpcName, payload) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${rpcName}`, {
    method: "POST",
    headers: {
      apikey: SUPABASE_SERVICE_ROLE_KEY,
      Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
      "Content-Type": "application/json"
    },
    body: JSON.stringify(payload)
  });

  const data = await response.json().catch(() => null);
  return { ok: response.ok, status: response.status, data };
}

module.exports = {
  send,
  isForestAdminEnabled,
  parseJsonBody,
  parsePositiveInt,
  requireForestAdmin,
  resolveForestGameweek,
  callForestRpc
};
