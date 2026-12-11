"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

// Regression coverage for repeated confirmation. This is a JavaScript model;
// PostgreSQL row-lock behavior is covered only by the separate local PG test.

function makePlayers(count, status = "NORMAL") {
    return Array.from({ length: count }, (_, index) => ({
        id: index + 1,
        name: `Player ${index + 1}`,
        status,
        hearts: 2,
        is_infected: false,
        is_active: true
    }));
}

function applyLoss(player) {
    if (player.status === "SAFE") player.status = "NORMAL";
    else if (player.status === "NORMAL") player.status = "DANGER";
    else if (player.status === "DANGER" || player.is_infected) {
        player.hearts = Math.max(0, player.hearts - 1);
    }
    player.is_active = player.hearts > 0;
}

test("REGRESSION: a repeated confirmation applies results, hearts, and status only once (full roster)", () => {
    const store = {
        gameweekStatus: "PENDING",
        players: makePlayers(4, "NORMAL"),
        resultsApplied: 0
    };

    // Models confirm_gameweek_results: guarded by PENDING + FOR UPDATE; once the
    // gameweek leaves PENDING, any further call is rejected before any write.
    function confirmGameweekResults() {
        if (store.gameweekStatus !== "PENDING") throw new Error("GAMEWEEK_NOT_PENDING");
        store.players.forEach(applyLoss);     // exactly one transition per player
        store.resultsApplied += 1;
        store.gameweekStatus = "COMPLETED";   // leaves PENDING
        return "OK";
    }

    assert.equal(confirmGameweekResults(), "OK");
    assert.throws(() => confirmGameweekResults(), /GAMEWEEK_NOT_PENDING/);
    assert.throws(() => confirmGameweekResults(), /GAMEWEEK_NOT_PENDING/);

    // Applied exactly once across the whole roster.
    assert.equal(store.resultsApplied, 1, "results must be applied exactly once");
    assert.equal(store.gameweekStatus, "COMPLETED");

    // Each NORMAL player advanced a single step to DANGER with hearts untouched.
    // A double application would have applied a DANGER loss (hearts 2 -> 1).
    for (const player of store.players) {
        assert.equal(player.status, "DANGER");
        assert.equal(player.hearts, 2, "hearts must not be decremented twice");
        assert.equal(player.is_active, true);
    }
});
