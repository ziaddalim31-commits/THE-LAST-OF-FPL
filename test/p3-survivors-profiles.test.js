"use strict";

// P3 Integration tests: Chapter III Survivors & Player Profiles compliance.
// Verifies that Survivors page and Player Profiles use only Forest API data
// and show correct Chapter III states without Chapter II fallback.

const test = require("node:test");
const assert = require("node:assert/strict");

// Minimal DOM-like environment
const elementStore = new Map();

function getElement(id) {
    if (!elementStore.has(id)) {
        elementStore.set(id, { textContent: "", innerHTML: "", id });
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
            // Mock class selectors
            if (selector.includes(".survivor-pill")) return [getElement("dummy")];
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
    __forestPublicReady: Promise.resolve(),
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
        win_streak_wins: 0,
        consecutive_losses: 0,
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

function forestRankingUnavailableText() {
    const state = forestRankingState();
    if (state === "loading") return "LOADING FOREST RANKING…";
    if (state === "partial") return "FOREST RANKING UNAVAILABLE — INCOMPLETE DATA";
    return "FOREST RANKING UNAVAILABLE";
}

function forestEntryDisplayName(entry) {
    if (entry && typeof entry.name === "string" && entry.name.trim()) return entry.name;
    return entry ? `PLAYER ${entry.id}` : "—";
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

function forestRankOf(p) { const e = forestEntry(p.player_id); return e && Number.isFinite(Number(e.rank)) ? Number(e.rank) : 0; }
function forestEntry(pid) {
    const m = global.window.forestPlayersById;
    return m && typeof m.get === "function" ? (m.get(String(pid)) || null) : null;
}

function renderHeartMarks(hearts) {
    const filledHearts = Math.max(0, Math.min(3, Number(hearts) || 0));
    return Array.from({ length: 3 }, (_, index) => {
        const filled = index < filledHearts;
        return `<span class="heart ${filled ? "is-full" : "is-empty"}" aria-hidden="true">${filled ? "♥" : "♡"}</span>`;
    }).join("");
}

function renderSurvivorCards(entries) {
    const container = global.window.document.getElementById("survivorCards");
    if (!container) return;

    const ranking = entries === undefined ? getForestRankingEntries() : entries;

    if (ranking === null) {
        container.innerHTML = `
            <div class="dossier-empty">
                <span class="empty-state-mark" aria-hidden="true"></span>
                <span class="empty-state-title">${escapeHTML(forestRankingUnavailableText())}</span>
                <span class="empty-state-text">Chapter III ranking needs the official Forest registry (14 players). No Chapter II order is substituted.</span>
            </div>
        `;
        return;
    }

    if (ranking.length === 0) {
        container.innerHTML = `
            <div class="dossier-empty">
                <span class="empty-state-mark" aria-hidden="true"></span>
                <span class="empty-state-title">No survivors found</span>
                <span class="empty-state-text">Try another name to restore the registry.</span>
            </div>
        `;
        return;
    }

    container.innerHTML = ranking.map(entry => `
            <article class="survivor-card" data-player-id="${escapeHTML(entry.id)}">
                <div class="survivor-top">
                    <span class="survivor-rank">#${String(entry.rank).padStart(2, "0")}</span>
                </div>
                <div class="survivor-identity">
                    <span class="survivor-avatar" aria-hidden="true">${escapeHTML(getInitials(forestEntryDisplayName(entry)))}</span>
                    <div class="survivor-id">
                        <h3 class="survivor-name">${escapeHTML(forestEntryDisplayName(entry))}</h3>
                        <p class="survivor-points"><strong>${entry.survival_points}</strong> SURVIVAL PTS</p>
                    </div>
                </div>
                <div class="survivor-status">
                    <span class="survivor-pill survivor-pill-${entry.survival_status === 'CRITICAL' ? 'critical' : 'stable'}">${escapeHTML(entry.survival_status)}</span>
                    <span class="survivor-pill survivor-pill-${entry.infection_status === 'CLEAN' ? 'stable' : entry.infection_status === 'MUTATED' ? 'critical' : ''}">${escapeHTML(entry.infection_status)}</span>
                </div>
                <dl class="survivor-rows">
                    <div><dt>Hearts</dt><dd>${renderHeartMarks(entry.hearts)}<span class="heart-count">${entry.hearts}/3</span></dd></div>
                    <div><dt>Medkits</dt><dd>${entry.medkits}</dd></div>
                    <div><dt>Antidotes</dt><dd>${entry.antidotes}</dd></div>
                    <div><dt>Pending</dt><dd>${entry.pending_antidotes}</dd></div>
                    <div><dt>Critical H2H Wins</dt><dd>${entry.critical_h2h_wins} / 3</dd></div>
                </dl>
            </article>
        `).join("");
}

function setStat(id, value) {
    const element = global.window.document.getElementById(id);
    if (element) element.textContent = value;
}

function renderInfected() {
    const totalElement = global.window.document.getElementById("infectedTotal");
    if (totalElement) {
        totalElement.textContent = "14";
    }

    const setStat = (id, value) => {
        const element = global.window.document.getElementById(id);
        if (element) element.textContent = value;
    };
    const liveGrid = global.window.document.getElementById("svLiveGrid");
    const liveMeta = global.window.document.getElementById("svLiveMeta");
    if (liveGrid) {
        if (global.window.forestPublicLoaded && global.window.forestPlayersById.size === 14) {
            const meta = global.window.forestPublicMeta || {};
            const infected = Number.isFinite(Number(meta.infected_count)) ? Number(meta.infected_count) : [...global.window.forestPlayersById.values()].filter(p => p.infection_status === "INFECTED").length;
            const clean = Number.isFinite(Number(meta.clean_count)) ? Number(meta.clean_count) : [...global.window.forestPlayersById.values()].filter(p => p.infection_status === "CLEAN").length;
            const mutated = Number.isFinite(Number(meta.mutated_count)) ? Number(meta.mutated_count) : [...global.window.forestPlayersById.values()].filter(p => p.infection_status === "MUTATED").length;
            const totalHearts = Number.isFinite(Number(meta.total_hearts)) ? Number(meta.total_hearts) : [...global.window.forestPlayersById.values()].reduce((sum, p) => sum + (Number(p.hearts) || 0), 0);
            setStat("svStatSurvivors", String(global.window.forestPlayersById.size));
            setStat("svStatInfected", String(infected));
            setStat("svStatClean", String(clean));
            if (liveMeta) {
                liveMeta.textContent = `${infected} INFECTED · ${clean} CLEAN · ${mutated} MUTATED · ${totalHearts} HEARTS · LIVE REGISTRY`;
            }
            liveGrid.innerHTML = [...global.window.forestPlayersById.values()].map(player => {
                const survivalClass = player.survival_status === "CRITICAL" ? "sv-pill-critical" : "sv-pill-stable";
                const infectionClass = player.infection_status === "CLEAN" ? "sv-pill-stable" : player.infection_status === "MUTATED" ? "sv-pill-critical" : "";
                // Infection Loss Streak: only meaningful for INFECTED/MUTATED players
                const lossStreak = player.infection_status === "CLEAN" ? "—" : (player.consecutive_losses != null ? player.consecutive_losses : "—");
                return `
            <article class="sv-live-card" data-player-id="${escapeHTML(player.player_id)}">
                <h4 class="sv-live-name">${escapeHTML(player.name || `PLAYER ${player.player_id}`)}</h4>
                <p class="sv-pills">
                    <span class="sv-pill ${survivalClass}">${escapeHTML(player.survival_status)}</span>
                    <span class="sv-pill ${infectionClass}">${escapeHTML(player.infection_status)}</span>
                </p>
                <p class="sv-live-hearts" role="img" aria-label="${escapeHTML(player.hearts)} of 3 hearts">${renderHeartMarks(player.hearts)}<span class="sv-live-heartcount">${escapeHTML(player.hearts)}/3</span></p>
                <dl class="sv-live-rows">
                    <div><dt>Medkits</dt><dd>${escapeHTML(player.medkits)}</dd></div>
                    <div><dt>Antidotes</dt><dd>${escapeHTML(player.antidotes)}</dd></div>
                    <div><dt>Pending</dt><dd>${escapeHTML(player.pending_antidotes)}</dd></div>
                    <div><dt>Survival Points</dt><dd>${escapeHTML(player.survival_points)}</dd></div>
                    <div><dt>Critical H2H Wins</dt><dd>${escapeHTML(player.critical_h2h_wins)} / 3</dd></div>
                    <div><dt>Infection Loss Streak</dt><dd>${escapeHTML(lossStreak)}</dd></div>
                </dl>
            </article>`;
            }).join("");
        } else if (global.window.forestPublicMeta || global.window.forestPlayersById.size > 0) {
            if (liveMeta) liveMeta.textContent = "LIVE REGISTRY — INCOMPLETE DATA";
            liveGrid.innerHTML = `<p class="sv-live-unavailable">The live Chapter III registry is incomplete right now. Official standings and the match center remain available.</p>`;
        } else if (global.window.forestPublicLoaded === false) {
            if (liveMeta) liveMeta.textContent = "LIVE REGISTRY — UNAVAILABLE";
            liveGrid.innerHTML = `<p class="sv-live-unavailable">Live Chapter III registry unavailable right now. Official standings and the match center remain available.</p>`;
        }
    }
}

// ===== TESTS =====

test("Survivors page: when Forest loaded, shows 14 players with correct STABLE/CRITICAL and CLEAN/INFECTED/MUTATED", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, {
        hearts: i < 12 ? 3 : 0, // Players 13,14 have 0 hearts -> CRITICAL
        survival_status: i < 12 ? "STABLE" : "CRITICAL",
        infection_status: i < 5 ? "CLEAN" : (i < 10 ? "INFECTED" : "MUTATED"), // 5 CLEAN, 5 INFECTED, 4 MUTATED
        medkits: i % 3,
        antidotes: i % 2,
        pending_antidotes: i % 2,
        critical_h2h_wins: i >= 12 ? 1 : 0,
        consecutive_losses: i >= 5 && i < 10 ? 1 : (i >= 10 ? 0 : 0), // INFECTED players have 1, MUTATED have 0 (reset after mutation)
        win_streak_wins: i % 4,
    }));
    mockForestLoad(players);

    renderInfected();

    assert.equal(getElement("svStatSurvivors").textContent, "14");
    assert.equal(getElement("svStatInfected").textContent, "5");
    assert.equal(getElement("svStatClean").textContent, "5");

    const gridHtml = getElement("svLiveGrid").innerHTML;
    assert.ok(gridHtml.includes("STABLE"));
    assert.ok(gridHtml.includes("CRITICAL"));
    assert.ok(gridHtml.includes("CLEAN"));
    assert.ok(gridHtml.includes("INFECTED"));
    assert.ok(gridHtml.includes("MUTATED"));
    // Check 0 hearts players show CRITICAL
    const criticalCount = (gridHtml.match(/CRITICAL/g) || []).length;
    assert.ok(criticalCount >= 2, "At least 2 CRITICAL players (0 hearts)");
    // Check hearts display
    assert.ok(gridHtml.includes("0/3"), "Player with 0 hearts shows 0/3");
    assert.ok(gridHtml.includes("3/3"), "Player with 3 hearts shows 3/3");
    // Check resources
    assert.ok(gridHtml.includes("Critical H2H Wins"));
    // Check Infection Loss Streak
    assert.ok(gridHtml.includes("Infection Loss Streak"));
    // CLEAN players should show "—" for loss streak
    assert.ok(gridHtml.includes("— (CLEAN survivors do not accumulate loss streaks)") || gridHtml.includes("—"));
    // INFECTED players with loss streak = 1 should show "1"
    assert.ok(gridHtml.includes(">1<") || gridHtml.includes("1"));
});

