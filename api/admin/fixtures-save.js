"use strict";

const APP_ENV = require("../_lib/env").requireAppEnv();

const SUPABASE_URL = APP_ENV.url;
const SUPABASE_ANON_KEY = APP_ENV.publishableKey;

function send(res, status, data) { return res.status(status).json(data); }

module.exports = async function handler(req, res) {
    if (req.method !== "POST") { res.setHeader("Allow", "POST"); return send(res, 405, { error: "METHOD_NOT_ALLOWED" }); }
    if (!SUPABASE_URL || !SUPABASE_ANON_KEY) return send(res, 500, { error: "SERVER_CONFIGURATION_ERROR" });
    const authorization = req.headers.authorization || "";
    const token = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
    if (!token) return send(res, 401, { error: "AUTHENTICATION_REQUIRED" });

    try {
        const auth = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
            headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${token}` }
        });
        if (!auth.ok) return send(res, 401, { error: "INVALID_SESSION" });
        const admin = await fetch(`${SUPABASE_URL}/rest/v1/rpc/is_site_admin`, {
            method: "POST",
            headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
            body: "{}"
        });
        if (!admin.ok || await admin.json() !== true) return send(res, 403, { error: "ACCESS_DENIED" });
        return send(res, 410, {
            error: "ATOMIC_WORKFLOW_REQUIRED",
            detail: "Fixtures are created only inside apply_gameweek with the results they follow."
        });
    } catch (error) {
        console.error("Standalone fixture save endpoint failed:", error);
        return send(res, 500, { error: "FIXTURE_SAVE_FAILED" });
    }
};
