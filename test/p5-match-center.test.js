"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

// Minimal DOM-like environment
const elementStore = new Map();

function getElement(id) {
    if (!elementStore.has(id)) {
        elementStore.set(id, { 
            textContent: "", 
            innerHTML: "", 
            id, 
            classList: { 
                add: () => {}, 
                remove: () => {}, 
                toggle: () => {} 
            }, 
            attributes: new Map(),
            hidden: false,
            removeAttribute: () => {},
            setAttribute: () => {}
        });
    }
    return elementStore.get(id);
}

function resetElementStore() {
    elementStore.clear();
}

// Mock window globals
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
    currentGameweek: { id: 55, gw_number: 15 },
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
        querySelectorAll: (selector) => [],
        querySelector: (selector) => null
    }
};

global.getInitials = global.window.getInitials;
global.escapeHTML = global.window.escapeHTML;

function resetMocks() {
    resetElementStore();
    window.forestPlayersById.clear();
    window.forestPublicLoaded = false;
    window.forestPublicMeta = null;
    window.forestChallenges = [];
    window.forestPublicData = null;
    window.forestOfficialCohortIds = null;
    window.currentGameweek = { id: 55, gw_number: 15 };
    window.currentGameweekBye = null;
    window.currentMatches = [];
    window.matchesLoadedFromDatabase = false;
    window.forestMatchesData = null;
    window.forestMatchesLoaded = false;
}

// ============ Implementation functions (copied from script.js for testing) ============

function clampInt(value, min, max) {
    const n = Number(value);
    if (!Number.isFinite(n)) return min;
    return Math.max(min, Math.min(max, Math.trunc(n)));
}

function nonNegativeInt(value) {
    const n = Number(value);
    return Number.isFinite(n) && n > 0 ? Math.trunc(n) : 0;
}

function formatPoints(points) {
    if (points === null || points === undefined) return { value: "\u2014", pending: true };
    return { value: String(points), pending: false };
}

function playerMarkup(name, playerId, points, isWinner, isDraw, isCompleted) {
    const formattedPoints = formatPoints(points);
    const result = isCompleted ? (isDraw ? "draw" : (isWinner ? "winner" : "loser")) : "";
    const resultClass = result ? `is-${result}` : "";
    const resultTag = isCompleted && isDraw
        ? `<span class="match-result-tag draw">DRAW</span>`
        : (isCompleted && !isDraw && isWinner ? `<span class="match-result-tag winner">WINNER</span>` : (isCompleted && !isDraw ? `<span class="match-result-tag loser">LOSER</span>` : ""));

    return `
        <div class="match-player ${resultClass}" data-player-id="${escapeHTML(playerId)}">
            <span class="match-avatar" aria-hidden="true">${escapeHTML(getInitials(name))}</span>
            <span class="match-name">${escapeHTML(name)}</span>
            ${resultTag}
            <div class="match-vitals">
                <span class="match-points ${formattedPoints.pending ? "is-pending" : ""}">
                    <strong>${escapeHTML(formattedPoints.value)}</strong>
                    <small>PTS</small>
                </span>
            </div>
        </div>
    `;
}

function renderForestMatchCard(match, number = 0) {
    const matchNumber = number
        ? `MATCH ${String(number).padStart(2, "0")}`
        : `MATCH #${escapeHTML(match.match_id)}`;
    const status = String(match.status || "PENDING").trim().toUpperCase();
    const statusClass = status.toLowerCase().replace(/[^a-z0-9]+/g, "-") || "pending";
    const pointsA = match.points_a;
    const pointsB = match.points_b;
    const isCompleted = status === "COMPLETED";
    const isDraw = match.is_draw === true;
    const winnerId = match.winner_id;

    const playerAName = match.player_a_name || `Player ${match.player_a_id}`;
    const playerBName = match.player_b_name || `Player ${match.player_b_id}`;

    const isWinnerA = winnerId && String(match.player_a_id) === winnerId;
    const isWinnerB = winnerId && String(match.player_b_id) === winnerId;

    return `
        <article class="match-card match-card--forest${isDraw ? " match-card--draw" : ""}" data-match-id="${escapeHTML(match.match_id)}" data-match-status="${statusClass}" data-winner-id="${escapeHTML(winnerId || "")}">
            <div class="match-card-head">
                <span class="match-number">${matchNumber}</span>
                <span class="match-card-meta">
                    ${isDraw ? '<span class="match-draw-badge">DRAW</span>' : ""}
                    <span class="match-badge ${statusClass}">${escapeHTML(status)}</span>
                </span>
            </div>
            <div class="match-body">
                ${playerMarkup(playerAName, match.player_a_id, pointsA, isWinnerA, isDraw, isCompleted)}
                <div class="match-vs${isDraw ? " is-draw" : ""}" aria-hidden="true">${isDraw ? "DRAW" : "VS"}</div>
                ${playerMarkup(playerBName, match.player_b_id, pointsB, isWinnerB, isDraw, isCompleted)}
            </div>
        </article>
    `;
}