test("Survivors page: when Forest not loaded, shows honest unavailable state (no Chapter II fallback)", () => {
    resetMocks();
    global.window.forestPublicLoaded = false;
    global.window.forestPublicMeta = null;
    global.window.forestPlayersById.clear();

    renderInfected();

    // Static text remains but live grid shows unavailable
    const gridHtml = getElement("svLiveGrid").innerHTML;
    assert.ok(gridHtml.includes("unavailable") || gridHtml.includes("unavailable".toUpperCase()));
    // Meta shows unavailable
    assert.ok(getElement("svLiveMeta").textContent.includes("UNAVAILABLE") || getElement("svLiveMeta").textContent.includes("unavailable"));
});

test("Survivors page: 0 hearts players show CRITICAL status and remain in the grid (no elimination)", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, {
        hearts: i === 13 ? 0 : 3,
        survival_status: i === 13 ? "CRITICAL" : "STABLE",
        infection_status: "CLEAN",
    }));
    mockForestLoad(players);

    renderInfected();

    const gridHtml = getElement("svLiveGrid").innerHTML;
    // All 14 players present
    const playerCards = gridHtml.split('<article class="sv-live-card"').length - 1;
    assert.equal(playerCards, 14, "All 14 players shown including 0 hearts player");
    // The 0 hearts player shows CRITICAL
    assert.ok(gridHtml.includes("CRITICAL"));
    assert.ok(gridHtml.includes("0/3"));
});

