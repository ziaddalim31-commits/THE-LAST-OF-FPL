"use strict";

const APP_ENV = require("./_lib/env").requireAppEnv();
const { serviceRoleHeaders } = require("./_lib/supabase-headers");

const SUPABASE_URL = APP_ENV.url;
const SUPABASE_KEY = APP_ENV.serviceRoleKey;
if (!SUPABASE_KEY) {
  throw new Error("SERVICE_ROLE_KEY_REQUIRED");
}

function send(res, status, data) {
  return res.status(status).json(data);
}

async function supabaseRequest(path, options = {}) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...options,
    headers: serviceRoleHeaders(SUPABASE_KEY, {
      "Content-Type": "application/json",
      ...options.headers
    })
  });

  const result = await response.json().catch(() => null);

  if (!response.ok) {
    console.error("Supabase request failed:", response.status, result);
    throw new Error("DATABASE_REQUEST_FAILED");
  }

  return result;
}

module.exports = async function handler(req, res) {
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return send(res, 405, { error: "METHOD_NOT_ALLOWED" });
  }

  try {
    const gameweeks = await supabaseRequest(
      "gameweeks?select=id,gw_number,chapter,status&order=gw_number.asc"
    );
    return send(res, 200, { ok: true, gameweeks: Array.isArray(gameweeks) ? gameweeks : [] });
  } catch (error) {
    console.error("Could not load gameweeks:", error);
    return send(res, 500, { error: "GAMEWEEKS_LOAD_FAILED" });
  }
};
