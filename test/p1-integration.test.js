"use strict";

// P1 Integration tests: Cohort identity validation + Press leakage prevention.
// These tests mock the browser globals and /api/forest-public response shape
// to verify the front-end logic without hitting Supabase.

const test = require("node:test");
const assert = require("node:assert/strict");

// Load the pure ranking module
const { computeForestRanking, buildRankMap } = require("../forest-ranking");

// Minimal DOM-like environment for script.js functions
global.window = {
    TLF_SUPABASE_CONFIG: null,
    dispatchEvent() {},
    addEventListener() {},
    forestPlayersById: new Map(),
    forestPublicLoaded: false,
    forestPublicMeta: null,
    forestChallenges: [],
    forestPublicData: null,
    forestOfficialCohortIds: null,
    playersLoadedFromDatabase: false,
    roster: [],
    gwPointsByPlayerId: new Map(),
    activeStatusFilter: "ALL",
    activeSearch: "",
    currentGameweek: null,
    currentGameweekBye: null,
    currentMatches: [],
    matchesLoadedFromDatabase: false,
    gwPointsLoaded: false,
    gwPointsGameweek: null,
    pointsGwLabel: "—",
    getInitials: (name) => name?.split(" ").map(w => w[0]).join("") || "?",
    escapeHTML: (v) => String(v).replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c])),
    CustomEvent: class CustomEvent {
        constructor(type, options) { this.type = type; this.detail = options?.detail; }
    },
    document: {
        getElementById: () => null,
        querySelectorAll: () => [],
        createDocumentFragment: () => ({ appendChild: () => {} }),
        addEventListener: () => {},
    },
    console: console,
    setTimeout: global.setTimeout,
    clearTimeout: global.clearTimeout,
};

global.document = global.window.document;
global.CustomEvent = global.window.CustomEvent;
global.escapeHTML = global.window.escapeHTML;
global.getInitials = global.window.getInitials;

// Helper to create a mock Forest player entry matching /api/forest-public shape
function forestPlayer(id, overrides = {}) {
    return {
        player_id: id,
        name: `Player ${id}`,
        survival_status: "STABLE",
        infection_status: "CLEAN",
        hearts: 3,
        medkits: 0,
        antidotes: 0,
        pending_antidotes: 0,
        critical_h2h_wins: 0,
        survival_points: 100 - id * 5,
        ...overrides
    };
}

// Helper to create a Chapter II legacy player (not in cohort)
function legacyPlayer(id, overrides = {}) {
    return {
        id: id,
        name: `Legacy ${id}`,
        state: "SAFE",
        hearts: 3,
        is_infected: false,
        is_active: true,
        fpl_points: 50,
        ...overrides
    };
}

// Helper to simulate a successful Forest load with given players
function mockForestLoad(players) {
    const m = global.window.forestPlayersById;
    m.clear();
    const cohortIds = new Set();
    players.forEach(p => {
        if (p && Number.isFinite(Number(p.player_id))) {
            const pid = String(p.player_id);
            m.set(pid, p);
            cohortIds.add(pid);
        }
    });
    global.window.forestPublicMeta = { player_count: players.length };
    global.window.forestChallenges = [];
    global.window.forestPublicLoaded = players.length === 14;
    global.window.forestPublicData = global.window.forestPublicLoaded
        ? { players: [...m.values()], challenges: [], meta: global.window.forestPublicMeta }
        : null;
    // Capture official cohort on first successful load
    if (global.window.forestPublicLoaded && global.window.forestOfficialCohortIds === null) {
        global.window.forestOfficialCohortIds = cohortIds;
    }
}

// Reset all mocks between tests
function resetMocks() {
    global.window.forestPlayersById.clear();
    global.window.forestPublicLoaded = false;
    global.window.forestPublicMeta = null;
    global.window.forestChallenges = [];
    global.window.forestPublicData = null;
    global.window.forestOfficialCohortIds = null;
    global.window.playersLoadedFromDatabase = false;
    global.window.roster = [];
    global.window.gwPointsByPlayerId.clear();
    global.window.activeStatusFilter = "ALL";
    global.window.activeSearch = "";
    global.window.currentGameweek = null;
    global.window.currentGameweekBye = null;
    global.window.currentMatches = [];
    global.window.matchesLoadedFromDatabase = false;
    global.window.gwPointsLoaded = false;
    global.window.gwPointsGameweek = null;
}

// Dynamically load script.js functions we need to test by evaluating the relevant parts
// Since script.js is large and has browser dependencies, we re-implement the minimal
// functions under test here using the same logic, referencing the actual forest-ranking.js.

function getForestRankingEntries() {
    const w = global.window;
    if (!w.forestPublicLoaded || w.forestPlayersById.size !== 14) return null;
    if (w.forestOfficialCohortIds === null) return null;
    const currentIds = new Set(w.forestPlayersById.keys());
    if (currentIds.size !== w.forestOfficialCohortIds.size) return null;
    for (const id of currentIds) {
        if (!w.forestOfficialCohortIds.has(id)) return null;
    }
    return computeForestRanking([...w.forestPlayersById.values()]);
}