function findGameweekData(gwNumber, forestMatchesData) {
    if (!forestMatchesData || !Array.isArray(forestMatchesData.gameweeks)) return null;
    return forestMatchesData.gameweeks.find(gw => Number(gw.gw_number) === Number(gwNumber)) || null;
}

function getSelectedMatchCenterGw() {
    const select = getElement("matchCenterGwSelect");
    if (!select) return "current";
    return select.value;
}

function getSelectedHistoryGw() {
    const select = getElement("matchHistoryGwSelect");
    if (!select) return "all";
    return select.value;
}

function renderMatchCenter() {
    if (!window.forestMatchesLoaded || !window.forestMatchesData) {
        renderMatchCenterUnavailable();
        return;
    }

    const selectedGw = getSelectedMatchCenterGw();
    const currentGwNum = window.currentGameweek ? Number(window.currentGameweek.gw_number) : null;
    const targetGwNum = selectedGw === "current" ? currentGwNum : Number(selectedGw);
    const gwData = targetGwNum ? findGameweekData(targetGwNum, window.forestMatchesData) : null;

    const groupA = getElement("groupA-list");
    const groupB = getElement("groupB-list");

    if (!groupA || !groupB) {
        console.warn("Matchup containers not found in index.html.");
        return;
    }

    if (!gwData) {
        const gwLabel = targetGwNum ? `GW${targetGwNum}` : "Current Gameweek";
        if (groupA) groupA.innerHTML = `<div class="group-message">No fixtures are registered for ${escapeHTML(gwLabel)}.</div>`;
        if (groupB) groupB.innerHTML = `<div class="group-message">No bye data for ${escapeHTML(gwLabel)}.</div>`;
        return;
    }

    const gwLabel = `GW${gwData.gw_number}`;
    const gwStatus = gwData.status;
    const matches = gwData.matches || [];
    const totalMatches = matches.length;
    const completedMatches = matches.filter(m => m.status === "COMPLETED").length;
    const liveMatches = matches.filter(m => ["LIVE", "IN_PROGRESS", "IN PROGRESS"].includes(m.status));
    const upcomingMatches = matches.filter(m => !["LIVE", "IN_PROGRESS", "IN PROGRESS", "COMPLETED"].includes(m.status));
    const participantIds = new Set();
    matches.forEach(match => {
        if (match.player_a_id) participantIds.add(String(match.player_a_id));
        if (match.player_b_id) participantIds.add(String(match.player_b_id));
    });

    const isComplete = gwData.is_complete;
    const roundStatus = isComplete ? "COMPLETED" : (liveMatches.length > 0 ? "LIVE" : "UPCOMING");

    const matchNumbers = new Map(matches.map((match, index) => [String(match.match_id), index + 1]));

    if (totalMatches === 0) {
        groupA.innerHTML = `<div class="group-message">No fixtures are registered for ${escapeHTML(gwLabel)}.</div>`;
    } else {
        const matchSections = [
            { key: "live", title: "LIVE MATCHES", matches: liveMatches },
            { key: "upcoming", title: "UPCOMING MATCHES", matches: upcomingMatches },
            { key: "completed", title: "COMPLETED MATCHES", matches: matches.filter(m => m.status === "COMPLETED") }
        ].filter(section => section.matches.length > 0);

        groupA.innerHTML = matchSections.map(section => `
            <section class="match-status-section match-status-section--${section.key}" aria-label="${section.title}">
                <header class="match-status-heading">
                    <h3>${section.title}</h3>
                    <span>${section.matches.length} ${section.matches.length === 1 ? "FIXTURE" : "FIXTURES"}</span>
                </header>
                <div class="match-status-grid">
                    ${section.matches.map(match =>
                        renderForestMatchCard(match, matchNumbers.get(String(match.match_id)))
                    ).join("")}
                </div>
            </section>
        `).join("");
    }

    groupB.innerHTML = `<div class="group-message">Bye information not available for Chapter III matches.</div>`;
    groupA.removeAttribute("aria-busy");
    groupB.removeAttribute("aria-busy");
}

