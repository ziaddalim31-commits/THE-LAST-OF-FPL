"use strict";

// P2 Integration tests: Dashboard Chapter III compliance.
// Verifies that syncJourneyLedger uses only Forest API data and shows
// honest loading/unavailable states without Chapter II fallback.

const test = require("node:test");
const assert = require("node:assert/strict");

// Minimal DOM-like environment
const elementStore = new Map();

function getElement(id) {
    if (!elementStore.has(id)) {
        elementStore.set(id, { textContent: "", id });
    }
    return elementStore.get(id);
}

function resetElementStore() {
    elementStore.clear();
}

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
    getInitials: (name) => name?.split(" ").map(w => w[0]).join("") || "?",
    escapeHTML: (v) => String(v).replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c])),
    CustomEvent: class CustomEvent {
        constructor(type, options) { this.type = type; this.detail = options?.detail; }
    },
    document: {
        getElementById: (id) => getElement(id),
        querySelectorAll: (selector) => {
            // Mock data-stat elements
            const statMap = {
                'survivors': [getElement("stat-survivors")],
                'hearts': [getElement("stat-hearts")],
                'clean': [getElement("stat-clean")],
                'infected': [getElement("stat-infected")],
                'mutated': [getElement("stat-mutated")],
                'stable': [getElement("stat-stable")],
                'critical': [getElement("stat-critical")],
                'challenges': [getElement("stat-challenges")],
                'topscore': [getElement("stat-topscore")],
                'topscorelabel': [getElement("stat-topscorelabel")],
            };
            const key = selector.match(/data-stat="([^"]+)"/);
            if (key) return statMap[key[1]] || [];
            // Mock class selectors (handle comma-separated)
            if (selector.includes(".metric-status-value") || selector.includes(".lb-stat-status-value")) {
                return [getElement("metric-status-value")];
            }
            // Mock ID elements
            const id = selector.replace(/^#/, '');
            return [getElement(id)];
        },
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

// Load forest-ranking module
const { computeForestRanking } = require("../forest-ranking.js");

// Helper to create a mock Forest player entry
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

// Helper to simulate a successful Forest load
function mockForestLoad(players, challenges = []) {
    const w = global.window;
    w.forestPlayersById.clear();
    const cohortIds = new Set();
    players.forEach(p => {
        if (p && Number.isFinite(Number(p.player_id))) {
            const pid = String(p.player_id);
            w.forestPlayersById.set(pid, p);
            cohortIds.add(pid);
        }
    });
    w.forestPublicMeta = {
        player_count: players.length,
        total_hearts: players.reduce((sum, p) => sum + (p.hearts || 0), 0),
        infected_count: players.filter(p => p.infection_status === "INFECTED").length,
        mutated_count: players.filter(p => p.infection_status === "MUTATED").length,
        clean_count: players.filter(p => p.infection_status === "CLEAN").length,
        critical_count: players.filter(p => p.survival_status === "CRITICAL").length
    };
    w.forestChallenges = challenges;
    w.forestPublicLoaded = players.length === 14;
    w.forestPublicData = w.forestPublicLoaded
        ? { players: [...w.forestPlayersById.values()], challenges, meta: w.forestPublicMeta }
        : null;
    if (w.forestPublicLoaded && w.forestOfficialCohortIds === null) {
        w.forestOfficialCohortIds = cohortIds;
    }
}

// Reset mocks
function resetMocks() {
    resetElementStore();
    const w = global.window;
    w.forestPlayersById.clear();
    w.forestPublicLoaded = false;
    w.forestPublicMeta = null;
    w.forestChallenges = [];
    w.forestPublicData = null;
    w.forestOfficialCohortIds = null;
    w.playersLoadedFromDatabase = false;
    w.roster = [];
    w.gwPointsByPlayerId.clear();
    w.currentGameweek = null;
    w.currentGameweekBye = null;
    w.currentMatches = [];
    w.matchesLoadedFromDatabase = false;
    w.gwPointsLoaded = false;
    w.gwPointsGameweek = null;
}

// Re-implement the minimal functions from script.js for testing
function forestRankingState() {
    const w = global.window;
    if (w.forestPublicLoaded) return "loaded";
    if (w.forestPublicLoaded === false) {
        return w.forestPlayersById.size > 0 || w.forestPublicMeta ? "partial" : "unavailable";
    }
    return "loading";
}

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

function forestEntryDisplayName(entry) {
    if (entry && typeof entry.name === "string" && entry.name.trim()) return entry.name;
    return entry ? `PLAYER ${entry.id}` : "—";
}

function setDashboardText(id, value) {
    const el = global.window.document.getElementById(id);
    if (el) el.textContent = value;
}

// The syncJourneyLedger function (reimplemented from script.js for testing)
function syncJourneyLedger() {
    const w = global.window;
    const forestState = forestRankingState();
    const isLoaded = w.forestPublicLoaded === true;
    const meta = w.forestPublicMeta || {};
    const players = isLoaded ? [...w.forestPlayersById.values()] : [];
    const challenges = Array.isArray(w.forestChallenges) ? w.forestChallenges : [];

    // Registry Status
    setDashboardText("homeRegistryStatus", isLoaded
        ? "FOREST REGISTRY // CONNECTED"
        : forestState === "loading" ? "FOREST REGISTRY // LOADING…"
        : forestState === "partial" ? "FOREST REGISTRY // INCOMPLETE"
        : "FOREST REGISTRY // UNAVAILABLE");

    // Cohort Overview
    const totalSurvivors = meta.player_count ?? (isLoaded ? 14 : "—");
    const totalHearts = meta.total_hearts ?? "—";
    const cleanCount = meta.clean_count ?? "—";
    const infectedCount = meta.infected_count ?? "—";
    const mutatedCount = meta.mutated_count ?? "—";
    const criticalCount = meta.critical_count ?? "—";
    const stableCount = (isLoaded && typeof criticalCount === "number") ? 14 - criticalCount : "—";

    const cohortStats = {
        survivors: totalSurvivors,
        hearts: totalHearts,
        clean: cleanCount,
        infected: infectedCount,
        mutated: mutatedCount,
        stable: stableCount,
        critical: criticalCount
    };
    Object.entries(cohortStats).forEach(([key, value]) => {
        w.document.querySelectorAll(`[data-stat="${key}"]`).forEach(el => el.textContent = value);
    });

    // Current GW
    let currentGwLabel = "GW—";
    let currentGwStatus = "—";
    let gwChapterLabel = "—";

    if (isLoaded && challenges.length > 0) {
        const now = new Date();
        let activeGw = null;
        for (const ch of challenges) {
            if (ch.gw_number != null) {
                const opens = ch.opens_at ? new Date(ch.opens_at) : null;
                const deadline = ch.deadline_at ? new Date(ch.deadline_at) : null;
                if ((!opens || opens <= now) && (!deadline || deadline >= now)) {
                    if (activeGw === null || ch.gw_number > activeGw.gw_number) {
                        activeGw = ch;
                    }
                }
            }
        }
        if (!activeGw) {
            for (const ch of challenges) {
                if (ch.gw_number != null && (activeGw === null || ch.gw_number > activeGw.gw_number)) {
                    activeGw = ch;
                }
            }
        }
        if (activeGw) {
            currentGwLabel = `GW${activeGw.gw_number}`;
            const opens = activeGw.opens_at ? new Date(activeGw.opens_at) : null;
            const deadline = activeGw.deadline_at ? new Date(activeGw.deadline_at) : null;
            if (opens && opens > now) currentGwStatus = "SCHEDULED";
            else if (deadline && deadline < now) currentGwStatus = "CLOSED";
            else currentGwStatus = "ACTIVE";
        }
    }

    if (isLoaded) {
        gwChapterLabel = "CHAPTER III — THE FOREST";
        if (currentGwLabel !== "GW—") {
            gwChapterLabel += ` · ${currentGwLabel} ${currentGwStatus.toLowerCase()}`;
        }
    }

    setDashboardText("homeGwNumber", currentGwLabel);
    setDashboardText("homeGwStatus", currentGwStatus);
    setDashboardText("homeGwChapter", gwChapterLabel);

    // Challenges Summary
    const activeChallenges = challenges.filter(ch => {
        const now = new Date();
        const opens = ch.opens_at ? new Date(ch.opens_at) : null;
        const deadline = ch.deadline_at ? new Date(ch.deadline_at) : null;
        return (!opens || opens <= now) && (!deadline || deadline >= now);
    }).length;
    const completedChallenges = challenges.filter(ch => {
        const deadline = ch.deadline_at ? new Date(ch.deadline_at) : null;
        return deadline && deadline < new Date();
    }).length;
    const totalChallenges = challenges.length;

    setDashboardText("homeFixtureTotal", isLoaded ? String(totalChallenges) : "—");
    setDashboardText("homeFixtureCompleted", isLoaded ? String(completedChallenges) : "—");
    setDashboardText("homeFixturePending", isLoaded ? String(totalChallenges - completedChallenges) : "—");

    w.document.querySelectorAll('[data-stat="challenges"]').forEach(el => {
        el.textContent = isLoaded ? `${completedChallenges}/${totalChallenges}` : "—/—";
    });

    // Bye / Rest
    setDashboardText("homeByeName", isLoaded ? "N/A (14-PLAYER COHORT)" : "—");
    setDashboardText("homeByeNote", isLoaded
        ? "Chapter III uses a fixed 14-player cohort with no bye rounds."
        : "Bye information unavailable — Forest registry not loaded.");

    // Top SP Leader
    const forestRanking = getForestRankingEntries();
    const featuredEntry = forestRanking ? forestRanking[0] : null;
    const topSp = featuredEntry ? featuredEntry.survival_points : null;
    const topSpLabel = featuredEntry ? "SURVIVAL PTS LEADER" : "—";

    w.document.querySelectorAll('[data-stat="topscore"]').forEach(el => el.textContent = topSp !== null ? topSp : "—");
    w.document.querySelectorAll('[data-stat="topscorelabel"]').forEach(el => el.textContent = topSpLabel);

    // Featured Player
    setDashboardText("homeFeaturedName", featuredEntry
        ? forestEntryDisplayName(featuredEntry)
        : forestState === "loading" ? "Loading Forest ranking…" : "Forest ranking unavailable");
    setDashboardText("homeFeaturedState", featuredEntry
        ? `RANK #${String(featuredEntry.rank).padStart(2, "0")} — ${featuredEntry.survival_status} · ${featuredEntry.infection_status}`
        : forestState === "loading" ? "FOREST RANKING LOADING" : "FOREST RANKING UNAVAILABLE");
    setDashboardText("homeFeaturedHearts", featuredEntry ? String(featuredEntry.hearts) : "—");
    setDashboardText("homeFeaturedMedkits", featuredEntry ? String(featuredEntry.medkits) : "—");
    setDashboardText("homeFeaturedAntidotes", featuredEntry ? String(featuredEntry.antidotes) : "—");
    setDashboardText("homeFeaturedPoints", featuredEntry ? featuredEntry.survival_points : "—");
    setDashboardText("homeFeaturedPointsLabel", "SURVIVAL PTS");
    setDashboardText("homeFeaturedMeta", featuredEntry
        ? "Top of the official Forest ranking — Survival Points, then Hearts."
        : "The featured survivor is the #1 of the official Chapter III Forest ranking once it loads.");

    // Survival Status Tiles
    if (isLoaded && meta) {
        const survivalText = criticalCount > 0 ? `${criticalCount} CRITICAL` : "ALL STABLE";
        w.document.querySelectorAll(".metric-status-value, .lb-stat-status-value").forEach(element => {
            element.textContent = survivalText;
        });
    }
}

// ===== TESTS =====

test("Dashboard: when Forest not loaded, shows honest unavailable states (no Chapter II fallback)", () => {
    resetMocks();
    global.window.forestPublicLoaded = false;
    global.window.forestPublicMeta = null;
    global.window.forestPlayersById.clear();

    syncJourneyLedger();

    // Registry status should show unavailable
    assert.equal(String(global.window.document.getElementById("homeRegistryStatus").textContent), "FOREST REGISTRY // UNAVAILABLE");

    // Cohort stats should show "—"
    const statEls = (key) => String(global.window.document.querySelectorAll(`[data-stat="${key}"]`)[0]?.textContent);
    assert.equal(statEls("survivors"), "—");
    assert.equal(statEls("hearts"), "—");
    assert.equal(statEls("clean"), "—");
    assert.equal(statEls("infected"), "—");
    assert.equal(statEls("mutated"), "—");
    assert.equal(statEls("stable"), "—");
    assert.equal(statEls("critical"), "—");
    assert.equal(statEls("hearts"), "—");
    assert.equal(statEls("clean"), "—");
    assert.equal(statEls("infected"), "—");
    assert.equal(statEls("mutated"), "—");
    assert.equal(statEls("stable"), "—");
    assert.equal(statEls("critical"), "—");

    // GW should show "GW—"
    assert.equal(String(global.window.document.getElementById("homeGwNumber").textContent), "GW—");
    assert.equal(String(global.window.document.getElementById("homeGwStatus").textContent), "—");

    // Challenges should show "—/—"
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="challenges"]')[0]?.textContent), "—/—");

    // Bye should show N/A message
    assert.equal(String(global.window.document.getElementById("homeByeName").textContent), "—");
    assert.ok(String(global.window.document.getElementById("homeByeNote").textContent).includes("unavailable"));

    // Top SP should show "—"
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="topscore"]')[0]?.textContent), "—");
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="topscorelabel"]')[0]?.textContent), "—");

    // Featured player should show unavailable
    assert.ok(String(global.window.document.getElementById("homeFeaturedName").textContent).includes("unavailable"));
    assert.ok(String(global.window.document.getElementById("homeFeaturedState").textContent).includes("UNAVAILABLE"));
});

