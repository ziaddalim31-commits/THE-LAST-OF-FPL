"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { buildAtomicGameweekPreview } = require("../../api/_lib/atomic-gameweek-preview");

function apiPayload() {
    const players = [1, 2, 3, 4].map(id => ({
        id, name: `P${id}`, status: "SAFE", hearts: 3, is_infected: false, is_active: true
    }));
    const matches = [
        { id: 101, gameweek_id: 11, player_a_id: 1, player_b_id: 2, status: "PENDING" },
        { id: 102, gameweek_id: 11, player_a_id: 3, player_b_id: 4, status: "PENDING" }
    ];
    const fplLinks = { "1": 901, "2": 902, "3": 903, "4": 904 };
    const points = { "1": 50, "2": 40, "3": 30, "4": 35 };
    const livePlayers = Object.fromEntries(Object.entries(fplLinks).map(([id, entry]) => [id, {
        fpl_entry_id: entry,
        points: points[id],
        vice_captain_points: 0,
        bench_points: [0, 0, 0, 0],
        error: null
    }]));
    return buildAtomicGameweekPreview({
        gameweek: { id: 11, gw_number: 11, chapter: "CHAPTER II — THE INFECTION", status: "PENDING" },
        players, matches, byes: [],
        live: {
            ok: true, final: true, data_checked: true, stale: false,
            updated_at: "2026-11-28T12:00:00.000Z", players: livePlayers
        },
        fplLinks,
        gameweeks: [{ id: 11, gw_number: 11, chapter: "CHAPTER II — THE INFECTION", status: "PENDING" }],
        allMatches: matches,
        allByes: []
    }).payload;
}

test("API preview payload receives an SQL token and is accepted by apply_gameweek", {
    skip: process.env.RUN_LOCAL_PG_INTEGRATION !== "1"
}, () => {
    const payload = JSON.stringify(apiPayload());
    const sqlLiteral = `'${payload.replaceAll("'", "''")}'::jsonb`;
    const statement = `select public.test_apply_api_payload(${sqlLiteral});`;
    const suppliedPassFile = process.env.FPL_TEST_PGPASSFILE;
    assert.ok(suppliedPassFile, "run this integration test through test/pg/run-t14.ps1");
    const passFile = fs.realpathSync(suppliedPassFile);
    const workspaceRoot = fs.realpathSync(path.resolve(__dirname, "..", "..", ".."));
    const tempRoot = fs.realpathSync(os.tmpdir());
    const relativeToWorkspace = path.relative(workspaceRoot, passFile);
    const relativeToTemp = path.relative(tempRoot, passFile);
    assert.ok(path.isAbsolute(relativeToWorkspace) || relativeToWorkspace === ".." ||
        relativeToWorkspace.startsWith(`..${path.sep}`),
    "pgpass file must be outside the project workspace");
    assert.ok(!path.isAbsolute(relativeToTemp) && relativeToTemp !== "" &&
        relativeToTemp !== ".." && !relativeToTemp.startsWith(`..${path.sep}`),
    "pgpass file must be inside the operating system temp directory");
    assert.match(path.basename(path.dirname(passFile)), /^fpl-v4-1-1-pgpass-[0-9a-f]{32}$/i,
        "pgpass file must come from the private T14 runner directory");
    assert.equal(path.basename(passFile), "pgpass.conf");
    assert.ok(fs.statSync(passFile).isFile(), "pgpass path must be a regular file");
    // Do not pass .env, Supabase, libpq service, or password variables to psql.
    // The only connection target is also fixed explicitly in the argument list.
    const psqlEnv = {};
    for (const key of ["PATH", "SystemRoot", "WINDIR", "PATHEXT", "TEMP", "TMP"]) {
        if (process.env[key]) psqlEnv[key] = process.env[key];
    }
    psqlEnv.PGPASSFILE = passFile;
    const result = spawnSync("psql", [
        "-h", "127.0.0.1", "-p", "5434", "-U", "postgres", "-d", "fpl_test", "-w", "-X", "-qAt", "-c", statement
    ], { encoding: "utf8", timeout: 30000, windowsHide: true, env: psqlEnv });

    assert.equal(result.error, undefined, result.error && result.error.message);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /"decision": "APPLIED"|"decision":"APPLIED"/);
});
