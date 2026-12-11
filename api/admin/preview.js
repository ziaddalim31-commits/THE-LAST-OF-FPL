"use strict";

const APP_ENV = require("../_lib/env").requireAppEnv();

const liveHandler = require("../live");

const { loadGameweekApplyPreview } = require("../_lib/gameweek-apply-preview");

const SUPABASE_URL = APP_ENV.url;
const SUPABASE_ANON_KEY = APP_ENV.publishableKey;
const SUPABASE_SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;

function send(res, status, data) { return res.status(status).json(data); }

async function db(path) {
    const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
        headers: { apikey: SUPABASE_SERVICE_ROLE_KEY, Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}` }
    });
    const data = await response.json().catch(() => null);
    if (!response.ok) throw new Error("DATABASE_READ_FAILED");
    return data;
}

async function requireAdmin(token) {
    const auth = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
        headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${token}` }
    });
    if (!auth.ok) return false;
    const response = await fetch(`${SUPABASE_URL}/rest/v1/rpc/is_site_admin`, {
        method: "POST",
        headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
        body: "{}"
    });
    return response.ok && await response.json() === true;
}

async function createToken(payload) {
    const response = await fetch(`${SUPABASE_URL}/rest/v1/rpc/create_gameweek_preview_token`, {
        method: "POST",
        headers: {
            apikey: SUPABASE_SERVICE_ROLE_KEY,
            Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
            "Content-Type": "application/json"
        },
        body: JSON.stringify({ p_payload: payload })
    });
    const data = await response.json().catch(() => null);
    if (!response.ok || typeof data !== "string") throw new Error("PREVIEW_TOKEN_SERVICE_UNAVAILABLE");
    return data;
}

module.exports = async function handler(req, res) {
    if (req.method !== "GET") { res.setHeader("Allow", "GET"); return send(res, 405, { error: "METHOD_NOT_ALLOWED" }); }
    if (!SUPABASE_URL || !SUPABASE_ANON_KEY || !SUPABASE_SERVICE_ROLE_KEY) {
        return send(res, 500, { error: "SERVER_CONFIGURATION_ERROR" });
    }
    const authorization = req.headers.authorization || "";
    const token = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
    if (!token) return send(res, 401, { error: "AUTHENTICATION_REQUIRED" });

    try {
        if (!await requireAdmin(token)) return send(res, 403, { error: "ACCESS_DENIED" });
        const byePlayerId = req.query && req.query.bye_player_id ? String(req.query.bye_player_id) : null;
        const { gameweek, built } = await loadGameweekApplyPreview({
            db, byePlayerId,
            getLive: gw => invokeLiveHandler(liveHandler, gw)
        });
        const previewToken = await createToken(built.payload);
        return send(res, 200, {
            success: true,
            preview: built.preview,
            preview_token: previewToken,
            confirmation_inputs: { gameweek_id: gameweek.id, bye_player_id: built.payload.bye_player_id },
            gameweek: { id: gameweek.id, gw_number: gameweek.gw_number }
        });
    } catch (error) {
        const message = String(error && error.message || "PREVIEW_FAILED");
        if (message === "FPL_DATA_UNAVAILABLE") return send(res, 503, { error: message, detail: error.detail });
        if (message.startsWith("UNRESOLVED_TIE:")) return send(res, 409, { error: "UNRESOLVED_TIE", detail: message });
        const known = [
            "PENDING_GAMEWEEK_NOT_FOUND", "GAMEWEEK_NOT_PENDING", "CHAPTER_RULESET_NOT_CONFIGURED",
            "FPL_GAMEWEEK_NOT_FINAL", "MATCH_ALREADY_COMPLETED", "FIXTURE_ROSTER_INVALID",
            "FIXTURE_COVERAGE_INCOMPLETE", "MULTIPLE_BYES_FOUND", "NO_MATCHES_FOUND",
            "FPL_PLAYER_POINTS_UNAVAILABLE", "PREVIEW_INPUT_INVALID", "PLAYER_STATUS_INVALID",
            "FPL_MAPPING_INPUT_INVALID", "FPL_PARTICIPANT_NOT_ACTIVE", "FPL_MAPPING_MISSING",
            "FPL_MAPPING_DUPLICATE", "FPL_PLAYER_DATA_MISSING", "FPL_ENTRY_ID_MISMATCH",
            "FPL_MAPPING_INVALID", "FPL_PLAYER_POINTS_INVALID", "FPL_PLAYER_UNKNOWN", "FPL_COVERAGE_INCOMPLETE",
            "NEXT_GAMEWEEK_INCONSISTENT", "BYE_PLAYER_SELECTION_REQUIRED", "BYE_PLAYER_NOT_ACTIVE",
            "BYE_NOT_REQUIRED", "FIXTURE_COVERAGE_INVALID", "FIXTURE_BYE_COUNT_INVALID",
            "FIXTURE_PARTICIPANT_INVALID", "REMATCH_NOT_ALLOWED", "NOT_ENOUGH_ACTIVE_PLAYERS",
            "ROSTER_TOO_LARGE", "REMATCH_FREE_SCHEDULE_IMPOSSIBLE", "GAMEWEEK_CHAPTER_REQUIRED"
        ];
        if (message.startsWith("EXISTING_FIXTURE_NOT_PENDING:")) {
            return send(res, 409, { error: "EXISTING_FIXTURE_NOT_PENDING", detail: message });
        }
        if (message.startsWith("TERMINAL_TOURNAMENT_REQUIRES_RULES:")) {
            return send(res, 409, { error: "TERMINAL_TOURNAMENT_REQUIRES_RULES", detail: message });
        }
        if (message.startsWith("CHAPTER_OPPONENT_HISTORY_FAILED:")) {
            return send(res, 409, { error: "CHAPTER_OPPONENT_HISTORY_FAILED", detail: message });
        }
        if (known.includes(message)) {
            return send(res, 409, { error: message, bye_candidates: error.bye_candidates });
        }
        console.error("Gameweek preview failed:", error);
        return send(res, 500, { error: message === "PREVIEW_TOKEN_SERVICE_UNAVAILABLE" ? message : "PREVIEW_FAILED" });
    }
};
