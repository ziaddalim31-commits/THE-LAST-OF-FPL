"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { buildGameweekPreview } = require("../api/_lib/tournament-engine");

function expectedTransition({ status, hearts, infected, opponentInfected, won }) {
    let nextStatus = status;
    if (won) {
        if (status === "NORMAL") nextStatus = "SAFE";
        if (status === "DANGER") nextStatus = "NORMAL";
    } else {
        if (status === "SAFE") nextStatus = "NORMAL";
        if (status === "NORMAL") nextStatus = "DANGER";
    }
    const nextHearts = !won && (status === "DANGER" || infected) ? Math.max(0, hearts - 1) : hearts;
    return {
        status: nextStatus,
        hearts: nextHearts,
        is_infected: infected || (!won && opponentInfected),
        is_active: nextHearts > 0
    };
}

test("tournament engine matches the complete per-player transition truth table", () => {
    const statuses = ["SAFE", "NORMAL", "DANGER"];
    let cases = 0;

    for (const status of statuses) {
        for (const hearts of [1, 2, 3]) {
            for (const infected of [false, true]) {
                for (const opponentInfected of [false, true]) {
                    for (const won of [false, true]) {
                        const players = [
                            { id: 1, name: "A", status, hearts, is_infected: infected, is_active: true },
                            { id: 2, name: "B", status: "SAFE", hearts: 3, is_infected: opponentInfected, is_active: true }
                        ];
                        const preview = buildGameweekPreview({
                            gameweek: { id: 9, gw_number: 9, chapter: "CHAPTER II", status: "PENDING" },
                            players,
                            matches: [{ id: 90, player_a_id: 1, player_b_id: 2, status: "PENDING" }],
                            byes: [],
                            live: {
                                ok: true, final: true, data_checked: true, stale: false,
                                players: {
                                    "1": { points: won ? 20 : 10 },
                                    "2": { points: won ? 10 : 20 }
                                }
                            }
                        });
                        const actual = preview.player_updates.find(row => row.player_id === 1);
                        assert.deepEqual(
                            { status: actual.status, hearts: actual.hearts, is_infected: actual.is_infected, is_active: actual.is_active },
                            expectedTransition({ status, hearts, infected, opponentInfected, won }),
                            `status=${status}, hearts=${hearts}, infected=${infected}, opponentInfected=${opponentInfected}, won=${won}`
                        );
                        cases += 1;
                    }
                }
            }
        }
    }

    assert.equal(cases, 72);
});

test("bye player keeps the exact before-state snapshot", () => {
    const player = { id: 3, name: "Bye", status: "DANGER", hearts: 1, is_infected: true, is_active: true };
    const preview = buildGameweekPreview({
        gameweek: { id: 9, gw_number: 9, chapter: "CHAPTER II", status: "PENDING" },
        players: [
            { id: 1, name: "A", status: "SAFE", hearts: 3, is_infected: false, is_active: true },
            { id: 2, name: "B", status: "SAFE", hearts: 3, is_infected: false, is_active: true },
            player
        ],
        matches: [{ id: 90, player_a_id: 1, player_b_id: 2, status: "PENDING" }],
        byes: [{ player_id: 3 }],
        live: { ok: true, final: true, data_checked: true, stale: false, players: { "1": { points: 20 }, "2": { points: 10 } } }
    });
    const bye = preview.player_updates.find(row => row.player_id === 3);
    assert.deepEqual(
        { status: bye.status, hearts: bye.hearts, is_infected: bye.is_infected, is_active: bye.is_active },
        { status: "DANGER", hearts: 1, is_infected: true, is_active: true }
    );
});