function renderMatchCenterUnavailable() {
    const groupA = getElement("groupA-list");
    const groupB = getElement("groupB-list");
    if (groupA) {
        groupA.innerHTML = `<div class="group-message">Match data is unavailable. Please try again later.</div>`;
        groupA.removeAttribute("aria-busy");
    }
    if (groupB) {
        groupB.innerHTML = `<div class="group-message">Match data is unavailable. Please try again later.</div>`;
        groupB.removeAttribute("aria-busy");
    }
}

function renderMatchHistory() {
    const grid = getElement("matchHistoryGrid");
    if (!grid) return;

    if (!window.forestMatchesLoaded || !window.forestMatchesData) {
        grid.innerHTML = `
            <div class="match-history-loading">
                <span class="loading-spinner" aria-hidden="true"></span>
                <span>Loading match history&hellip;</span>
            </div>
        `;
        return;
    }

    const selectedGw = getSelectedHistoryGw();
    const gameweeks = Array.isArray(window.forestMatchesData.gameweeks) ? window.forestMatchesData.gameweeks : [];
    const filteredGws = selectedGw === "all"
        ? gameweeks.filter(gw => gw.is_complete && gw.completed_match_count > 0)
        : gameweeks.filter(gw => Number(gw.gw_number) === Number(selectedGw) && gw.is_complete && gw.completed_match_count > 0);

    if (filteredGws.length === 0) {
        const label = selectedGw === "all" ? "any completed round" : `GW${selectedGw}`;
        grid.innerHTML = `<div class="match-history-empty">No completed fixtures found for ${escapeHTML(label)}.</div>`;
        return;
    }

    filteredGws.sort((a, b) => Number(b.gw_number) - Number(a.gw_number));

    grid.innerHTML = filteredGws.map(gw => {
        const gwLabel = `GW${gw.gw_number}`;
        const completedMatches = (gw.matches || []).filter(m => m.status === "COMPLETED");
        return `
            <section class="match-history-gw" data-gw="${gw.gw_number}" aria-labelledby="history-gw-${gw.gw_number}-title">
                <header class="match-history-gw-header">
                    <h3 id="history-gw-${gw.gw_number}-title" class="match-history-gw-title">${gwLabel}</h3>
                    <span class="match-history-gw-meta">${completedMatches.length} ${completedMatches.length === 1 ? "completed fixture" : "completed fixtures"}</span>
                </header>
                <div class="match-history-gw-grid">
                    ${completedMatches.map((match, index) => renderForestMatchCard(match, index + 1)).join("")}
                </div>
            </section>
        `;
    }).join("");
}

// ============ Tests ============

test("renderForestMatchCard: renders completed match with winner", () => {
    resetMocks();
    const match = {
        match_id: 1,
        player_a_id: 1,
        player_a_name: "Player 1",
        player_b_id: 2,
        player_b_name: "Player 2",
        status: "COMPLETED",
        points_a: 75,
        points_b: 68,
        winner_id: "1",
        is_draw: false
    };
    const html = renderForestMatchCard(match, 1);
    assert.ok(html.includes("MATCH 01"));
    assert.ok(html.includes("COMPLETED"));
    assert.ok(html.includes("Player 1"));
    assert.ok(html.includes("Player 2"));
    assert.ok(html.includes("75"));
    assert.ok(html.includes("68"));
    assert.ok(html.includes("WINNER"));
    assert.ok(html.includes("is-winner"));
});

test("renderForestMatchCard: renders draw match correctly", () => {
    resetMocks();
    const match = {
        match_id: 2,
        player_a_id: 3,
        player_a_name: "Player 3",
        player_b_id: 4,
        player_b_name: "Player 4",
        status: "COMPLETED",
        points_a: 72,
        points_b: 72,
        winner_id: null,
        is_draw: true
    };
    const html = renderForestMatchCard(match, 2);
    assert.ok(html.includes("MATCH 02"));
    assert.ok(html.includes("DRAW"));
    assert.ok(html.includes("match-card--draw"));
    assert.ok(html.includes("match-draw-badge"));
    const drawCount = (html.match(/is-draw/g) || []).length;
    assert.ok(drawCount >= 2, "Both players should have draw styling");
});