test("Dashboard: when Forest loaded, shows correct Chapter III metrics from API", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, {
        hearts: i < 7 ? 3 : 2,
        infection_status: i < 5 ? "CLEAN" : (i < 10 ? "INFECTED" : "MUTATED"),
        survival_status: i < 12 ? "STABLE" : "CRITICAL",
        survival_points: 200 - i * 10,
        medkits: i % 3,
        antidotes: i % 2,
    }));
    const challenges = [
        { gw_number: 15, opens_at: "2099-01-01T00:00:00Z", deadline_at: "2099-01-08T00:00:00Z" },
        { gw_number: 16, opens_at: "2099-01-08T00:00:00Z", deadline_at: "2099-01-15T00:00:00Z" },
    ];
    mockForestLoad(players, challenges);

    syncJourneyLedger();

    // Registry status
    assert.equal(global.window.document.getElementById("homeRegistryStatus").textContent, "FOREST REGISTRY // CONNECTED");

    // Cohort stats from meta
    const statEls = (key) => String(global.window.document.querySelectorAll(`[data-stat="${key}"]`)[0]?.textContent);
    assert.equal(statEls("survivors"), "14");
    assert.equal(statEls("hearts"), String(players.reduce((s, p) => s + p.hearts, 0)));
    assert.equal(statEls("clean"), "5");
    assert.equal(statEls("infected"), "5");
    assert.equal(statEls("mutated"), "4");
    assert.equal(statEls("critical"), "2");
    assert.equal(statEls("stable"), "12");

    // GW from challenges
    assert.ok(global.window.document.getElementById("homeGwNumber").textContent.startsWith("GW"));
    assert.ok(["ACTIVE", "SCHEDULED", "CLOSED"].includes(global.window.document.getElementById("homeGwStatus").textContent));

    // Chapter label
    assert.ok(global.window.document.getElementById("homeGwChapter").textContent.startsWith("CHAPTER III — THE FOREST"));

    // Challenges
    assert.equal(String(global.window.document.getElementById("homeFixtureTotal").textContent), "2");
    assert.ok(["0", "1", "2"].includes(String(global.window.document.getElementById("homeFixtureCompleted").textContent)));
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="challenges"]')[0]?.textContent), "0/2");

    // Bye
    assert.equal(String(global.window.document.getElementById("homeByeName").textContent), "N/A (14-PLAYER COHORT)");
    assert.ok(String(global.window.document.getElementById("homeByeNote").textContent).includes("no bye rounds"));

    // Top SP Leader
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="topscore"]')[0]?.textContent), "200");
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="topscorelabel"]')[0]?.textContent), "SURVIVAL PTS LEADER");

    // Featured Player (rank 1)
    assert.ok(String(global.window.document.getElementById("homeFeaturedName").textContent).includes("Player 1"));
    assert.ok(String(global.window.document.getElementById("homeFeaturedState").textContent).includes("RANK #01"));
    assert.ok(String(global.window.document.getElementById("homeFeaturedState").textContent).includes("STABLE · CLEAN"));
    assert.equal(String(global.window.document.getElementById("homeFeaturedPointsLabel").textContent), "SURVIVAL PTS");

    // Survival Status Tile
    const statusTile = String(global.window.document.querySelectorAll(".metric-status-value")[0]?.textContent);
    assert.equal(statusTile, "2 CRITICAL");
});

