"use strict";

const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const { execFileSync } = require("child_process");

const ROOT = path.resolve(__dirname, "..", "..");
const FIXED_MARKER = "TLF_TEST_2026_11_30_ZIAD_7F3A91";
const PSQL_FIXED = "C:\\Program Files\\PostgreSQL\\16\\bin\\psql.exe";
const results = [];

function record(name, ok, detail) {
    const passed = ok === true;
    results.push({ name, ok: passed, detail: detail || "" });
    const suffix = passed || !detail ? "" : ` :: ${detail}`;
    console.log(`${passed ? "PASS" : "FAIL"} ${name}${suffix}`);
}

function loadEnv(file) {
    const map = {};
    if (!fs.existsSync(file)) return map;
    for (const line of fs.readFileSync(file, "utf8").split(/\r?\n/)) {
        if (!line || line.trimStart().startsWith("#")) continue;
        const index = line.indexOf("=");
        if (index <= 0) continue;
        const key = line.slice(0, index).trim();
        let value = line.slice(index + 1).trim();
        if (value.startsWith("'") && value.endsWith("'") && value.length >= 2) value = value.slice(1, -1);
        else if (value.startsWith('"') && value.endsWith('"') && value.length >= 2) value = value.slice(1, -1);
        map[key] = value;
    }
    for (const [key, value] of Object.entries(map)) {
        if (process.env[key] === undefined) process.env[key] = value;
    }
    return map;
}

function sqlQuote(value) {
    return `'${String(value).replace(/'/g, "''")}'`;
}

function psqlExecutable() {
    if (fs.existsSync(PSQL_FIXED)) return PSQL_FIXED;
    if (process.env.PSQL_EXE) return process.env.PSQL_EXE;
    return "psql";
}

function runPsql(args) {
    try {
        return execFileSync(psqlExecutable(), args, {
            encoding: "utf8",
            stdio: ["ignore", "pipe", "pipe"],
            env: { ...process.env, PGPASSWORD: process.env.TEST_SUPABASE_DB_PASSWORD }
        });
    } catch (error) {
        const stderr = String(error.stderr || "").trim();
        const stdout = String(error.stdout || "").trim();
        throw new Error(`PSQL_FAILED:${error.status || "unknown"}:${stderr || stdout}`);
    }
}

function makeGuc(env) {
    return [
        "select set_config('app.hosted_env','supabase_test',false),",
        `set_config('app.hosted_expected_db',${sqlQuote(env.TEST_SUPABASE_DB_NAME)},false),`,
        `set_config('app.hosted_expected_project_ref',${sqlQuote(env.TEST_SUPABASE_PROJECT_REF)},false),`,
        `set_config('app.hosted_expected_marker',${sqlQuote(FIXED_MARKER)},false);`
    ].join(" ");
}

function psqlScalar(env, sql) {
    const raw = runPsql([
        "-X", "-q", "-v", "ON_ERROR_STOP=1", "-t", "-A",
        "-d", env.TEST_SUPABASE_DB_URL, "-c", sql
    ]);
    const lines = raw.split(/\r?\n/).filter(line => line.trim() !== "");
    return lines.length ? lines[lines.length - 1].trim() : "";
}

function psqlFile(env, file) {
    const full = path.join(__dirname, file);
    runPsql([
        "-X", "-q", "-v", "ON_ERROR_STOP=1",
        "-d", env.TEST_SUPABASE_DB_URL,
        "-c", makeGuc(env),
        "-f", full
    ]);
}

function psqlRows(env, sql) {
    const raw = psqlScalar(env, sql);
    return raw ? JSON.parse(raw) : [];
}