test("renderForestMatchCard: renders pending match correctly", () => {
    resetMocks();
    const match = {
        match_id: 3,
        player_a_id: 5,
        player_a_name: "Player 5",
        player_b_id: 6,
        player_b_name: "Player 6",
        status: "PENDING",
        points_a: null,
        points_b: null,
        winner_id: null,
        is_draw: false
    };
    const html = renderForestMatchCard(match, 3);
    assert.ok(html.includes("MATCH 03"));
    assert.ok(html.includes("PENDING"));
    assert.ok(html.includes("\u2014"));
    assert.ok(!html.includes("WINNER"));
    assert.ok(!html.includes("LOSER"));
});

test("renderForestMatchCard: renders live match correctly", () => {
    resetMocks();
    const match = {
        match_id: 4,
        player_a_id: 7,
        player_a_name: "Player 7",
        player_b_id: 8,
        player_b_name: "Player 8",
        status: "IN_PROGRESS",
        points_a: 45,
        points_b: 38,
        winner_id: null,
        is_draw: false
    };
    const html = renderForestMatchCard(match, 4);
    assert.ok(html.includes("MATCH 04"));
    // Status class normalizes IN_PROGRESS
    assert.ok(html.includes("IN-PROGRESS") || html.includes("IN_PROGRESS"));
    assert.ok(html.includes("45"));
    assert.ok(html.includes("38"));
});

test("renderForestMatchCard: handles missing player names gracefully", () => {
    resetMocks();
    const match = {
        match_id: 99,
        player_a_id: 999,
        player_a_name: null,
        player_b_id: 888,
        player_b_name: null,
        status: "COMPLETED",
        points_a: 70,
        points_b: 65,
        winner_id: "999",
        is_draw: false
    };
    const html = renderForestMatchCard(match, 1);
    assert.ok(html.includes("Player 999") || html.includes("PLAYER 999"), "Should show fallback name for missing player_a");
    assert.ok(html.includes("Player 888") || html.includes("PLAYER 888"), "Should show fallback name for missing player_b");
});

test("Chapter III isolation: no Chapter II status references in match cards", () => {
    resetMocks();
    const match = {
        match_id: 1,
        player_a_id: 1,
        player_a_name: "Player 1",
        player_b_id: 2,
        player_b_name: "Player 2",
        status: "COMPLETED",
        points_a: 75,
        points_b: 68,
        winner_id: "1",
        is_draw: false
    };
    const html = renderForestMatchCard(match, 1);
    assert.ok(!html.includes("SAFE"), "Should not contain SAFE");
    assert.ok(!html.includes("NORMAL"), "Should not contain NORMAL");
    assert.ok(!html.includes("DANGER"), "Should not contain DANGER");
    assert.ok(!html.includes("ELIMINATED"), "Should not contain ELIMINATED");
    assert.ok(!html.includes("hearts"), "Should not show hearts on match cards");
    assert.ok(!html.includes("infection"), "Should not show infection status on match cards");
});

test("findGameweekData: returns correct gameweek data", () => {
    resetMocks();
    const data = {
        gameweeks: [
            { gw_number: 15, matches: [{ match_id: 1 }] },
            { gw_number: 16, matches: [{ match_id: 2 }] }
        ]
    };
    const gw15 = findGameweekData(15, data);
    const gw16 = findGameweekData(16, data);
    const gw99 = findGameweekData(99, data);
    assert.ok(gw15, "Should find GW15");
    assert.equal(gw15.gw_number, 15);
    assert.ok(gw16, "Should find GW16");
    assert.equal(gw16.gw_number, 16);
    assert.equal(gw99, null, "Should return null for non-existent GW");
});

test("renderMatchCenter: shows unavailable state when no data", () => {
    resetMocks();
    window.forestMatchesLoaded = false;
    getElement("groupA-list");
    getElement("groupB-list");
    renderMatchCenter();
    const groupA = getElement("groupA-list");
    assert.ok(groupA.innerHTML.includes("unavailable"), "Should show unavailable message");
});