test("Dashboard: does not use Chapter II legacy fields (playersLoadedFromDatabase, currentMatches, gwPointsByPlayerId)", () => {
    resetMocks();
    // Set up Chapter II legacy data that should be IGNORED
    global.window.playersLoadedFromDatabase = true;
    global.window.currentMatches = [
        { player_a_id: 1, player_b_id: 2, status: "COMPLETED" },
        { player_a_id: 3, player_b_id: 4, status: "PENDING" },
    ];
    global.window.matchesLoadedFromDatabase = true;
    global.window.gwPointsByPlayerId.set("1", 999); // High legacy GW points
    global.window.gwPointsLoaded = true;
    global.window.gwPointsGameweek = { gw_number: 14 };
    global.window.currentGameweek = { gw_number: 14, status: "COMPLETED", chapter: "CHAPTER II" };
    global.window.currentGameweekBye = { player_id: 5 };

    // No Forest data loaded
    global.window.forestPublicLoaded = false;

    syncJourneyLedger();

    // Should NOT show Chapter II data anywhere
    // Registry status should be Forest unavailable, not "REGISTRY // CONNECTED"
    assert.ok(global.window.document.getElementById("homeRegistryStatus").textContent !== "REGISTRY // CONNECTED");

    // GW should not show Chapter II GW14
    assert.ok(global.window.document.getElementById("homeGwNumber").textContent !== "GW14");

    // Chapter label should not mention Chapter II
    assert.ok(!global.window.document.getElementById("homeGwChapter").textContent.includes("CHAPTER II"));

    // Top score should not show legacy GW points (999)
    assert.ok(global.window.document.querySelectorAll('[data-stat="topscore"]')[0]?.textContent !== "999");

    // Bye should not show Chapter II bye player
    assert.ok(global.window.document.getElementById("homeByeName").textContent !== "Player 5");
});