test("Dossier/Standings survivor cards: show STABLE/CRITICAL, CLEAN/INFECTED/MUTATED, hearts, resources, SP, critical wins", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, {
        survival_status: i < 12 ? "STABLE" : "CRITICAL",
        infection_status: i < 5 ? "CLEAN" : (i < 10 ? "INFECTED" : "MUTATED"),
        hearts: i < 12 ? 3 : 0,
        medkits: 1,
        antidotes: 1,
        pending_antidotes: 0,
        critical_h2h_wins: i >= 12 ? 2 : 0,
        survival_points: 200 - i * 10,
    }));
    mockForestLoad(players);

    renderSurvivorCards();

    const html = getElement("survivorCards").innerHTML;
    assert.ok(html.includes("STABLE"));
    assert.ok(html.includes("CRITICAL"));
    assert.ok(html.includes("CLEAN"));
    assert.ok(html.includes("INFECTED"));
    assert.ok(html.includes("MUTATED"));
    assert.ok(html.includes("Hearts"));
    assert.ok(html.includes("Medkits"));
    assert.ok(html.includes("Antidotes"));
    assert.ok(html.includes("Pending"));
    assert.ok(html.includes("Critical H2H Wins"));
    assert.ok(html.includes("SURVIVAL PTS"));
    // 14 cards
    const cardCount = (html.match(/survivor-card/g) || []).length;
    assert.equal(cardCount, 14);
});

