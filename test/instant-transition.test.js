"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

// Static guard for the TEST-only instant-transition override applied to
// test/pg16/01_apply_v4_1_1.sql. It proves the 24h hold is gone from
// apply_gameweek while every finality/idempotency/GW15 gate is preserved.
// Runtime GW12->GW13 / GW13->GW14 behaviour is covered by the PostgreSQL
// suite (test/pg16) and must be run against fpl_test @ 127.0.0.1:5434.

const sqlPath = path.join(__dirname, "..", "test", "pg16", "01_apply_v4_1_1.sql");
const sql = fs.readFileSync(sqlPath, "utf8");

function extractFunction(source, name) {
    const start = source.indexOf(`function public.${name}(`);
    assert.notEqual(start, -1, `function ${name} must exist`);
    const bodyStart = source.indexOf("as $$", start);
    assert.notEqual(bodyStart, -1, `body of ${name} must exist`);
    const bodyEnd = source.indexOf("$$;", bodyStart);
    assert.notEqual(bodyEnd, -1, `body of ${name} must terminate`);
    return source.slice(bodyStart, bodyEnd);
}

const applyBody = extractFunction(sql, "apply_gameweek");

test("apply_gameweek no longer enforces the 24h hold", () => {
    assert.ok(!/interval\s+'24\s*hours'/i.test(applyBody),
        "apply_gameweek must not contain a 24h hold interval");
    assert.ok(!/'HOLD_STARTED'/i.test(applyBody),
        "apply_gameweek must not return HOLD_STARTED");
    assert.ok(!/'IN_HOLD'/i.test(applyBody),
        "apply_gameweek must not return IN_HOLD");
});

test("first final-data confirmation stamps finalized_at and continues", () => {
    assert.match(applyBody, /update\s+public\.gameweeks\s+set\s+finalized_at\s*=\s*now\(\)/i,
        "finalized_at must still be stamped on first final data");
    // The stamp must not be followed by an early HOLD_STARTED return.
    assert.ok(!/finalized_at[\s\S]{0,400}HOLD_STARTED/i.test(applyBody),
        "stamping finalized_at must not return HOLD_STARTED");
});

test("FPL finality gates and token binding are preserved", () => {
    assert.match(applyBody, /p_fpl_final\s+is\s+not\s+true/i,
        "p_fpl_final gate must remain");
    assert.match(applyBody, /p_fpl_data_checked\s+is\s+not\s+true/i,
        "p_fpl_data_checked gate must remain");
    assert.match(applyBody, /p_fpl_stale\s+is\s+not\s+false/i,
        "p_fpl_stale gate must remain");
    assert.match(applyBody, /'DATA_NOT_READY'/i,
        "non-final data must yield DATA_NOT_READY");
    assert.match(applyBody, /'NOT_FINAL'/i,
        "missing final data must yield NOT_FINAL");
    assert.match(applyBody, /p_preview_token/i,
        "preview token binding must remain");
    assert.match(applyBody, /'PREVIEW_TOKEN_INVALID'/i,
        "token mismatch must yield PREVIEW_TOKEN_INVALID");
});

test("idempotency and GW15 guard are preserved", () => {
    assert.match(applyBody, /'ALREADY_APPLIED'/i,
        "re-confirmation must yield ALREADY_APPLIED");
    assert.match(applyBody, /if\s+v_gw_number\s*<\s*14\s+then/i,
        "GW15 creation must stay guarded by v_gw_number < 14");
});