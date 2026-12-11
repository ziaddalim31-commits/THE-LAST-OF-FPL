"use strict";

const APP_ENV = require("../_lib/env").requireAppEnv();

const { timingSafeEqual } = require("crypto");
const liveHandler = require("../live");
const { invokeLiveHandler } = require("../_lib/invoke-live-handler");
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

function sameToken(a, b) {
    if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
    return timingSafeEqual(Buffer.from(a), Buffer.from(b));
}

async function applyRpc(payload) {
    return fetch(`${SUPABASE_URL}/rest/v1/rpc/apply_gameweek`, {
        method: "POST",
        headers: {
            apikey: SUPABASE_SERVICE_ROLE_KEY,
            Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
            "Content-Type": "application/json"
        },
        body: JSON.stringify(payload)
    });
}

module.exports = async function handler(req, res) {
    if (req.method !== "POST") { res.setHeader("Allow", "POST"); return send(res, 405, { error: "METHOD_NOT_ALLOWED" }); }
    if (!SUPABASE_URL || !SUPABASE_ANON_KEY || !SUPABASE_SERVICE_ROLE_KEY) {
        return send(res, 500, { error: "SERVER_CONFIGURATION_ERROR" });
    }
    const authorization = req.headers.authorization || "";
    const userToken = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
    if (!userToken) return send(res, 401, { error: "AUTHENTICATION_REQUIRED" });

    try {
        if (!await requireAdmin(userToken)) return send(res, 403, { error: "ACCESS_DENIED" });
        const body = req.body && typeof req.body === "object"
            ? req.body
            : (typeof req.body === "string" ? JSON.parse(req.body) : {});
        if (typeof body.preview_token !== "string" || !body.preview_token) {
            return send(res, 400, { error: "PREVIEW_TOKEN_REQUIRED" });
        }

        const requestedGameweekId = body.gameweek_id === null || body.gameweek_id === undefined
            ? null : String(body.gameweek_id);
        if (requestedGameweekId === null) return send(res, 400, { error: "GAMEWEEK_ID_REQUIRED" });
        if (!/^\d+$/.test(requestedGameweekId)) {
            return send(res, 400, { error: "GAMEWEEK_ID_INVALID" });
        }
        if (requestedGameweekId !== null) {
            const rows = await db(`gameweeks?select=id,gw_number,status&id=eq.${encodeURIComponent(requestedGameweekId)}`);
            const requestedGameweek = rows[0];
            if (requestedGameweek && String(requestedGameweek.status || "").trim().toUpperCase() === "COMPLETED") {
                const replayResponse = await applyRpc({
                    p_gameweek_id: requestedGameweek.id,
                    p_results: [], p_player_updates: [],
                    p_fpl_final: false, p_fpl_data_checked: false, p_fpl_stale: true,
                    p_preview_token: body.preview_token,
                    p_fpl_mapping: {}, p_snapshot_meta: {}, p_fixtures: null, p_bye_player_id: null
                });
                const replayData = await replayResponse.json().catch(() => null);
                if (replayData && replayData.decision === "REPLAY_TOKEN_MISMATCH") {
                    return send(res, 409, { error: "REPLAY_TOKEN_MISMATCH", detail: "This gameweek was completed using a different preview token." });
                }
                if (!replayResponse.ok || !replayData || replayData.decision !== "ALREADY_APPLIED") {
                    return send(res, 503, { error: "WORKFLOW_SCHEMA_NOT_INSTALLED" });
                }
                return send(res, 200, {
                    success: true, replayed: true,
                    confirmation: replayData,
                    gameweek: { id: requestedGameweek.id, gw_number: requestedGameweek.gw_number }
                });
            }
        }

        let loaded;
        try {
            loaded = await loadGameweekApplyPreview({
                db,
                gameweekId: requestedGameweekId,
                byePlayerId: body.bye_player_id === null || body.bye_player_id === undefined || body.bye_player_id === ""
                    ? null : String(body.bye_player_id),
                getLive: gw => invokeLiveHandler(liveHandler, gw)
            });
        } catch (error) {
            if (requestedGameweekId !== null && error.message === "PENDING_GAMEWEEK_NOT_FOUND") {
                const rows = await db(`gameweeks?select=id,gw_number,status&id=eq.${encodeURIComponent(requestedGameweekId)}`);
                const completed = rows[0] && String(rows[0].status || "").trim().toUpperCase() === "COMPLETED";
                if (completed) {
                    const replayResponse = await applyRpc({
                        p_gameweek_id: rows[0].id, p_results: [], p_player_updates: [],
                        p_fpl_final: false, p_fpl_data_checked: false, p_fpl_stale: true,
                        p_preview_token: body.preview_token, p_fpl_mapping: {},
                        p_snapshot_meta: {}, p_fixtures: null, p_bye_player_id: null
                    });
                    const replayData = await replayResponse.json().catch(() => null);
                    if (replayData && replayData.decision === "REPLAY_TOKEN_MISMATCH") {
                        return send(res, 409, { error: "REPLAY_TOKEN_MISMATCH", detail: "This gameweek was completed using a different preview token." });
                    }
                    if (replayResponse.ok && replayData && replayData.decision === "ALREADY_APPLIED") {
                        return send(res, 200, {
                            success: true, replayed: true, confirmation: replayData,
                            gameweek: { id: rows[0].id, gw_number: rows[0].gw_number }
                        });
                    }
                }
            }
            throw error;
        }
        const { gameweek, built } = loaded;
        const tokenResponse = await fetch(`${SUPABASE_URL}/rest/v1/rpc/create_gameweek_preview_token`, {
            method: "POST",
            headers: {
                apikey: SUPABASE_SERVICE_ROLE_KEY,
                Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
                "Content-Type": "application/json"
            },
            body: JSON.stringify({ p_payload: built.payload })
        });
        const currentToken = await tokenResponse.json().catch(() => null);
        if (!tokenResponse.ok || !sameToken(body.preview_token, currentToken)) {
            return send(res, 409, {
                error: "PREVIEW_EXPIRED",
                detail: "The FPL snapshot, mapping, fixtures, bye, or tournament state changed. Generate a fresh preview."
            });
        }

        const rpcResponse = await applyRpc({
                p_gameweek_id: built.payload.gameweek_id,
                p_results: built.payload.results,
                p_player_updates: built.payload.player_updates,
                p_fpl_final: built.payload.fpl_final,
                p_fpl_data_checked: built.payload.fpl_data_checked,
                p_fpl_stale: built.payload.fpl_stale,
                p_preview_token: body.preview_token,
                p_fpl_mapping: built.payload.fpl_mapping,
                p_snapshot_meta: built.payload.snapshot_meta,
                p_fixtures: built.payload.fixtures,
                p_bye_player_id: built.payload.bye_player_id
        });
        const rpcData = await rpcResponse.json().catch(() => null);
        if (!rpcResponse.ok) {
            const message = String(rpcData && (rpcData.message || rpcData.details) || "");
            if (message.includes("apply_gameweek") || message.includes("schema cache")) {
                return send(res, 503, { error: "WORKFLOW_SCHEMA_NOT_INSTALLED" });
            }
            if (/NOT_PENDING|CHANGED|RACE|COUNT_MISMATCH|COVERAGE|INVALID|DUPLICATE|REMATCH|FIXTURE|BYE|TERMINAL_TOURNAMENT/i.test(message)) {
                return send(res, 409, { error: "CONFIRMATION_REJECTED", detail: message });
            }
            console.error("Atomic gameweek application failed:", rpcData);
            return send(res, 500, { error: "CONFIRMATION_FAILED" });
        }

        const decision = rpcData && rpcData.decision;
        if (decision === "REPLAY_TOKEN_MISMATCH") {
            return send(res, 409, { error: "REPLAY_TOKEN_MISMATCH", detail: "The gameweek is complete, but this preview token was not the one applied." });
        }
        if (["HOLD_STARTED", "IN_HOLD", "NOT_FINAL", "DATA_NOT_READY", "PREVIEW_TOKEN_INVALID"].includes(decision)) {
            return send(res, 409, { error: decision, result: rpcData });
        }
        if (decision === "ALREADY_APPLIED") {
            return send(res, 200, {
                success: true, replayed: true, confirmation: rpcData,
                gameweek: { id: gameweek.id, gw_number: gameweek.gw_number }
            });
        }
        if (decision !== "APPLIED") return send(res, 500, { error: "UNEXPECTED_WORKFLOW_RESPONSE" });

        return send(res, 200, {
            success: true,
            confirmation: rpcData,
            gameweek: { id: gameweek.id, gw_number: gameweek.gw_number },
            fixtures: built.preview.next_gameweek_fixtures === null ? { status: "SKIPPED" } : {
                status: "SAVED",
                gameweek: { gw_number: Number(gameweek.gw_number) + 1 },
                matches_created: built.preview.next_gameweek_fixtures.length,
                bye_player_id: built.preview.next_gameweek_bye_player_id
            }
        });
    } catch (error) {
        const message = String(error && error.message || "CONFIRMATION_FAILED");
        if (message === "FPL_DATA_UNAVAILABLE") return send(res, 503, { error: message, detail: error.detail });
        if (message.startsWith("UNRESOLVED_TIE:")) return send(res, 409, { error: "UNRESOLVED_TIE", detail: message });
        if (["BYE_PLAYER_SELECTION_REQUIRED", "BYE_PLAYER_NOT_ACTIVE", "BYE_NOT_REQUIRED"].includes(message)) {
            return send(res, 409, { error: message, bye_candidates: error.bye_candidates });
        }
        const known = ["PENDING_GAMEWEEK_NOT_FOUND", "FPL_MAPPING_MISSING", "FPL_MAPPING_DUPLICATE",
            "FPL_MAPPING_INVALID", "FPL_PLAYER_DATA_MISSING", "FPL_ENTRY_ID_MISMATCH", "FPL_PLAYER_POINTS_INVALID",
            "FPL_PLAYER_UNKNOWN", "FPL_COVERAGE_INCOMPLETE", "FPL_GAMEWEEK_NOT_FINAL",
            "MATCH_ALREADY_COMPLETED", "FIXTURE_ROSTER_INVALID", "FIXTURE_COVERAGE_INCOMPLETE",
            "MULTIPLE_BYES_FOUND", "NO_MATCHES_FOUND", "FPL_PLAYER_POINTS_UNAVAILABLE",
            "PREVIEW_INPUT_INVALID", "PLAYER_STATUS_INVALID", "NEXT_GAMEWEEK_INCONSISTENT",
            "FIXTURE_COVERAGE_INVALID", "FIXTURE_BYE_COUNT_INVALID", "FIXTURE_PARTICIPANT_INVALID",
            "FIXTURE_GENERATOR_INPUT_INVALID", "NOT_ENOUGH_ACTIVE_PLAYERS", "ROSTER_TOO_LARGE",
            "REMATCH_FREE_SCHEDULE_IMPOSSIBLE", "GAMEWEEK_CHAPTER_REQUIRED", "REMATCH_NOT_ALLOWED",
            "CURRENT_FIXTURE_ROSTER_INVALID", "CURRENT_FIXTURE_DUPLICATE_PARTICIPATION"];
        if (message.startsWith("TERMINAL_TOURNAMENT_REQUIRES_RULES:")) {
            return send(res, 409, { error: "TERMINAL_TOURNAMENT_REQUIRES_RULES", detail: message });
        }
        if (message.startsWith("EXISTING_FIXTURE_NOT_PENDING:")) {
            return send(res, 409, { error: "EXISTING_FIXTURE_NOT_PENDING", detail: message });
        }
        if (message.startsWith("CHAPTER_OPPONENT_HISTORY_FAILED:")) {
            return send(res, 409, { error: "CHAPTER_OPPONENT_HISTORY_FAILED", detail: message });
        }
        if (known.includes(message)) return send(res, 409, { error: message });
        console.error("Gameweek confirmation failed:", error);
        return send(res, 500, { error: "CONFIRMATION_FAILED" });
    }
};