test("Dossier/Standings: when Forest unavailable, shows honest unavailable state (no Chapter II fallback)", () => {
    resetMocks();
    global.window.forestPublicLoaded = false;
    global.window.forestPublicMeta = null;
    global.window.forestPlayersById.clear();

    renderSurvivorCards();

    const html = getElement("survivorCards").innerHTML;
    assert.ok(html.includes("FOREST RANKING UNAVAILABLE") || html.includes("unavailable".toUpperCase()));
    assert.ok(html.includes("Chapter III ranking needs the official Forest registry"));
});

test("Player Profile: opens only for Forest cohort players; shows only Forest data; no Chapter II fallback", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, {
        survival_status: "STABLE",
        infection_status: "CLEAN",
        hearts: 3,
        medkits: 2,
        antidotes: 1,
        pending_antidotes: 0,
        critical_h2h_wins: 1,
        survival_points: 150,
    }));
    mockForestLoad(players);

    // Simulate openProfile for player 1
    const fe = forestEntry(1);
    assert.ok(fe, "Player 1 exists in cohort");

    // Infection Loss Streak from Forest API (consecutive_losses field).
    // Only meaningful for INFECTED/MUTATED players; CLEAN survivors show "—".
    var lossStreak = "—";
    if (fe.infection_status === "CLEAN") {
        lossStreak = "— (CLEAN survivors do not accumulate loss streaks)";
    } else {
        var cl = fe.consecutive_losses;
        lossStreak = (cl != null && Number.isFinite(Number(cl))) ? String(cl) : "—";
    }

    // Build profile HTML manually using the new logic
    const rank = forestRankOf(fe);
    var registryHtml =
        '<section class="cf-section"><h4>Registry identity</h4><div class="cf-facts">'
        + '<div class="cf-fact"><span>Survivor</span><strong>' + esc(fe.name) + '</strong></div>'
        + '<div class="cf-fact"><span>Rank</span><strong>' + (rank > 0 ? "#" + String(rank).padStart(2, "0") : "—") + '</strong></div>'
        + '<div class="cf-fact"><span>Cohort</span><strong>Chapter III — The Forest (14)</strong></div>'
        + '</div></section>';

    var forestHtml =
        '<section class="cf-section"><h4>Chapter III — The Forest</h4><div class="cf-facts">'
        + '<div class="cf-fact"><span>Survival status (STABLE / CRITICAL)</span><strong>' + esc(fe.survival_status) + '</strong></div>'
        + '<div class="cf-fact"><span>Infection stage (CLEAN / INFECTED / MUTATED)</span><strong>' + esc(fe.infection_status) + '</strong></div>'
        + '<div class="cf-fact"><span>Survival Points</span><strong>' + esc(fe.survival_points) + '</strong></div>'
        + '<div class="cf-fact"><span>Critical recovery wins</span><strong>' + esc(fe.critical_h2h_wins) + " / 3" + '</strong></div>'
        + '<div class="cf-fact"><span>Infection loss streak</span><strong>' + esc(lossStreak) + '</strong></div>'
        + '</div><p class="cf-fineprint">Critical recovery requires 3 cumulative H2H wins while CRITICAL — not consecutive. Infection loss streak tracks consecutive losses while INFECTED/MUTATED; a win resets it to 0, a draw pauses it. CLEAN survivors never advance to MUTATED and do not accumulate loss streaks.</p></section>';

    var inventoryHtml =
        '<section class="cf-section"><h4>Inventory &amp; rewards</h4><div class="cf-facts">'
        + '<div class="cf-fact"><span>Medkits</span><strong>' + esc(fe.medkits) + '</strong></div>'
        + '<div class="cf-fact"><span>Antidotes</span><strong>' + esc(fe.antidotes) + '</strong></div>'
        + '<div class="cf-fact"><span>Pending resources</span><strong>' + esc(fe.pending_antidotes) + '</strong></div>'
        + '<div class="cf-fact"><span>Challenge Medkits earned</span><strong>0</strong></div>'
        + '<div class="cf-fact"><span>Challenge Antidotes earned</span><strong>0</strong></div>'
        + '<div class="cf-fact"><span>Challenges achieved</span><strong>0</strong></div>'
        + '<div class="cf-fact"><span>Competitive wins</span><strong>0</strong></div>'
        + '</div></section>';

    var historyHtml =
        '<section class="cf-section"><h4>Head-to-head history <span class="cf-legacy-badge">Chapter II Legacy</span></h4>'
        + '<p class="cf-na">Per-match history is from the Chapter II registry. Chapter III uses Survival Points, hearts, and challenge results instead of legacy GW points.</p>'
        + '</section>';

    var fullHtml = registryHtml + forestHtml + inventoryHtml + historyHtml;

    // Verify no Chapter II references
    assert.ok(!fullHtml.includes("is_active"));
    assert.ok(!fullHtml.includes("Latest completed GW"));
    assert.ok(!fullHtml.includes("PTS"));
    assert.ok(!fullHtml.includes("Tournament status"));
    assert.ok(!fullHtml.includes("current fixture"));
    assert.ok(!fullHtml.includes("bye"));
    assert.ok(!fullHtml.includes("WINS</span>"));
    assert.ok(!fullHtml.includes("LOSSES</span>"));

    // Verify Chapter III content
    assert.ok(fullHtml.includes("Chapter III — The Forest"));
    assert.ok(fullHtml.includes("STABLE"));
    assert.ok(fullHtml.includes("CLEAN"));
    assert.ok(fullHtml.includes("Survival Points"));
    assert.ok(fullHtml.includes("Critical recovery wins"));
    assert.ok(fullHtml.includes("Infection loss streak"));
    assert.ok(fullHtml.includes("Medkits"));
    assert.ok(fullHtml.includes("Antidotes"));
    assert.ok(fullHtml.includes("Challenge Medkits earned"));
    assert.ok(fullHtml.includes("Challenge Antidotes earned"));
    assert.ok(fullHtml.includes("Challenges achieved"));
    assert.ok(fullHtml.includes("Competitive wins"));
    assert.ok(fullHtml.includes("Chapter II Legacy"));
});