test("renderMatchCenter: shows no fixtures message for gameweek without matches", () => {
    resetMocks();
    window.forestMatchesLoaded = true;
    window.forestMatchesData = {
        gameweeks: [
            { gw_number: 17, status: "PENDING", matches: [], is_complete: false, has_fixtures: false, match_count: 0, completed_match_count: 0 }
        ]
    };
    getElement("matchCenterGwSelect").value = "17";
    getElement("groupA-list");
    getElement("groupB-list");
    renderMatchCenter();
    const groupA = getElement("groupA-list");
    assert.ok(groupA.innerHTML.includes("No fixtures are registered"), "Should show no fixtures message");
});

test("renderMatchCenter: renders matches for completed gameweek", () => {
    resetMocks();
    window.forestMatchesLoaded = true;
    window.forestMatchesData = {
        gameweeks: [
            {
                gw_number: 15,
                status: "COMPLETED",
                matches: [
                    { match_id: 1, player_a_id: 1, player_a_name: "Player 1", player_b_id: 2, player_b_name: "Player 2", status: "COMPLETED", points_a: 75, points_b: 68, winner_id: "1", is_draw: false, gameweek_number: 15, gameweek_status: "COMPLETED" },
                    { match_id: 2, player_a_id: 3, player_a_name: "Player 3", player_b_id: 4, player_b_name: "Player 4", status: "COMPLETED", points_a: 72, points_b: 72, winner_id: null, is_draw: true, gameweek_number: 15, gameweek_status: "COMPLETED" }
                ],
                is_complete: true,
                has_fixtures: true,
                match_count: 2,
                completed_match_count: 2
            }
        ]
    };
    getElement("matchCenterGwSelect").value = "15";
    getElement("groupA-list");
    getElement("groupB-list");
    renderMatchCenter();
    const groupA = getElement("groupA-list");
    assert.ok(groupA.innerHTML.includes("COMPLETED MATCHES"));
    assert.ok(groupA.innerHTML.includes("Player 1"));
    assert.ok(groupA.innerHTML.includes("Player 2"));
});

test("renderMatchHistory: shows empty state when no completed matches", () => {
    resetMocks();
    window.forestMatchesLoaded = true;
    window.forestMatchesData = {
        gameweeks: [
            { gw_number: 16, status: "PENDING", matches: [], is_complete: false, completed_match_count: 0 }
        ]
    };
    getElement("matchHistoryGwSelect").value = "all";
    getElement("matchHistoryGrid");
    renderMatchHistory();
    const grid = getElement("matchHistoryGrid");
    assert.ok(grid.innerHTML.includes("No completed fixtures found"));
});

test("renderMatchHistory: renders completed gameweeks in descending order", () => {
    resetMocks();
    window.forestMatchesLoaded = true;
    window.forestMatchesData = {
        gameweeks: [
            { gw_number: 15, status: "COMPLETED", matches: [{ match_id: 1, player_a_id: 1, player_a_name: "Player 1", player_b_id: 2, player_b_name: "Player 2", status: "COMPLETED", points_a: 75, points_b: 68, winner_id: "1", is_draw: false, gameweek_number: 15, gameweek_status: "COMPLETED" }], is_complete: true, completed_match_count: 1 },
            { gw_number: 16, status: "COMPLETED", matches: [{ match_id: 2, player_a_id: 3, player_a_name: "Player 3", player_b_id: 4, player_b_name: "Player 4", status: "COMPLETED", points_a: 72, points_b: 71, winner_id: "3", is_draw: false, gameweek_number: 16, gameweek_status: "COMPLETED" }], is_complete: true, completed_match_count: 1 }
        ]
    };
    getElement("matchHistoryGwSelect").value = "all";
    getElement("matchHistoryGrid");
    renderMatchHistory();
    const grid = getElement("matchHistoryGrid");
    const gw16Pos = grid.innerHTML.indexOf("GW16");
    const gw15Pos = grid.innerHTML.indexOf("GW15");
    assert.ok(gw16Pos !== -1 && gw15Pos !== -1, "Both GWs should be present");
    assert.ok(gw16Pos < gw15Pos, "GW16 should appear before GW15 (descending order)");
});

