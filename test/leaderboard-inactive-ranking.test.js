"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

global.window = {
    TLF_SUPABASE_CONFIG: null,
    dispatchEvent() {},
    addEventListener() {}
};
global.CustomEvent = class CustomEvent {
    constructor(type, options) {
        this.type = type;
        this.detail = options && options.detail;
    }
};

test("inactive players are excluded from the main ranking and rank map", async () => {
    const { getSortedRoster, getRankMap } = await import("../shared/runtime/tournament-data.js");

    const roster = [
        { id: 1, name: "Active Danger", state: "DANGER", hearts: 3, is_infected: false, is_active: true },
        { id: 2, name: "Inactive Normal", state: "NORMAL", hearts: 3, is_infected: false, is_active: false },
        { id: 3, name: "Active Safe", state: "SAFE", hearts: 3, is_infected: false, is_active: true }
    ];

    const sorted = getSortedRoster(roster);
    assert.deepEqual(sorted.map(player => player.id), [3, 1]);

    const rankMap = getRankMap(roster);
    assert.deepEqual([...rankMap.entries()], [["3", 1], ["1", 2]]);
    assert.equal(rankMap.has("2"), false);
});