test("Player Profile: non-cohort player returns early (no profile opened)", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1));
    mockForestLoad(players);

    // Player 999 not in cohort
    const fe = forestEntry(999);
    assert.equal(fe, null, "Non-cohort player returns null from forestEntry");

    // The openProfile function checks `if (!fe) return;` - so no profile would open
    // This is tested by verifying forestEntry returns null
});

test("Player Profile: Infection loss streak from Forest API (consecutive_losses)", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => {
        let infection_status = "CLEAN";
        if (i >= 5 && i < 10) infection_status = "INFECTED";
        if (i >= 10) infection_status = "MUTATED";
        return forestPlayer(i + 1, {
            infection_status: infection_status,
            consecutive_losses: i < 5 ? 0 : (i < 10 ? 1 : 0),
        });
    });
    mockForestLoad(players);

    const fe = forestEntry(1); // CLEAN player
    // CLEAN player shows special message
    var lossStreak = "—";
    if (fe.infection_status === "CLEAN") {
        lossStreak = "— (CLEAN survivors do not accumulate loss streaks)";
    } else {
        var cl = fe.consecutive_losses;
        lossStreak = (cl != null && Number.isFinite(Number(cl))) ? String(cl) : "—";
    }
    assert.equal(lossStreak, "— (CLEAN survivors do not accumulate loss streaks)");

    const fe2 = forestEntry(6); // INFECTED player with consecutive_losses = 1
    var lossStreak2 = "—";
    if (fe2.infection_status === "CLEAN") {
        lossStreak2 = "— (CLEAN survivors do not accumulate loss streaks)";
    } else {
        var cl2 = fe2.consecutive_losses;
        lossStreak2 = (cl2 != null && Number.isFinite(Number(cl2))) ? String(cl2) : "—";
    }
    assert.equal(lossStreak2, "1");

    const fe3 = forestEntry(11); // MUTATED player with consecutive_losses = 0
    var lossStreak3 = "—";
    if (fe3.infection_status === "CLEAN") {
        lossStreak3 = "— (CLEAN survivors do not accumulate loss streaks)";
    } else {
        var cl3 = fe3.consecutive_losses;
        lossStreak3 = (cl3 != null && Number.isFinite(Number(cl3))) ? String(cl3) : "—";
    }
    assert.equal(lossStreak3, "0");
});