test("renderMatchHistory: filters by selected gameweek", () => {
    resetMocks();
    window.forestMatchesLoaded = true;
    window.forestMatchesData = {
        gameweeks: [
            { gw_number: 15, status: "COMPLETED", matches: [{ match_id: 1, player_a_id: 1, player_a_name: "Player 1", player_b_id: 2, player_b_name: "Player 2", status: "COMPLETED", points_a: 75, points_b: 68, winner_id: "1", is_draw: false, gameweek_number: 15, gameweek_status: "COMPLETED" }], is_complete: true, completed_match_count: 1 },
            { gw_number: 16, status: "COMPLETED", matches: [{ match_id: 2, player_a_id: 3, player_a_name: "Player 3", player_b_id: 4, player_b_name: "Player 4", status: "COMPLETED", points_a: 72, points_b: 71, winner_id: "3", is_draw: false, gameweek_number: 16, gameweek_status: "COMPLETED" }], is_complete: true, completed_match_count: 1 }
        ]
    };
    getElement("matchHistoryGwSelect").value = "15";
    getElement("matchHistoryGrid");
    renderMatchHistory();
    const grid = getElement("matchHistoryGrid");
    assert.ok(grid.innerHTML.includes("GW15"));
    assert.ok(!grid.innerHTML.includes("GW16"), "Should not show GW16 when GW15 is selected");
});

test("API endpoint only accepts GET method", () => {
    const fs = require("fs");
    const path = require("path");
    const apiPath = path.resolve(__dirname, "../api/forest-matches.js");
    const apiContent = fs.readFileSync(apiPath, "utf8");
    assert.ok(apiContent.includes('req.method !== "GET"'), "API should check for GET method");
    assert.ok(apiContent.includes("METHOD_NOT_ALLOWED"), "API should return METHOD_NOT_ALLOWED for non-GET");
});

test("API uses secure environment selection via requireAppEnv", () => {
    const fs = require("fs");
    const path = require("path");
    const apiPath = path.resolve(__dirname, "../api/forest-matches.js");
    const apiContent = fs.readFileSync(apiPath, "utf8");
    assert.ok(apiContent.includes("requireAppEnv"), "API should use requireAppEnv for env selection");
    assert.ok(apiContent.includes("APP_ENV.url"), "API should use APP_ENV.url from requireAppEnv");
    assert.ok(apiContent.includes("APP_ENV.publishableKey"), "Public Forest matches API should use APP_ENV.publishableKey from requireAppEnv");
});

test("API filters to Chapter III gameweeks only (GW15-22)", () => {
    const fs = require("fs");
    const path = require("path");
    const apiPath = path.resolve(__dirname, "../api/forest-matches.js");
    const apiContent = fs.readFileSync(apiPath, "utf8");
    assert.ok(apiContent.includes("CHAPTER III — THE FOREST"), "API should filter by Chapter III");
    assert.ok(apiContent.includes("number < 15") && apiContent.includes("number > 22"), "API should filter GW15-22 in JavaScript after fetching the chapter rows");
});

test("API response does not expose service role keys or admin metadata", () => {
    const fs = require("fs");
    const path = require("path");
    const apiPath = path.resolve(__dirname, "../api/forest-matches.js");
    const apiContent = fs.readFileSync(apiPath, "utf8");
    // Find the LAST return send(res, 200, { which is the main response
    let responseStart = -1;
    let pos = 0;
    while (true) {
        pos = apiContent.indexOf("return send(res, 200, {", pos);
        if (pos === -1) break;
        responseStart = pos;
        pos = pos + 1;
    }
    const responseEnd = apiContent.indexOf("});", responseStart) + 2;
    const responseSection = apiContent.substring(responseStart, responseEnd);
    // Verify the response object structure doesn't include sensitive fields
    assert.ok(responseSection.includes('success: true'), "Response should include success");
    assert.ok(responseSection.includes('chapter_key: CHAPTER_KEY'), "Response should include chapter_key");
    assert.ok(responseSection.includes('gameweeks: gameweekSummaries'), "Response should include gameweeks");
    assert.ok(responseSection.includes('matches: matches') || responseSection.includes('matches,'), "Response should include matches");
    assert.ok(responseSection.includes('meta:'), "Response should include meta");
    // Sensitive fields should NOT be in the response object
    assert.ok(!responseSection.includes('serviceRoleKey'), "Response object should not include serviceRoleKey");
    assert.ok(!responseSection.includes('idempotency'), "Response object should not include idempotency keys");
    assert.ok(!responseSection.includes('actor_user_id'), "Response object should not include actor user IDs");
    assert.ok(!responseSection.includes('actor_label'), "Response object should not include actor labels");
});