function snapshot(env) {
    const sql = `select jsonb_build_object(
        'players', coalesce((select jsonb_agg(to_jsonb(p) order by p.id) from public.players p), '[]'::jsonb),
        'gameweeks', coalesce((select jsonb_agg(to_jsonb(g) order by g.gw_number) from public.gameweeks g), '[]'::jsonb),
        'matches', coalesce((select jsonb_agg(to_jsonb(m) order by m.id) from public.matches m), '[]'::jsonb),
        'byes', coalesce((select jsonb_agg(to_jsonb(b) order by b.id) from public.gameweek_byes b), '[]'::jsonb),
        'history', coalesce((select jsonb_agg(to_jsonb(h) order by h.gameweek_id, h.player_id) from public.player_gameweek_history h), '[]'::jsonb)
    );`;
    return JSON.parse(psqlScalar(env, sql));
}

function sameSnapshot(a, b) {
    return JSON.stringify(a) === JSON.stringify(b);
}

function mockRes() {
    return {
        statusCode: 200,
        headers: {},
        body: null,
        setHeader(name, value) { this.headers[String(name).toLowerCase()] = value; },
        status(code) { this.statusCode = code; return this; },
        json(data) { this.body = data; return this; },
        end(body) { this.body = body; }
    };
}

function queryObject(value) {
    const query = {};
    if (!value) return query;
    for (const [key, item] of new URLSearchParams(value)) query[key] = item;
    return query;
}

async function callPreview(handler, token, query) {
    const req = {
        method: "GET",
        url: `/api/admin/preview${query || ""}`,
        headers: { authorization: `Bearer ${token}` },
        query: queryObject(query)
    };
    const res = mockRes();
    await handler(req, res);
    return { status: res.statusCode, body: res.body };
}

async function callConfirm(handler, token, body) {
    const req = {
        method: "POST",
        url: "/api/admin/confirm-results",
        headers: { authorization: `Bearer ${token}` },
        body
    };
    const res = mockRes();
    await handler(req, res);
    return { status: res.statusCode, body: res.body };
}

async function rpcRaw(env, name, payload) {
    const response = await fetch(`${env.TEST_SUPABASE_URL}/rest/v1/rpc/${name}`, {
        method: "POST",
        headers: {
            apikey: env.TEST_SUPABASE_SERVICE_ROLE_KEY,
            Authorization: `Bearer ${env.TEST_SUPABASE_SERVICE_ROLE_KEY}`,
            "Content-Type": "application/json"
        },
        body: JSON.stringify(payload)
    });
    const data = await response.json().catch(() => null);
    return { ok: response.ok, status: response.status, data };
}

function toRpcPayload(payload, token) {
    return {
        p_gameweek_id: payload.gameweek_id,
        p_results: payload.results,
        p_player_updates: payload.player_updates,
        p_fpl_final: payload.fpl_final,
        p_fpl_data_checked: payload.fpl_data_checked,
        p_fpl_stale: payload.fpl_stale,
        p_preview_token: token,
        p_fpl_mapping: payload.fpl_mapping,
        p_snapshot_meta: payload.snapshot_meta,
        p_fixtures: payload.fixtures,
        p_bye_player_id: payload.bye_player_id
    };
}

function pairKey(a, b) {
    const left = String(a);
    const right = String(b);
    return left < right ? `${left}|${right}` : `${right}|${left}`;
}

function fixtureKeys(fixtures) {
    return (fixtures || []).map(fixture => pairKey(fixture.player_a_id, fixture.player_b_id)).sort();
}

function gameweekMap(snap) {
    const map = {};
    for (const gameweek of snap.gameweeks) map[String(gameweek.gw_number)] = gameweek;
    return map;
}

function playerStates(snap) {
    const states = {};
    for (const player of snap.players) {
        if (Number(player.id) > 4) continue;
        states[String(player.id)] = {
            status: player.status,
            hearts: player.hearts,
            is_infected: player.is_infected,
            is_active: player.is_active
        };
    }
    return states;
}

function assertEqual(name, actual, expected) {
    const actualText = JSON.stringify(actual);
    const expectedText = JSON.stringify(expected);
    record(name, actualText === expectedText, actualText === expectedText ? "" : `expected=${expectedText} actual=${actualText}`);
}

function assertSnapshotEqual(name, actual, expected) {
    record(name, sameSnapshot(actual, expected));
}

