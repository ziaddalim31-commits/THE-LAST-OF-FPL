"use strict";

const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");

const ROOT = path.resolve(__dirname, "..", "..");
const FIXED_MARKER = "TLF_TEST_2026_11_30_ZIAD_7F3A91";
const PSQL_FIXED = "C:\\Program Files\\PostgreSQL\\16\\bin\\psql.exe";
const results = [];
const notRun = [];

function record(name, ok, detail) {
    const passed = ok === true;
    results.push({ name, ok: passed, detail: detail || "" });
    const suffix = passed || !detail ? "" : ` :: ${detail}`;
    console.log(`${passed ? "PASS" : "FAIL"} ${name}${suffix}`);
}

function recordNotRun(name, detail) {
    notRun.push({ name, detail });
    console.log(`NOT RUN ${name} :: ${detail}`);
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

function jsonbLiteral(value) {
    return `${sqlQuote(JSON.stringify(value))}::jsonb`;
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
    runPsql([
        "-X", "-q", "-v", "ON_ERROR_STOP=1",
        "-d", env.TEST_SUPABASE_DB_URL,
        "-c", makeGuc(env),
        "-f", path.join(__dirname, file)
    ]);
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

function pairKey(a, b) {
    const left = String(a);
    const right = String(b);
    return left < right ? `${left}|${right}` : `${right}|${left}`;
}

function fixtureKeys(fixtures) {
    return (fixtures || []).map(fixture => pairKey(fixture.player_a_id, fixture.player_b_id)).sort();
}

function assertEqual(name, actual, expected) {
    const actualText = JSON.stringify(actual);
    const expectedText = JSON.stringify(expected);
    record(name, actualText === expectedText, actualText === expectedText ? "" : `expected=${expectedText} actual=${actualText}`);
}

function assertSnapshotEqual(name, actual, expected) {
    record(name, sameSnapshot(actual, expected));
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

function applyDb(env, payload, token) {
    const p = toRpcPayload(payload, token);
    const sql = `select public.apply_gameweek(
        ${p.p_gameweek_id},
        ${jsonbLiteral(p.p_results)},
        ${jsonbLiteral(p.p_player_updates)},
        ${p.p_fpl_final},
        ${p.p_fpl_data_checked},
        ${p.p_fpl_stale},
        ${p.p_preview_token === null ? "null" : sqlQuote(p.p_preview_token)},
        ${jsonbLiteral(p.p_fpl_mapping)},
        ${jsonbLiteral(p.p_snapshot_meta)},
        ${p.p_fixtures === null ? "null" : jsonbLiteral(p.p_fixtures)},
        ${p.p_bye_player_id === null ? "null" : p.p_bye_player_id}
    );`;
    return JSON.parse(psqlScalar(env, sql));
}

function tokenDb(env, payload) {
    return psqlScalar(env, `select public.create_gameweek_preview_token(${jsonbLiteral(payload)});`);
}

function validateEnv(env) {
    const required = [
        "TEST_SUPABASE_ENV", "TEST_SUPABASE_PROJECT_REF", "TEST_SUPABASE_DB_NAME",
        "TEST_HOSTED_MARKER", "TEST_SUPABASE_DB_URL", "TEST_SUPABASE_DB_PASSWORD"
    ];
    for (const key of required) {
        if (!env[key]) throw new Error(`ENV_REQUIRED:${key}`);
    }
    if (env.TEST_SUPABASE_ENV !== "test") throw new Error("TEST_ENV_REQUIRED");
    if (env.TEST_HOSTED_MARKER !== FIXED_MARKER) throw new Error("HOSTED_MARKER_MISMATCH");
    if (!/^[a-z0-9]{20}$/.test(env.TEST_SUPABASE_PROJECT_REF)) throw new Error("PROJECT_REF_INVALID");
    if (env.TEST_SUPABASE_DB_NAME !== "postgres") throw new Error("DB_NAME_INVALID");

    const dbUrl = new URL(env.TEST_SUPABASE_DB_URL);
    if (dbUrl.password) throw new Error("DB_URL_CONTAINS_PASSWORD");
    if (!dbUrl.username.includes(env.TEST_SUPABASE_PROJECT_REF)) throw new Error("DB_PROJECT_REF_MISMATCH");
    if (!/(^|\.)supabase\.co$/.test(dbUrl.hostname) && !/(^|\.)pooler\.supabase\.com$/.test(dbUrl.hostname)) {
        throw new Error("DB_HOST_UNSUPPORTED");
    }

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
    const { buildAtomicGameweekPreview } = require(path.join(ROOT, "api", "_lib", "atomic-gameweek-preview.js"));
    const FPL_LINKS = require(path.join(ROOT, "data", "fpl-links.json"));
    const stub = createLiveStub();

    async function buildFromSnapshot(gwNumber) {
        const snap = snapshot(env);
        const gameweek = gameweekMap(snap)[String(gwNumber)];
        if (!gameweek) throw new Error(`GAMEWEEK_${gwNumber}_MISSING`);
        const liveResult = await invokeLiveHandler(stub, gwNumber);
        return { snap, built: buildAtomicGameweekPreview({
            gameweek,
            players: snap.players,
            matches: snap.matches.filter(match => String(match.gameweek_id) === String(gameweek.id)),
            byes: snap.byes.filter(bye => String(bye.gameweek_id) === String(gameweek.id)),
            live: liveResult.payload,
            fplLinks: FPL_LINKS,
            gameweeks: snap.gameweeks,
            allMatches: snap.matches,
            allByes: snap.byes
        }) };
    }

    psqlFile(env, "09_reset_test_state.sql");
    psqlFile(env, "07_seed_test.sql");

    const initial = await snapshot(env);
    assertEqual("Seed player count", initial.players.length, 24);
    assertEqual("Seed active players", initial.players.filter(player => player.is_active === true).length, 4);
    assertEqual("Seed gameweek count", initial.gameweeks.length, 2);
    assertEqual("Seed match count", initial.matches.length, 2);

    const built12 = (await buildFromSnapshot(12)).built;
    const token12 = tokenDb(env, built12.payload);
    const applied12 = applyDb(env, built12.payload, token12);
    record("GW12 decision APPLIED", applied12.decision === "APPLIED");
    const s12 = await snapshot(env);
    const gws12 = gameweekMap(s12);
    record("GW12 completed", gws12["12"] && gws12["12"].status === "COMPLETED");
    record("GW13 still pending", gws12["13"] && gws12["13"].status === "PENDING");
    record("GW14 absent", !gws12["14"]);
    assertEqual("GW12 history rows", s12.history.length, 4);
    assertEqual("GW12 next fixtures", fixtureKeys(s12.matches.filter(match => String(match.gameweek_id) === String(gws12["13"].id))), fixtureKeys(built12.preview.next_gameweek_fixtures));
    assertEqual("GW12 player states", playerStates(s12), {
        "1": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "2": { status: "NORMAL", hearts: 3, is_infected: false, is_active: true },
        "3": { status: "NORMAL", hearts: 3, is_infected: false, is_active: true },
        "4": { status: "SAFE", hearts: 3, is_infected: false, is_active: true }
    });
    record("GW12 applied token stored", Boolean(gws12["12"].applied_preview_token));

    const replaySame = applyDb(env, built12.payload, token12);
    record("GW12 replay ALREADY_APPLIED", replaySame.decision === "ALREADY_APPLIED");
    const replayBad = applyDb(env, built12.payload, "0".repeat(String(token12).length));
    record("GW12 replay mismatch", replayBad.decision === "REPLAY_TOKEN_MISMATCH");
    assertSnapshotEqual("GW12 replay no mutation", await snapshot(env), s12);

    psqlScalar(env, `${makeGuc(env)} update public.gameweeks set finalized_at = now() where gw_number = 13 and status = 'PENDING';`);
    const beforeHold = await snapshot(env);
    const built13Hold = (await buildFromSnapshot(13)).built;
    const token13Hold = tokenDb(env, built13Hold.payload);
    const hold13 = applyDb(env, built13Hold.payload, token13Hold);
    record("GW13 IN_HOLD", hold13.decision === "IN_HOLD");
    assertSnapshotEqual("GW13 hold no mutation", await snapshot(env), beforeHold);

    psqlScalar(env, `${makeGuc(env)} update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 13 and status = 'PENDING';`);
    const built13 = (await buildFromSnapshot(13)).built;
    const token13 = tokenDb(env, built13.payload);
    const beforeInvalid13 = await snapshot(env);
    const invalid13 = applyDb(env, built13.payload, "f".repeat(64));
    record("GW13 PREVIEW_TOKEN_INVALID", invalid13.decision === "PREVIEW_TOKEN_INVALID");
    assertSnapshotEqual("GW13 invalid token no mutation", await snapshot(env), beforeInvalid13);

    const applied13 = applyDb(env, built13.payload, token13);
    record("GW13 decision APPLIED", applied13.decision === "APPLIED");
    const s13 = await snapshot(env);
    const gws13 = gameweekMap(s13);
    record("GW13 completed", gws13["13"] && gws13["13"].status === "COMPLETED");
    record("GW14 pending", gws13["14"] && gws13["14"].status === "PENDING");
    record("GW15 absent", !gws13["15"]);
    assertEqual("GW13 history rows", s13.history.length, 8);
    assertEqual("GW13 next fixtures", fixtureKeys(s13.matches.filter(match => String(match.gameweek_id) === String(gws13["14"].id))), fixtureKeys(built13.preview.next_gameweek_fixtures));
    assertEqual("GW13 player states", playerStates(s13), {
        "1": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "2": { status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        "3": { status: "DANGER", hearts: 3, is_infected: false, is_active: true },
        "4": { status: "NORMAL", hearts: 3, is_infected: false, is_active: true }
    });
    record("GW13 applied token stored", Boolean(gws13["13"].applied_preview_token));

    const gw14 = gws13["14"];
    psqlScalar(env, `${makeGuc(env)} update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 14 and status = 'PENDING';`);
    const built14 = (await buildFromSnapshot(14)).built;
    const token14 = tokenDb(env, built14.payload);
    const modified14 = JSON.parse(JSON.stringify(built14.payload));
    modified14.player_updates = modified14.player_updates.slice(0, -1);
    const tokenModified14 = tokenDb(env, modified14);
    const beforeProbe = await snapshot(env);
    let probeRejected = false;
    try {
        applyDb(env, modified14, tokenModified14);
    } catch (error) {
        probeRejected = true;
    }
    const afterProbe = await snapshot(env);
    record("GW14 rollback probe rejected", probeRejected);
    assertSnapshotEqual("GW14 rollback probe no mutation", afterProbe, beforeProbe);
    recordNotRun("Atomicity", "NOT PROVEN: full post-write rollback not exercised; probe covers pre-write rejection only");

    const applied14 = applyDb(env, built14.payload, token14);
    record("GW14 decision APPLIED", applied14.decision === "APPLIED");
    record("GW14 next_gameweek_created false", applied14.next_gameweek_created === false);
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

    recordNotRun("Preview API", "SKIPPED: DB-only mode; no service_role key used");
    recordNotRun("Confirm API", "SKIPPED: DB-only mode; no service_role key used");

    console.log("");
    console.log("DB HARNESS SUMMARY");
    for (const result of results) {
        console.log(`${result.ok ? "PASS" : "FAIL"} ${result.name}${result.ok || !result.detail ? "" : ` :: ${result.detail}`}`);
    }
    for (const item of notRun) console.log(`NOT RUN ${item.name} :: ${item.detail}`);
    const failed = results.filter(result => !result.ok);
    console.log(`RESULT: ${failed.length ? "FAIL" : "PASS"}`);
    if (failed.length) process.exitCode = 1;
}

main().catch(error => {
    console.error(`HARNESS_ERROR ${String(error && error.message || error)}`);
    process.exit(1);
});