function forestRankingState() {
    const w = global.window;
    if (w.forestPublicLoaded) return "loaded";
    if (w.forestPublicLoaded === false) {
        return w.forestPlayersById.size > 0 || w.forestPublicMeta ? "partial" : "unavailable";
    }
    return "loading";
}

// CF layer functions (reimplemented from index.html for testing)
function forestEntry(pid) {
    const m = global.window.forestPlayersById;
    return m && typeof m.get === "function" ? (m.get(String(pid)) || null) : null;
}

function cfSurvivalOf(p) { const e = forestEntry(p.player_id); return e ? e.survival_status : null; }
function cfInfectionOf(p) { const e = forestEntry(p.player_id); return e ? e.infection_status : null; }
function spOf(p) { const e = forestEntry(p.player_id); return e && Number.isFinite(Number(e.survival_points)) ? Number(e.survival_points) : 0; }
function forestRankOf(p) { const e = forestEntry(p.player_id); return e && Number.isFinite(Number(e.rank)) ? Number(e.rank) : 0; }

function baseCohortList() {
    const m = global.window.forestPlayersById;
    if (!m || typeof m.values !== "function") return [];
    const arr = [];
    m.forEach(v => { if (v && Number.isFinite(Number(v.player_id))) arr.push(v); });
    return arr;
}

function effectiveList(state) {
    const q = (global.window.activeSearch || "").trim().toLowerCase();
    let list = baseCohortList().filter(p => {
        const name = p.name || "";
        return name.toLowerCase().includes(q);
    });
    if (state.survival !== "ALL") list = list.filter(p => cfSurvivalOf(p) === state.survival);
    if (state.infection !== "ALL") list = list.filter(p => cfInfectionOf(p) === state.infection);
    return list;
}

function sortedForDisplay(list, state) {
    const copy = list.slice();
    if (state.sort === "survival-points") {
        copy.sort((a, b) => spOf(b) - spOf(a) || forestRankOf(a) - forestRankOf(b));
    }
    // points-desc is REMOVED for Chapter III
    return copy;
}

// ===== TESTS =====

test("Cohort validation: correct 14 IDs accepted", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1));
    mockForestLoad(players);
    const ranked = getForestRankingEntries();
    assert.ok(ranked);
    assert.equal(ranked.length, 14);
});

test("Cohort validation: rejects 14 players with wrong IDs (not matching official cohort)", () => {
    resetMocks();
    // First load: official cohort IDs 1..14
    const official = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1));
    mockForestLoad(official);
    assert.ok(global.window.forestOfficialCohortIds !== null);
    assert.equal(global.window.forestOfficialCohortIds.size, 14);

    // Second load: same count but different IDs (e.g., 100..113)
    resetMocks(); // Note: we reset mocks but keep forestOfficialCohortIds from first load
    // Actually we need to simulate the scenario where forestOfficialCohortIds is already set
    // but forestPlayersById has different IDs. Let's manually set it.
    const w = global.window;
    w.forestOfficialCohortIds = new Set(Array.from({ length: 14 }, (_, i) => String(i + 1))); // IDs 1..14

    const wrongIds = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 100)); // IDs 100..113
    mockForestLoad(wrongIds);

    const ranked = getForestRankingEntries();
    assert.equal(ranked, null, "Must reject cohort with different IDs");
});

test("Cohort validation: rejects duplicate IDs", () => {
    resetMocks();
    const w = global.window;
    w.forestOfficialCohortIds = new Set(Array.from({ length: 14 }, (_, i) => String(i + 1)));

    // 13 unique + 1 duplicate = 13 entries in Map
    const withDup = [...Array.from({ length: 13 }, (_, i) => forestPlayer(i + 1)), forestPlayer(1)];
    mockForestLoad(withDup);
    const ranked = getForestRankingEntries();
    assert.equal(ranked, null, "Must reject cohort with duplicate IDs");
});

test("Cohort validation: rejects incomplete cohort (< 14)", () => {
    resetMocks();
    const w = global.window;
    w.forestOfficialCohortIds = new Set(Array.from({ length: 14 }, (_, i) => String(i + 1)));

    const incomplete = Array.from({ length: 13 }, (_, i) => forestPlayer(i + 1));
    mockForestLoad(incomplete);
    const ranked = getForestRankingEntries();
    assert.equal(ranked, null, "Must reject cohort with < 14 players");
});

test("Cohort validation: rejects when official cohort not yet captured", () => {
    resetMocks();
    // No prior successful load, so forestOfficialCohortIds is null
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1));
    mockForestLoad(players);
    // Manually clear the captured cohort to simulate the edge case
    global.window.forestOfficialCohortIds = null;
    const ranked = getForestRankingEntries();
    assert.equal(ranked, null, "Must reject when official cohort IDs not captured");
});