async function createAdmin(env) {
    const email = `hosted-harness-${Date.now()}@example.com`;
    const password = crypto.randomBytes(24).toString("hex");
    const created = await fetch(`${env.TEST_SUPABASE_URL}/auth/v1/admin/users`, {
        method: "POST",
        headers: {
            apikey: env.TEST_SUPABASE_SERVICE_ROLE_KEY,
            Authorization: `Bearer ${env.TEST_SUPABASE_SERVICE_ROLE_KEY}`,
            "Content-Type": "application/json"
        },
        body: JSON.stringify({ email, password, email_confirm: true })
    });
    const createdData = await created.json().catch(() => null);
    if (!created.ok && created.status !== 409) {
        throw new Error(`ADMIN_CREATE_FAILED:${created.status}`);
    }

    const signedIn = await fetch(`${env.TEST_SUPABASE_URL}/auth/v1/token?grant_type=password`, {
        method: "POST",
        headers: {
            apikey: env.TEST_SUPABASE_PUBLISHABLE_KEY,
            "Content-Type": "application/json"
        },
        body: JSON.stringify({ email, password })
    });
    const signInData = await signedIn.json().catch(() => null);
    if (!signedIn.ok || !signInData || !signInData.access_token) {
        throw new Error(`ADMIN_SIGNIN_FAILED:${signedIn.status}`);
    }

    let userId = createdData && (createdData.id || (createdData.user && createdData.user.id));
    if (!userId && signInData.user) userId = signInData.user.id;
    if (!userId || !/^[0-9a-f-]{36}$/i.test(String(userId))) throw new Error("ADMIN_ID_MISSING");

    psqlScalar(env, `insert into public.test_site_admins(user_id) values (${sqlQuote(userId)}) on conflict (user_id) do nothing;`);
    return { token: signInData.access_token, id: userId };
}

async function buildPayload(env, gameweekId, stub, loadGameweekApplyPreview, invokeLiveHandler) {
    const db = async pathPart => {
        const response = await fetch(`${env.TEST_SUPABASE_URL}/rest/v1/${pathPart}`, {
            headers: {
                apikey: env.TEST_SUPABASE_SERVICE_ROLE_KEY,
                Authorization: `Bearer ${env.TEST_SUPABASE_SERVICE_ROLE_KEY}`
            }
        });
        if (!response.ok) throw new Error(`DATABASE_READ_FAILED:${response.status}`);
        return response.json();
    };
    const loaded = await loadGameweekApplyPreview({
        db,
        gameweekId: String(gameweekId),
        getLive: gw => invokeLiveHandler(stub, gw)
    });
    return loaded.built.payload;
}

function validateEnv(env) {
    const required = [
        "TEST_SUPABASE_ENV", "TEST_SUPABASE_URL", "TEST_SUPABASE_PUBLISHABLE_KEY",
        "TEST_SUPABASE_SERVICE_ROLE_KEY", "TEST_SUPABASE_PROJECT_REF", "TEST_SUPABASE_DB_NAME",
        "TEST_HOSTED_MARKER", "TEST_SUPABASE_DB_URL", "TEST_SUPABASE_DB_PASSWORD"
    ];
    for (const key of required) {
        if (!env[key]) throw new Error(`ENV_REQUIRED:${key}`);
    }
    if (env.TEST_SUPABASE_ENV !== "test") throw new Error("TEST_ENV_REQUIRED");
    if (env.TEST_HOSTED_MARKER !== FIXED_MARKER) throw new Error("HOSTED_MARKER_MISMATCH");
    if (!/^[a-z0-9]{20}$/.test(env.TEST_SUPABASE_PROJECT_REF)) throw new Error("PROJECT_REF_INVALID");
    if (env.TEST_SUPABASE_DB_NAME !== "postgres") throw new Error("DB_NAME_INVALID");
    if (env.TEST_SUPABASE_SERVICE_ROLE_KEY === env.TEST_SUPABASE_PUBLISHABLE_KEY) throw new Error("SERVICE_KEY_INVALID");

    const dbUrl = new URL(env.TEST_SUPABASE_DB_URL);
    if (dbUrl.password) throw new Error("DB_URL_CONTAINS_PASSWORD");
    if (!dbUrl.username.includes(env.TEST_SUPABASE_PROJECT_REF)) throw new Error("DB_PROJECT_REF_MISMATCH");
    if (!/(^|\.)supabase\.co$/.test(dbUrl.hostname) && !/(^|\.)pooler\.supabase\.com$/.test(dbUrl.hostname)) {
        throw new Error("DB_HOST_UNSUPPORTED");
    }

    const apiUrl = new URL(env.TEST_SUPABASE_URL);
    if (!/(^|\.)supabase\.co$/.test(apiUrl.hostname)) throw new Error("API_HOST_UNSUPPORTED");
    const prodUrl = process.env.PROD_SUPABASE_URL;
    if (prodUrl && new URL(prodUrl).hostname === apiUrl.hostname) throw new Error("API_URL_IS_PRODUCTION");

    const prodRef = process.env.PROD_SUPABASE_PROJECT_REF;
    if (prodRef && prodRef === env.TEST_SUPABASE_PROJECT_REF) throw new Error("PROJECT_REF_IS_PRODUCTION");
}

