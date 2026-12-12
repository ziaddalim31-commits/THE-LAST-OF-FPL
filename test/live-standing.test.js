"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { buildRows } = require("../live-standing");

test("LIVE STANDING assigns shared ranks to equal gameweek points", () => {
    const result = buildRows(
        [{ id: "1", name: "Saad" }, { id: "2", name: "Islam" }, { id: "3", name: "Ayoub" }, { id: "4", name: "Ahmed" }],
        { "1": { points: 78 }, "2": { points: 72 }, "3": { points: 72 }, "4": { points: 60 } },
        new Map(),
        false
    );
    assert.deepEqual(result.rows.map(row => [row.id, row.rank]), [["1", 1], ["2", 2], ["3", 2], ["4", 4]]);
    assert.ok(result.rows.every(row => row.movement === null));
});

test("LIVE STANDING calculates movement against the previous live ranking", () => {
    const result = buildRows(
        [{ id: "1", name: "Saad" }, { id: "2", name: "Islam" }, { id: "3", name: "Ayoub" }],
        { "1": { points: 90 }, "2": { points: 60 }, "3": { points: 75 } },
        new Map([["1", 3], ["2", 1], ["3", 2]]),
        true
    );
    assert.deepEqual(result.rows.map(row => [row.id, row.rank, row.movement]), [["1", 1, 2], ["3", 2, 0], ["2", 3, -2]]);
});

test("LIVE STANDING leaves missing scores unranked and preserves their last known rank", () => {
    const result = buildRows(
        [{ id: "1", name: "Saad" }, { id: "2", name: "Islam" }],
        { "1": { points: 40 }, "2": { points: null, error: "picks_unavailable" } },
        new Map([["1", 1], ["2", 2]]),
        true
    );
    assert.equal(result.rows[0].rank, 1);
    assert.equal(result.rows[1].rank, null);
    assert.equal(result.rows[1].movement, null);
    assert.equal(result.nextRanks.get("2"), 2);
});

test("LIVE STANDING rejects duplicate or missing cohort IDs", () => {
    assert.throws(() => buildRows([{ id: "1" }, { id: "1" }], { "1": { points: 10 } }, new Map(), false), /present and unique/);
    assert.throws(() => buildRows([{ name: "No ID" }], {}, new Map(), false), /present and unique/);
});

test("Vercel static assembly includes the LIVE STANDING browser helper", () => {
    const fs = require("node:fs");
    const path = require("node:path");
    const assembler = fs.readFileSync(path.resolve(__dirname, "../shared/assemble/assemble.js"), "utf8");
    assert.ok(assembler.includes("'live-standing.js'"), "The browser helper must be copied into the Vercel public output");
});

test("LIVE STANDING browser scripts parse without syntax errors", () => {
    const fs = require("node:fs");
    const path = require("node:path");
    const helper = fs.readFileSync(path.resolve(__dirname, "../live-standing.js"), "utf8");
    const main = fs.readFileSync(path.resolve(__dirname, "../script.js"), "utf8");
    assert.doesNotThrow(() => new Function(helper));
    assert.doesNotThrow(() => new Function(main));
});
