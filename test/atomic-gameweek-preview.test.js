"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { validateFplMapping, buildAtomicGameweekPreview } = require("../api/_lib/atomic-gameweek-preview");

function fixtureInput() {
    const players = [
        { id: 1, name: "A", status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        { id: 2, name: "B", status: "SAFE", hearts: 3, is_infected: false, is_active: true },
        { id: 3, name: "C", status: "NORMAL", hearts: 2, is_infected: false, is_active: true },
        { id: 4, name: "D", status: "NORMAL", hearts: 2, is_infected: false, is_active: true },
        { id: 5, name: "Inactive", status: "SAFE", hearts: 0, is_infected: false, is_active: false }
    ];
    const fplLinks = { "1": 101, "2": 102, "3": 103, "4": 104, "5": 105 };
    const livePlayers = {};
    for (const [id, entry] of Object.entries(fplLinks)) {
        livePlayers[id] = { fpl_entry_id: entry, points: id === "1" ? 20 : id === "3" ? 15 : id === "4" ? 5 : 10,
            vice_captain_points: 0, bench_points: [0, 0, 0, 0] };
    }
    return {
        gameweek: { id: 9, gw_number: 9, chapter: "CHAPTER II", status: "PENDING" },
        players,
        matches: [
            { id: 91, gameweek_id: 9, player_a_id: 1, player_b_id: 2, status: "PENDING" },
            { id: 92, gameweek_id: 9, player_a_id: 3, player_b_id: 4, status: "PENDING" }
        ],
        byes: [],
        live: { ok: true, final: true, data_checked: true, stale: false, updated_at: "snapshot-1", players: livePlayers },
        fplLinks,
        gameweeks: [
            { id: 9, gw_number: 9, chapter: "CHAPTER II", status: "PENDING" },
            { id: 10, gw_number: 10, chapter: "CHAPTER II", status: "PENDING" }
        ],
        allMatches: [
            { id: 91, gameweek_id: 9, player_a_id: 1, player_b_id: 2, status: "PENDING" },
            { id: 92, gameweek_id: 9, player_a_id: 3, player_b_id: 4, status: "PENDING" }
        ],
        allByes: []
    };
}

test("validates tournament IDs against live.players[tournamentPlayerId] and allows known inactive links", () => {
    const input = fixtureInput();
    const mapping = validateFplMapping(input);
    assert.deepEqual(mapping, { "1": 101, "2": 102, "3": 103, "4": 104 });
});

test("rejects a live fpl_entry_id that does not match fpl-links.json", () => {
    const input = fixtureInput();
    input.live.players["2"].fpl_entry_id = 999;
    assert.throws(() => validateFplMapping(input), /FPL_ENTRY_ID_MISMATCH/);
});

test("rejects a mapping key for a tournament player absent from the loaded roster", () => {
    const input = fixtureInput();
    input.fplLinks["999"] = 999;
    input.live.players["999"] = { fpl_entry_id: 999, points: 12 };
    assert.throws(() => validateFplMapping(input), /FPL_PLAYER_UNKNOWN/);
});

test("rejects a missing FPL mapping for an active participant", () => {
    const input = fixtureInput();
    delete input.fplLinks["2"];
    assert.throws(() => validateFplMapping(input), /FPL_MAPPING_MISSING/);
});

test("rejects an unknown live player key while allowing configured inactive players", () => {
    const input = fixtureInput();
    input.live.players["999"] = { fpl_entry_id: 999, points: 12 };
    assert.throws(() => validateFplMapping(input), /FPL_PLAYER_UNKNOWN/);
});

test("rejects duplicate configured FPL entry IDs", () => {
    const input = fixtureInput();
    input.fplLinks["4"] = input.fplLinks["3"];
    assert.throws(() => validateFplMapping(input), /FPL_MAPPING_DUPLICATE/);
});

test("rejects numeric aliases such as 103 and 00103 as duplicate entry IDs", () => {
    const input = fixtureInput();
    input.fplLinks["4"] = "00103";
    assert.throws(() => validateFplMapping(input), /FPL_MAPPING_DUPLICATE/);
});

test("accepts a correct mapping and live record for a known inactive player", () => {
    const input = fixtureInput();
    input.fplLinks["5"] = "105";
    input.live.players["5"].fpl_entry_id = 105;
    const mapping = validateFplMapping(input);
    assert.deepEqual(mapping, { "1": 101, "2": 102, "3": 103, "4": 104 });
});

test("rejects existing next-round fixtures that are not pending", () => {
    const input = fixtureInput();
    input.gameweeks[1].status = "PENDING";
    input.allMatches.push(
        { id: 1001, gameweek_id: 10, player_a_id: 1, player_b_id: 3, status: "COMPLETED" },
        { id: 1002, gameweek_id: 10, player_a_id: 2, player_b_id: 4, status: "PENDING" }
    );
    assert.throws(() => buildAtomicGameweekPreview(input), /EXISTING_FIXTURE_NOT_PENDING/);
});

test("fails closed before GW14 when fewer than two active players remain", () => {
    const input = fixtureInput();
    input.players = [input.players[0]];
    input.matches = [];
    input.byes = [{ id: 77, gameweek_id: 9, player_id: 1 }];
    input.fplLinks = { "1": 101 };
    input.live.players = { "1": { fpl_entry_id: 101, points: 10 } };
    assert.throws(() => buildAtomicGameweekPreview(input), /TERMINAL_TOURNAMENT_REQUIRES_RULES/);
});

test("builds next fixtures from the exact post-result roster and binds them into the apply payload", () => {
    const input = fixtureInput();
    const result = buildAtomicGameweekPreview({ ...input, byePlayerId: null });
    assert.equal(result.payload.gameweek_id, 9);
    assert.equal(result.payload.snapshot_meta.updated_at, "snapshot-1");
    assert.deepEqual(result.payload.fpl_mapping, { "1": 101, "2": 102, "3": 103, "4": 104 });
    assert.equal(result.payload.fixtures.length, 2);
    assert.equal(result.payload.bye_player_id, null);
    for (const nextFixture of result.payload.fixtures) {
        assert.notEqual(
            `${Math.min(nextFixture.player_a_id, nextFixture.player_b_id)}:${Math.max(nextFixture.player_a_id, nextFixture.player_b_id)}`,
            "1:2"
        );
        assert.notEqual(
            `${Math.min(nextFixture.player_a_id, nextFixture.player_b_id)}:${Math.max(nextFixture.player_a_id, nextFixture.player_b_id)}`,
            "3:4"
        );
    }
    assert.deepEqual(result.preview.next_gameweek_fixture_details.map(row => [row.player_a_name, row.player_b_name]),
        result.payload.fixtures.map(row => [input.players.find(p => p.id === row.player_a_id).name,
            input.players.find(p => p.id === row.player_b_id).name]));
});