async function main() {
    const env = loadEnv(path.join(ROOT, ".env.local"));
    validateEnv(env);

    const identity = psqlScalar(env, `${makeGuc(env)} select current_database() || '|' || coalesce(current_setting('app.hosted_env', true), '') || '|' || coalesce(current_setting('app.hosted_expected_project_ref', true), '');`);
    const identityParts = identity.split("|");
    record("TEST identity", identityParts[0] === env.TEST_SUPABASE_DB_NAME && identityParts[1] === "supabase_test" && identityParts[2] === env.TEST_SUPABASE_PROJECT_REF, identity);
    psqlScalar(env, `${makeGuc(env)} select public.hosted_test_assert();`);
    const marker = psqlScalar(env, `${makeGuc(env)} select marker from public._hosted_test_marker where project_ref = ${sqlQuote(env.TEST_SUPABASE_PROJECT_REF)};`);
    record("Hosted marker", marker === FIXED_MARKER);

    const { createLiveStub } = require("./live-stub");
    const { invokeLiveHandler } = require(path.join(ROOT, "api", "_lib", "invoke-live-handler.js"));
    const { loadGameweekApplyPreview } = require(path.join(ROOT, "api", "_lib", "gameweek-apply-preview.js"));
    const stub = createLiveStub();
    const livePath = require.resolve(path.join(ROOT, "api", "live.js"));
    require.cache[livePath] = { id: livePath, filename: livePath, loaded: true, exports: stub };
    const previewHandler = require(path.join(ROOT, "api", "admin", "preview.js"));
    const confirmHandler = require(path.join(ROOT, "api", "admin", "confirm-results.js"));

    const admin = await createAdmin(env);
    record("Admin authentication", Boolean(admin.token));

    psqlFile(env, "09_reset_test_state.sql");
    psqlFile(env, "07_seed_test.sql");

    const initial = await snapshot(env);
    assertEqual("Seed player count", initial.players.length, 24);
    assertEqual("Seed active players", initial.players.filter(player => player.is_active === true).length, 4);
    assertEqual("Seed gameweek count", initial.gameweeks.length, 2);
    assertEqual("Seed match count", initial.matches.length, 2);

    const gw12 = gameweekMap(initial)["12"];
    const gw13 = gameweekMap(initial)["13"];
    const p12 = await callPreview(previewHandler, admin.token);
    record("GW12 preview HTTP 200", p12.status === 200, `status=${p12.status}`);
    const token12 = p12.body && p12.body.preview_token;
    const expectedFixtures12 = fixtureKeys(p12.body && p12.body.preview && p12.body.preview.next_gameweek_fixtures);
    const c12 = await callConfirm(confirmHandler, admin.token, {
        gameweek_id: String(p12.body.gameweek.id),
        bye_player_id: p12.body.confirmation_inputs.bye_player_id,
        preview_token: token12
    });
    record("GW12 apply HTTP 200", c12.status === 200, `status=${c12.status}`);
    record("GW12 decision APPLIED", c12.body && c12.body.confirmation && c12.body.confirmation.decision === "APPLIED");
    const s12 = await snapshot(env);
    const gws12 = gameweekMap(s12);
    record("GW12 completed", gws12["12"] && gws12["12"].status === "COMPLETED");
    record("GW13 still pending", gws12["13"] && gws12["13"].status === "PENDING");
    record("GW14 absent", !gws12["14"]);
    assertEqual("GW12 history rows", s12.history.length, 4);
    assertEqual("GW12 next fixtures", fixtureKeys(s12.matches.filter(match => String(match.gameweek_id) === String(gws12["13"].id))), expectedFixtures12);
    assertEqual("GW12 player states", playerStates(s12), {
        "1": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "2": { status: "NORMAL", hearts: 3, is_infected: false, is_active: true },
        "3": { status: "NORMAL", hearts: 3, is_infected: false, is_active: true },
        "4": { status: "SAFE", hearts: 3, is_infected: false, is_active: true }
    });
    record("GW12 applied token stored", Boolean(gws12["12"].applied_preview_token));

    const replaySame = await callConfirm(confirmHandler, admin.token, {
        gameweek_id: String(gw12.id),
        bye_player_id: null,
        preview_token: token12
    });
    record("GW12 replay ALREADY_APPLIED", replaySame.status === 200 && replaySame.body && replaySame.body.confirmation && replaySame.body.confirmation.decision === "ALREADY_APPLIED", `status=${replaySame.status}`);
    const replayBad = await callConfirm(confirmHandler, admin.token, {
        gameweek_id: String(gw12.id),
        bye_player_id: null,
        preview_token: "0".repeat(String(token12).length)
    });
    record("GW12 replay mismatch", replayBad.status === 409 && replayBad.body && replayBad.body.error === "REPLAY_TOKEN_MISMATCH", `status=${replayBad.status}`);
    assertSnapshotEqual("GW12 replay no mutation", await snapshot(env), s12);

    psqlScalar(env, `${makeGuc(env)} update public.gameweeks set finalized_at = now() where gw_number = 13 and status = 'PENDING';`);
    const beforeHold = await snapshot(env);
    const p13Hold = await callPreview(previewHandler, admin.token);
    const c13Hold = await callConfirm(confirmHandler, admin.token, {
        gameweek_id: String(p13Hold.body.gameweek.id),
        bye_player_id: p13Hold.body.confirmation_inputs.bye_player_id,
        preview_token: p13Hold.body.preview_token
    });
    record("GW13 IN_HOLD", c13Hold.status === 409 && c13Hold.body && c13Hold.body.error === "IN_HOLD", `status=${c13Hold.status}`);
    assertSnapshotEqual("GW13 hold no mutation", await snapshot(env), beforeHold);

    psqlScalar(env, `${makeGuc(env)} update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 13 and status = 'PENDING';`);
    const payload13 = await buildPayload(env, gw13.id, stub, loadGameweekApplyPreview, invokeLiveHandler);
    const beforeInvalid13 = await snapshot(env);
    const invalidToken = "f".repeat(64);
    const invalid13 = await rpcRaw(env, "apply_gameweek", toRpcPayload(payload13, invalidToken));
    record("GW13 PREVIEW_TOKEN_INVALID", invalid13.data && invalid13.data.decision === "PREVIEW_TOKEN_INVALID");
    assertSnapshotEqual("GW13 invalid token no mutation", await snapshot(env), beforeInvalid13);

    const p13 = await callPreview(previewHandler, admin.token);
    const token13 = p13.body.preview_token;
    const expectedFixtures13 = fixtureKeys(p13.body.preview.next_gameweek_fixtures);
    const c13 = await callConfirm(confirmHandler, admin.token, {
        gameweek_id: String(p13.body.gameweek.id),
        bye_player_id: p13.body.confirmation_inputs.bye_player_id,
        preview_token: token13
    });
    record("GW13 apply HTTP 200", c13.status === 200, `status=${c13.status}`);
    record("GW13 decision APPLIED", c13.body && c13.body.confirmation && c13.body.confirmation.decision === "APPLIED");
    const s13 = await snapshot(env);
    const gws13 = gameweekMap(s13);
    record("GW13 completed", gws13["13"] && gws13["13"].status === "COMPLETED");
    record("GW14 pending", gws13["14"] && gws13["14"].status === "PENDING");
    record("GW15 absent", !gws13["15"]);
    assertEqual("GW13 history rows", s13.history.length, 8);
    assertEqual("GW13 next fixtures", fixtureKeys(s13.matches.filter(match => String(match.gameweek_id) === String(gws13["14"].id))), expectedFixtures13);
    assertEqual("GW13 player states", playerStates(s13), {
        "1": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "2": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "3": { status: "DANGER", hearts: 3, is_infected: false, is_active: true },
        "4": { status: "NORMAL", hearts: 3, is_infected: false, is_active: true }
    });
    record("GW13 applied token stored", Boolean(gws13["13"].applied_preview_token));

    const gw14 = gws13["14"];
    psqlScalar(env, `${makeGuc(env)} update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 14 and status = 'PENDING';`);
    const p14 = await callPreview(previewHandler, admin.token);
    const token14 = p14.body.preview_token;
    const payload14 = await buildPayload(env, gw14.id, stub, loadGameweekApplyPreview, invokeLiveHandler);
    const modified14 = JSON.parse(JSON.stringify(payload14));
    modified14.player_updates = modified14.player_updates.slice(0, -1);
    const tokenModified14 = (await rpcRaw(env, "create_gameweek_preview_token", { p_payload: modified14 })).data;
    const beforeProbe = await snapshot(env);
    const probe14 = await rpcRaw(env, "apply_gameweek", toRpcPayload(modified14, tokenModified14));
    const afterProbe = await snapshot(env);
    record("GW14 rollback probe rejected", probe14.ok === false, `status=${probe14.status}`);
    assertSnapshotEqual("GW14 rollback probe no mutation", afterProbe, beforeProbe);
    record("Atomicity", false, "full post-write rollback not proven; probe covers pre-write rejection only");

    const c14 = await callConfirm(confirmHandler, admin.token, {
        gameweek_id: String(p14.body.gameweek.id),
        bye_player_id: p14.body.confirmation_inputs.bye_player_id,
        preview_token: token14
    });
    record("GW14 apply HTTP 200", c14.status === 200, `status=${c14.status}`);
    record("GW14 decision APPLIED", c14.body && c14.body.confirmation && c14.body.confirmation.decision === "APPLIED");
    record("GW14 next_gameweek_created false", c14.body && c14.body.confirmation && c14.body.confirmation.next_gameweek_created === false);
    const s14 = await snapshot(env);
    const gws14 = gameweekMap(s14);
    record("GW14 completed", gws14["14"] && gws14["14"].status === "COMPLETED");
    record("GW15 absent after GW14", !gws14["15"]);
    assertEqual("GW14 history rows", s14.history.length, 12);
    assertEqual("GW14 player states", playerStates(s14), {
        "1": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "2": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "3": { status: "DANGER", hearts: 2, is_infected: false, is_active: true },
        "4": { status: "DANGER", hearts: 3, is_infected: false, is_active: true }
    });
    record("GW14 applied token stored", Boolean(gws14["14"].applied_preview_token));

    console.log("");
    console.log("HARNESS SUMMARY");
    for (const result of results) {
        console.log(`${result.ok ? "PASS" : "FAIL"} ${result.name}${result.ok || !result.detail ? "" : ` :: ${result.detail}`}`);
    }
    const failed = results.filter(result => !result.ok);
    console.log(`RESULT: ${failed.length ? "FAIL" : "PASS"}`);
    if (failed.length) process.exitCode = 1;
}

main().catch(error => {
    console.error(`HARNESS_ERROR ${String(error && error.message || error)}`);
    process.exit(1);
});