test("Press leakage: Chapter II legacy players never appear in baseCohortList", () => {
    resetMocks();
    const cohort = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1));
    mockForestLoad(cohort);
    // Add legacy players to global roster (simulating Chapter II data)
    global.window.roster = [legacyPlayer(99), legacyPlayer(100), ...cohort.map(p => ({ id: p.player_id, name: p.name }))];

    const list = baseCohortList();
    assert.equal(list.length, 14, "baseCohortList returns only Forest cohort");
    for (const p of list) {
        assert.ok(p.player_id >= 1 && p.player_id <= 14, "All players have cohort IDs");
    }
});

test("Press leakage: effectiveList with search only returns cohort players", () => {
    resetMocks();
    const cohort = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, { name: `Survivor ${i + 1}` }));
    mockForestLoad(cohort);
    global.window.roster = [legacyPlayer(99, { name: "Legacy One" }), legacyPlayer(100, { name: "Legacy Two" })];
    global.window.activeSearch = "Legacy";

    const list = effectiveList({ survival: "ALL", infection: "ALL", sort: "rank" });
    assert.equal(list.length, 0, "Search for legacy names returns empty (not in cohort)");
});

test("Press leakage: effectiveList with survival/infection filter only filters within cohort", () => {
    resetMocks();
    const cohort = [
        forestPlayer(1, { survival_status: "STABLE", infection_status: "CLEAN" }),
        forestPlayer(2, { survival_status: "CRITICAL", infection_status: "INFECTED" }),
        ...Array.from({ length: 12 }, (_, i) => forestPlayer(i + 3, { survival_status: "STABLE", infection_status: "CLEAN" }))
    ];
    mockForestLoad(cohort);
    global.window.roster = [legacyPlayer(99)];

    const filteredSurvival = effectiveList({ survival: "CRITICAL", infection: "ALL", sort: "rank" });
    assert.equal(filteredSurvival.length, 1);
    assert.equal(filteredSurvival[0].player_id, 2);

    const filteredInfection = effectiveList({ survival: "ALL", infection: "INFECTED", sort: "rank" });
    assert.equal(filteredInfection.length, 1);
    assert.equal(filteredInfection[0].player_id, 2);
});

test("Press leakage: sortedForDisplay uses survival-points only; no points-desc path", () => {
    resetMocks();
    const cohort = [
        forestPlayer(1, { survival_points: 50, hearts: 3 }),
        forestPlayer(2, { survival_points: 60, hearts: 1 }),
        forestPlayer(3, { survival_points: 60, hearts: 3 }),
        // Give remaining players low SP so they don't interfere with top-3 test
        ...Array.from({ length: 11 }, (_, i) => forestPlayer(i + 4, { survival_points: 10 - i }))
    ];
    mockForestLoad(cohort);

    // Pre-compute ranks on the cohort (simulating getForestRankingEntries)
    const ranked = computeForestRanking([...global.window.forestPlayersById.values()]);
    // Write ranks back to the map so forestRankOf works
    ranked.forEach(e => global.window.forestPlayersById.set(String(e.player_id), e));

    const list = effectiveList({ survival: "ALL", infection: "ALL", sort: "survival-points" });
    const sorted = sortedForDisplay(list, { sort: "survival-points" });
    // Player 3 (60 SP, 3 hearts) should rank above Player 2 (60 SP, 1 heart)
    assert.equal(sorted[0].player_id, 3);
    assert.equal(sorted[1].player_id, 2);
    assert.equal(sorted[2].player_id, 1);
});

test("Press leakage: forestRankOf returns 0 for non-cohort players; profile shows —", () => {
    resetMocks();
    const cohort = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1));
    mockForestLoad(cohort);

    const legacy = { player_id: 999, name: "Legacy Player" };
    const rank = forestRankOf(legacy);
    assert.equal(rank, 0, "Non-cohort player gets rank 0");

    // Profile sub text logic
    const subText = rank > 0 ? "#" + String(rank).padStart(2, "0") : "—";
    assert.equal(subText, "—", "Profile shows — for non-cohort player");
});

test("No Chapter II fallback: getForestRankingEntries returns null when Forest unavailable", () => {
    resetMocks();
    global.window.forestPublicLoaded = false;
    global.window.forestPlayersById.clear();
    global.window.roster = Array.from({ length: 24 }, (_, i) => legacyPlayer(i + 1));
    global.window.playersLoadedFromDatabase = true;

    const ranked = getForestRankingEntries();
    assert.equal(ranked, null, "Must return null, not Chapter II roster");
});

test("No Chapter II fallback: ranking unavailable state is honest", () => {
    resetMocks();
    global.window.forestPublicLoaded = false;
    global.window.forestPlayersById.clear();
    global.window.forestOfficialCohortIds = null;

    const state = forestRankingState();
    assert.equal(state, "unavailable");
});