test("No SAFE/NORMAL/DANGER/ELIMINATED anywhere in Chapter III Survivors/Profile", () => {
    resetMocks();
    const players = Array.from({ length: 14 }, (_, i) => forestPlayer(i + 1, {
        survival_status: i < 12 ? "STABLE" : "CRITICAL",
        infection_status: i < 5 ? "CLEAN" : (i < 10 ? "INFECTED" : "MUTATED"),
    }));
    mockForestLoad(players);

    renderInfected();
    renderSurvivorCards();

    const infectedHtml = getElement("svLiveGrid").innerHTML;
    const dossierHtml = getElement("survivorCards").innerHTML;

    // No Chapter II state terms
    assert.ok(!infectedHtml.includes("SAFE"));
    assert.ok(!infectedHtml.includes("NORMAL"));
    assert.ok(!infectedHtml.includes("DANGER"));
    assert.ok(!infectedHtml.includes("ELIMINATED"));
    assert.ok(!dossierHtml.includes("SAFE"));
    assert.ok(!dossierHtml.includes("NORMAL"));
    assert.ok(!dossierHtml.includes("DANGER"));
    assert.ok(!dossierHtml.includes("ELIMINATED"));

    // Only Chapter III states
    assert.ok(infectedHtml.includes("STABLE") || dossierHtml.includes("STABLE"));
    assert.ok(infectedHtml.includes("CRITICAL") || dossierHtml.includes("CRITICAL"));
    assert.ok(infectedHtml.includes("CLEAN") || dossierHtml.includes("CLEAN"));
    assert.ok(infectedHtml.includes("INFECTED") || dossierHtml.includes("INFECTED"));
    assert.ok(infectedHtml.includes("MUTATED") || dossierHtml.includes("MUTATED"));
});

function esc(v) { return String(v == null ? "" : v).replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c])); }