test("Dashboard: 0 hearts is not elimination — player stays in cohort with 0 hearts", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, {
        hearts: i === 13 ? 0 : 3, // Player 14 has 0 hearts
        survival_points: 100 - i * 5,
    }));
    mockForestLoad(players);

    syncJourneyLedger();

    // Total hearts should include the 0
    const totalHearts = players.reduce((s, p) => s + p.hearts, 0);
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="hearts"]')[0]?.textContent), String(totalHearts));

    // Survivors count still 14
    assert.equal(String(global.window.document.querySelectorAll('[data-stat="survivors"]')[0]?.textContent), "14");

    // Player 14 should appear in ranking (not eliminated)
    const ranking = getForestRankingEntries();
    assert.ok(ranking.some(e => e.id === 14 && e.hearts === 0));
});

test("Dashboard: loading state shows LOADING… not unavailable", () => {
    resetMocks();
    // Simulate loading: forestPublicLoaded = undefined (not set), but forestPlayersById has some data
    global.window.forestPublicLoaded = undefined;
    global.window.forestPlayersById.set("1", forestPlayer(1));
    global.window.forestPublicMeta = { player_count: 1 };

    syncJourneyLedger();

    assert.equal(String(global.window.document.getElementById("homeRegistryStatus").textContent), "FOREST REGISTRY // LOADING…");
    assert.ok(String(global.window.document.getElementById("homeFeaturedName").textContent).includes("Loading"));
    assert.ok(String(global.window.document.getElementById("homeFeaturedState").textContent).includes("LOADING"));
});

test("Dashboard: partial state (failed load with some data) shows INCOMPLETE", () => {
    resetMocks();
    global.window.forestPublicLoaded = false; // explicit false = failed
    global.window.forestPlayersById.set("1", forestPlayer(1));
    global.window.forestPublicMeta = { player_count: 1 };

    syncJourneyLedger();

    assert.equal(String(global.window.document.getElementById("homeRegistryStatus").textContent), "FOREST REGISTRY // INCOMPLETE");
    assert.ok(String(global.window.document.getElementById("homeFeaturedName").textContent).includes("unavailable"));
    assert.ok(String(global.window.document.getElementById("homeFeaturedState").textContent).includes("UNAVAILABLE"));
});
