/* =========================================================
   THE LAST OF FPL — EMPERORES KINGDOM FANTASY
   Supabase-connected JavaScript
   ========================================================= */

"use strict";

// ---------------------------------------------------------
// LIVE MATCH CENTRE — PHASE 1A (display-only)
// Set LIVE_ENABLED to true once the /api/live proxy is verified.
// ---------------------------------------------------------
const LIVE_ENABLED = true;
const LIVE_REFRESH_MS = 45000;
let liveDeadlineTimer = null;

const liveState = {
    data: null,
    updatedAt: null,
    stale: false,
    error: null,
    timer: null,
    inFlight: false
};

// ---------------------------------------------------------
// 1. RUNTIME STATE
// Every player, gameweek, match and bye value comes from Supabase.
// If a query fails the UI shows an explicit unavailable state; no
// stale roster, fixture list or heart override is substituted.
// ---------------------------------------------------------

const roster = [];

let activeStatusFilter = "ALL";
let activeSearch = "";
let currentMatches = [];
let currentGameweek = null;
let currentGameweekBye = null;
let latestCompletedGameweek = null;
let playersLoadedFromDatabase = false;
let matchesLoadedFromDatabase = false;
let gwPointsLoaded = false;
let gwPointsGameweek = null;
let dataError = null;
const gwPointsByPlayerId = new Map();

const STATUS_ORDER = {
    SAFE: 0,
    NORMAL: 1,
    DANGER: 2,
    ELIMINATED: 3
};

const normalizeStatus = value => {
    const status = String(value || "NORMAL").trim().toUpperCase();

    return ["SAFE", "NORMAL", "DANGER"].includes(status)
        ? status
        : "NORMAL";
};

function escapeHTML(value) {
    return String(value ?? "").replace(/[&<>"']/g, character => ({
        "&": "&amp;",
        "<": "&lt;",
        ">": "&gt;",
        '"': "&quot;",
        "'": "&#39;"
    })[character]);
}

function getPlayerById(id) {
    return roster.find(player => String(player.id) === String(id)) || null;
}

function getPlayerHearts(player) {
    return Math.max(0, Math.min(3, Number(player.hearts) || 0));
}

function isEliminated(player) {
    return getPlayerHearts(player) <= 0;
}

function getDisplayState(player) {
    return isEliminated(player)
        ? "ELIMINATED"
        : normalizeStatus(player.state);
}

function getStateClass(player) {
    return getDisplayState(player).toLowerCase();
}

function isInfectedPlayer(player) {
    return player?.is_infected === true;
}

function getGameweekPoints(player) {
    const points = gwPointsByPlayerId.get(String(player.id));

    return Number.isFinite(points) ? points : null;
}

function formatGameweekPoints(player) {
    const points = getGameweekPoints(player);

    return points === null ? "—" : String(points);
}

function getCurrentGwLabel() {
    return currentGameweek ? `GW${currentGameweek.gw_number}` : "GW";
}

function getPointsGwLabel() {
    return gwPointsGameweek ? `GW${gwPointsGameweek.gw_number}` : "PTS";
}

function getPointsHeaderLabel() {
    return gwPointsGameweek ? `GW${gwPointsGameweek.gw_number} Pts` : "Pts";
}

function setDataError(message) {
    dataError = message || "Tournament registry unavailable.";
    const banner = document.getElementById("dataStatus");

    if (banner) {
        banner.textContent = dataError;
        banner.hidden = false;
    }
}

function clearDataError() {
    dataError = null;
    const banner = document.getElementById("dataStatus");

    if (banner) {
        banner.textContent = "";
        banner.hidden = true;
    }
}

function getInitials(name) {
    const parts = String(name || "")
        .trim()
        .split(/\s+/)
        .filter(Boolean);

    if (parts.length === 0) return "?";
    if (parts.length === 1) return parts[0].slice(0, 2).toUpperCase();

    return (parts[0][0] + parts[parts.length - 1][0]).toUpperCase();
}

function renderHeartMarks(hearts) {
    const filledHearts = Math.max(0, Math.min(3, Number(hearts) || 0));

    return Array.from({ length: 3 }, (_, index) => {
        const filled = index < filledHearts;

        return `<span class="heart ${filled ? "is-full" : "is-empty"}" aria-hidden="true">${filled ? "♥" : "♡"}</span>`;
    }).join("");
}

function getSortedRoster(players = roster) {
    return [...players].sort((a, b) => {
        // 1. Tournament state: SAFE → NORMAL → DANGER → ELIMINATED.
        const stateDifference =
            (STATUS_ORDER[getDisplayState(a)] ?? 4) -
            (STATUS_ORDER[getDisplayState(b)] ?? 4);

        if (stateDifference !== 0) return stateDifference;

        // 2. More remaining hearts rank higher.
        const heartDifference = getPlayerHearts(b) - getPlayerHearts(a);
        if (heartDifference !== 0) return heartDifference;

        // 3. Higher points in the latest completed gameweek rank higher.
        const pointsA = getGameweekPoints(a);
        const pointsB = getGameweekPoints(b);

        if (pointsA === null && pointsB !== null) return 1;
        if (pointsA !== null && pointsB === null) return -1;
        if (pointsA !== null && pointsB !== null && pointsA !== pointsB) {
            return pointsB - pointsA;
        }

        // 4. Stable alphabetical fallback.
        return String(a.name || "").localeCompare(
            String(b.name || ""),
            "en",
            { sensitivity: "base" }
        );
    });
}

function getRankMap() {
    const ranks = new Map();

    getSortedRoster().forEach((player, index) => {
        ranks.set(String(player.id), index + 1);
    });

    return ranks;
}

// Keep the current state accessible for browser-console diagnostics.
function publishDebugState() {
    window.currentMatches = currentMatches;
    window.roster = roster;
    window.playersLoadedFromDatabase = playersLoadedFromDatabase;
    window.matchesLoadedFromDatabase = matchesLoadedFromDatabase;
    window.activeStatusFilter = activeStatusFilter;
    window.activeSearch = activeSearch;
    window.currentGameweek = currentGameweek;
    window.currentGameweekBye = currentGameweekBye;
    window.latestCompletedGameweek = latestCompletedGameweek;
    window.gwPointsLoaded = gwPointsLoaded;
    window.gwPointsGameweek = gwPointsGameweek;
    window.gwPointsByPlayerId = Object.fromEntries(gwPointsByPlayerId);
    window.dataError = dataError;
}

// ---------------------------------------------------------
// 2. LOAD PLAYERS, GAMEWEEKS, MATCHES AND BYES FROM SUPABASE
// ---------------------------------------------------------

async function loadPlayersFromSupabase() {
    const client = window.supabaseClient;

    if (!client) {
        setDataError("Supabase client is unavailable. Player data cannot be loaded.");
        return false;
    }

    const { data, error } = await client
        .from("players")
        .select("id, name, status, hearts, is_infected, is_active")
        .order("name", { ascending: true });

    if (error) {
        console.warn("Could not load players:", error.message);
        setDataError("Could not load players from Supabase. Player values are unavailable.");
        return false;
    }

    const loadedPlayers = (data || []).map(player => ({
        id: player.id,
        name: player.name || "Unknown player",
        state: normalizeStatus(player.status),
        hearts: Math.max(0, Math.min(3, Number(player.hearts) || 0)),
        is_infected: player.is_infected === true,
        is_active: player.is_active === true
    }));

    if (loadedPlayers.length === 0) {
        setDataError("The player registry is empty.");
        return false;
    }

    roster.splice(0, roster.length, ...loadedPlayers);
    playersLoadedFromDatabase = true;
    clearDataError();

    publishDebugState();
    console.log(`Players loaded from Supabase: ${roster.length}`);

    return true;
}

async function loadGameweeksFromSupabase() {
    const client = window.supabaseClient;

    if (!client) {
        setDataError("Supabase client is unavailable. Gameweek data cannot be loaded.");
        return null;
    }

    const { data, error } = await client
        .from("gameweeks")
        .select("id, gw_number, chapter, status")
        .order("gw_number", { ascending: true });

    if (error) {
        console.warn("Could not load gameweeks:", error.message);
        setDataError("Could not load the gameweek registry. Fixtures and points are unavailable.");
        return null;
    }

    return (data || []).map(gameweek => ({
        ...gameweek,
        status: String(gameweek.status || "").toUpperCase()
    }));
}

function pickCurrentGameweek(gameweeks) {
    const list = Array.isArray(gameweeks) ? gameweeks : [];
    const pending = list
        .filter(gameweek => gameweek.status === "PENDING")
        .sort((a, b) => Number(a.gw_number) - Number(b.gw_number));

    if (pending.length) return pending[0];

    const completed = list
        .filter(gameweek => gameweek.status === "COMPLETED")
        .sort((a, b) => Number(b.gw_number) - Number(a.gw_number));

    return completed[0] || null;
}

function pickLatestCompletedGameweek(gameweeks) {
    const completed = (Array.isArray(gameweeks) ? gameweeks : [])
        .filter(gameweek => gameweek.status === "COMPLETED")
        .sort((a, b) => Number(b.gw_number) - Number(a.gw_number));

    return completed[0] || null;
}

async function loadGameweekPoints(gameweek) {
    const client = window.supabaseClient;

    if (!client || !gameweek) return false;

    const { data, error } = await client
        .from("matches")
        .select("id, player_a_id, player_b_id, points_a, points_b, status")
        .eq("gameweek_id", gameweek.id)
        .order("id", { ascending: true });

    if (error) {
        console.warn("Could not load gameweek points:", error.message);
        return false;
    }

    const matches = data || [];
    const allCompleted = matches.length > 0 && matches.every(
        match => String(match.status || "").toUpperCase() === "COMPLETED"
    );

    if (!allCompleted) {
        console.warn("Gameweek points are not final; standings points remain unavailable.", {
            gameweek: gameweek.gw_number,
            matches: matches.length
        });
        return false;
    }

    const scores = new Map();

    matches.forEach(match => {
        [
            [match.player_a_id, match.points_a],
            [match.player_b_id, match.points_b]
        ].forEach(([playerId, points]) => {
            if (
                points === null ||
                points === undefined ||
                points === "" ||
                !Number.isFinite(Number(points))
            ) {
                return;
            }

            scores.set(String(playerId), Number(points));
        });
    });

    gwPointsByPlayerId.clear();
    scores.forEach((points, playerId) => gwPointsByPlayerId.set(playerId, points));
    gwPointsGameweek = gameweek;
    gwPointsLoaded = scores.size > 0;

    publishDebugState();
    console.log(
        `GW${gameweek.gw_number} points loaded for ${scores.size} players from ${matches.length} completed matches.`
    );

    return gwPointsLoaded;
}

async function loadCurrentGameweekMatches() {
    const client = window.supabaseClient;

    if (!client || !currentGameweek) {
        currentMatches = [];
        currentGameweekBye = null;
        matchesLoadedFromDatabase = false;
        return false;
    }

    const gameweekId = currentGameweek.id;

    const [matchesResult, byesResult] = await Promise.all([
        client
            .from("matches")
            .select("id, gameweek_id, player_a_id, player_b_id, points_a, points_b, winner_id, status")
            .eq("gameweek_id", gameweekId)
            .order("id", { ascending: true }),
        client
            .from("gameweek_byes")
            .select("id, gameweek_id, player_id")
            .eq("gameweek_id", gameweekId)
    ]);

    if (matchesResult.error || byesResult.error) {
        console.warn("Could not load current gameweek fixtures.", {
            matches: matchesResult.error?.message || null,
            byes: byesResult.error?.message || null
        });
        setDataError(`Could not load fixtures for GW${currentGameweek.gw_number}.`);
        currentMatches = [];
        currentGameweekBye = null;
        matchesLoadedFromDatabase = false;
        publishDebugState();
        return false;
    }

    currentMatches = (matchesResult.data || []).map(match => ({
        ...match,
        gw_number: currentGameweek.gw_number
    }));

    const bye = (byesResult.data || [])[0] || null;
    currentGameweekBye = bye
        ? {
            ...bye,
            player: getPlayerById(bye.player_id)
        }
        : null;

    matchesLoadedFromDatabase = true;
    publishDebugState();

    console.log(
        `GW${currentGameweek.gw_number}: ${currentMatches.length} matches, ${currentGameweekBye ? 1 : 0} bye.`
    );

    return true;
}

function syncPointsNote() {
    const note = document.getElementById("standingsPointsNote");
    if (!note) return;

    // P1: the note now explains the official Forest ranking, not GW points.
    note.textContent = getForestRankingEntries()
        ? "Official Chapter III ranking: Survival Points descending, then Hearts descending. Equal SP + Hearts share a rank (1, 2, 2, 4). 0 hearts is not elimination."
        : "Forest ranking is loading or unavailable — no Chapter II order is substituted.";
}

// ---------------------------------------------------------
// 3. STANDINGS AND SURVIVOR CARDS
// ---------------------------------------------------------

// P1: Standings render the official Chapter III Forest ranking. `entries`
// is a filtered subset (search / CF filters) of getForestRankingEntries();
// each entry carries its official shared rank, so filtered views never
// renumber. Passing null (or omitting the argument while Forest data is
// not loaded) renders an honest loading/unavailable state — never a
// Chapter II order.
function renderStandings(entries) {
    const container = document.getElementById("standingsTable");
    if (!container) return;

    const ranking = entries === undefined ? getForestRankingEntries() : entries;

    if (ranking === null) {
        container.innerHTML = `
            <tr class="table-empty">
                <td colspan="3">
                    <div class="empty-state">
                        <span class="empty-state-mark" aria-hidden="true"></span>
                        <span class="empty-state-title">${escapeHTML(forestRankingUnavailableText())}</span>
                        <span class="empty-state-text">Chapter III ranking needs the official Forest registry (14 players). No Chapter II order is substituted.</span>
                    </div>
                </td>
            </tr>
        `;
        return;
    }

    if (ranking.length === 0) {
        container.innerHTML = `
            <tr class="table-empty">
                <td colspan="3">
                    <div class="empty-state">
                        <span class="empty-state-mark" aria-hidden="true"></span>
                        <span class="empty-state-title">No survivors found</span>
                        <span class="empty-state-text">Clear the search to restore the registry.</span>
                    </div>
                </td>
            </tr>
        `;
        return;
    }

    container.innerHTML = ranking.map(entry => `
            <tr data-player-id="${escapeHTML(entry.id)}">
                <td class="cell-rank" data-label="Rank">${String(entry.rank).padStart(2, "0")}</td>
                <td class="cell-player" data-label="Participant">
                    <strong class="player-name">${escapeHTML(forestEntryDisplayName(entry))}</strong>
                </td>
                <td class="cell-points" data-label="Survival Points">
                    <strong>${entry.survival_points}</strong>
                    <span class="unit">SP</span>
                </td>
            </tr>
        `).join("");
}

function renderSurvivorCards(entries) {
    const container = document.getElementById("survivorCards");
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

// P25 (Chapter III): live public Forest registry via the read-only
// /api/forest-public endpoint (server-side service role; the browser never
// queries Forest tables directly and never falls back to Chapter II fields).
// On failure the UI keeps its honest "not published" placeholders.
const forestPlayersById = new Map();
let forestPublicLoaded = false;
let forestPublicMeta = null;
let forestChallenges = [];
// P1: official cohort identity — the exact 14 player_ids from the
// chapter_player_state table under CHAPTER_III_FOREST, captured once
// when /api/forest-public returns initialized===true. Used to validate
// that any subsequent ranking computation operates on the exact same cohort.
let forestOfficialCohortIds = null;
window.forestPlayersById = forestPlayersById;

function getForestEntry(playerId) {
    return forestPlayersById.get(String(playerId)) || null;
}

async function loadForestPublic() {
    try {
        const response = await fetch("/api/forest-public", { headers: { "Accept": "application/json" } });
        if (!response.ok) throw new Error(`FOREST_PUBLIC_HTTP_${response.status}`);
        const data = await response.json();
        if (!data || !Array.isArray(data.players)) throw new Error("FOREST_PUBLIC_INVALID_RESPONSE");

        forestPlayersById.clear();
        const cohortIds = new Set();
        data.players.forEach(player => {
            if (player && Number.isFinite(Number(player.player_id))) {
                const pid = String(player.player_id);
                forestPlayersById.set(pid, player);
                cohortIds.add(pid);
            }
        });
        forestPublicMeta = data.meta && typeof data.meta === "object" ? data.meta : null;
        forestChallenges = Array.isArray(data.challenges) ? data.challenges : [];
        // Only a complete, initialized 14-player cohort counts as loaded.
        // Capture the official cohort identity on first successful load.
        const isInitialized = data.initialized === true && forestPlayersById.size === 14;
        forestPublicLoaded = isInitialized;
        if (isInitialized && forestOfficialCohortIds === null) {
            forestOfficialCohortIds = cohortIds;
        }
    } catch (error) {
        console.error("Public Forest registry unavailable:", error);
        forestPlayersById.clear();
        forestPublicMeta = null;
        forestChallenges = [];
        forestPublicLoaded = false;
    }
    window.forestPublicData = forestPublicLoaded
        ? { players: [...forestPlayersById.values()], challenges: forestChallenges, meta: forestPublicMeta }
        : null;
    window.forestPublicLoaded = forestPublicLoaded;
    // P26: notify inline layers (THE FOREST PRESS) that the public Forest
    // load has settled, so they can bind loading/error/partial/live states
    // without polling. Listeners must not throw into the loader.
    try {
        window.dispatchEvent(new CustomEvent("forest-public-settled", { detail: { loaded: forestPublicLoaded } }));
    } catch (dispatchError) {
        console.error("Forest public settled dispatch failed:", dispatchError);
    }
    return forestPublicLoaded;
}

// ---------------------------------------------------------
// 8B. FOREST MATCHES — Public read-only match center & history
// Loads all GW15-22 matches from /api/forest-matches
// ---------------------------------------------------------

let forestMatchesData = null;
let forestMatchesLoaded = false;

async function loadForestMatches() {
    try {
        const response = await fetch("/api/forest-matches", { headers: { "Accept": "application/json" } });
        if (!response.ok) throw new Error(`FOREST_MATCHES_HTTP_${response.status}`);
        const data = await response.json();
        if (!data || !Array.isArray(data.gameweeks)) throw new Error("FOREST_MATCHES_INVALID_RESPONSE");

        forestMatchesData = data;
        forestMatchesLoaded = true;
    } catch (error) {
        console.error("Public Forest matches unavailable:", error);
        forestMatchesData = null;
        forestMatchesLoaded = false;
    }
    return forestMatchesLoaded;
}

function getForestMatchData() {
    return forestMatchesLoaded ? forestMatchesData : null;
}

function getCurrentGwNumber() {
    return currentGameweek ? Number(currentGameweek.gw_number) : null;
}

// Match Center is scoped to THE FOREST API payload, not the legacy global
// gameweek registry (which can contain other chapters). Always resolve
// "Current Gameweek" to the earliest pending Forest round; only fall back
// to the latest completed Forest round when no pending round remains.
function getCurrentForestMatchGameweek() {
    const gameweeks = Array.isArray(forestMatchesData?.gameweeks)
        ? forestMatchesData.gameweeks
        : [];

    const pending = gameweeks
        .filter(gameweek => String(gameweek.status || "").toUpperCase() === "PENDING")
        .sort((a, b) => Number(a.gw_number) - Number(b.gw_number));

    if (pending.length) return pending[0];

    const completed = gameweeks
        .filter(gameweek => ["COMPLETED", "FINISHED"].includes(String(gameweek.status || "").toUpperCase()))
        .sort((a, b) => Number(b.gw_number) - Number(a.gw_number));

    return completed[0] || null;
}

function getSelectedMatchCenterGw() {
    const select = document.getElementById("matchCenterGwSelect");
    if (!select) return "current";
    return select.value;
}

function getSelectedHistoryGw() {
    const select = document.getElementById("matchHistoryGwSelect");
    if (!select) return "all";
    return select.value;
}

function findGameweekData(gwNumber) {
    if (!forestMatchesData || !Array.isArray(forestMatchesData.gameweeks)) return null;
    return forestMatchesData.gameweeks.find(gw => Number(gw.gw_number) === Number(gwNumber)) || null;
}

function renderMatchCenter() {
    if (!forestMatchesLoaded || !forestMatchesData) {
        renderMatchCenterUnavailable();
        return;
    }

    let selectedGw = getSelectedMatchCenterGw();
    const currentForestGameweek = getCurrentForestMatchGameweek();
    const currentGwNum = currentForestGameweek ? Number(currentForestGameweek.gw_number) : null;
    const gameweekSelect = document.getElementById("matchCenterGwSelect");

    // Future Forest rounds stay unavailable until the preceding round is
    // completed. This prevents pre-generated/stale fixtures from appearing
    // selectable as upcoming official matchups.
    if (gameweekSelect && currentGwNum) {
        Array.from(gameweekSelect.options).forEach(option => {
            const optionGw = Number(option.value);
            if (Number.isInteger(optionGw)) {
                option.disabled = optionGw > currentGwNum;
            }
        });

        if (selectedGw !== "current" && Number(selectedGw) > currentGwNum) {
            gameweekSelect.value = "current";
            selectedGw = "current";
        }
    }

    const targetGwNum = selectedGw === "current" ? currentGwNum : Number(selectedGw);
    const gwData = selectedGw === "current"
        ? currentForestGameweek
        : (targetGwNum ? findGameweekData(targetGwNum) : null);

    const kicker = document.getElementById("matchupsKicker");
    const title = document.getElementById("matchupsTitle");
    const summary = document.getElementById("matchupSummary");
    const phaseElement = document.getElementById("matchupsHeroStatus");
    const fixturesCount = document.getElementById("matchupsHeroFixtures");
    const playersCount = document.getElementById("matchupsHeroPlayers");
    const byeCount = document.getElementById("matchupsHeroBye");
    const groupA = document.getElementById("groupA-list");
    const groupB = document.getElementById("groupB-list");
    const headingA = groupA?.parentElement?.querySelector(".grp-header");
    const headingB = groupB?.parentElement?.querySelector(".grp-header");
    const selectorNote = document.getElementById("gwSelectorNote");

    if (!groupA || !groupB) {
        console.warn("Matchup containers not found in index.html.");
        return;
    }

    // Update GW selector note
    if (selectorNote) {
        if (selectedGw === "current" && currentGwNum) {
            selectorNote.textContent = `Showing current gameweek (GW${currentGwNum})`;
        } else if (targetGwNum) {
            selectorNote.textContent = `Showing GW${targetGwNum} (historical)`;
        } else {
            selectorNote.textContent = "";
        }
    }

    if (!gwData) {
        // No data for this gameweek
        const gwLabel = targetGwNum ? `GW${targetGwNum}` : "Current Gameweek";
        if (kicker) kicker.textContent = `${gwLabel} // No Data`;
        if (title) title.textContent = "MATCH CENTER";
        if (summary) summary.textContent = `No fixture data available for ${gwLabel}.`;
        if (phaseElement) {
            phaseElement.textContent = "UNAVAILABLE";
            phaseElement.classList.remove("phase-unavailable", "phase-upcoming", "phase-live", "phase-completed");
            phaseElement.classList.add("phase-unavailable");
        }
        if (fixturesCount) fixturesCount.textContent = "\u2014";
        if (playersCount) playersCount.textContent = "\u2014";
        if (byeCount) byeCount.textContent = "\u2014";

        if (headingA) {
            headingA.innerHTML = `
                <span class="grp-title">
                    <span class="grp-chip safe">${escapeHTML(gwLabel)}</span>
                    <span class="grp-vs">//</span>
                    <span class="grp-chip danger">MATCHES</span>
                </span>
                <span class="grp-count">0 MATCHES</span>
            `;
        }
        if (headingB) {
            headingB.innerHTML = `
                <span class="grp-title">
                    <span class="grp-chip normal">BYE</span>
                    <span class="grp-vs">//</span>
                    <span class="grp-chip normal">NO MATCH</span>
                </span>
                <span class="grp-count">0 SURVIVORS</span>
            `;
        }
        groupA.innerHTML = `<div class="group-message">No fixtures are registered for ${escapeHTML(gwLabel)}.</div>`;
        groupB.innerHTML = `<div class="group-message">No bye data for ${escapeHTML(gwLabel)}.</div>`;
        renderLiveStanding(null);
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

    // Update hero section
    if (kicker) kicker.textContent = `${gwLabel} // ${roundStatus}`;
    if (title) title.textContent = "MATCH CENTER";
    if (summary) {
        const fixtureText = `${totalMatches} ${totalMatches === 1 ? "fixture" : "fixtures"}`;
        const playerText = `${participantIds.size} ${participantIds.size === 1 ? "player" : "players"}`;
        const byeMatch = matches.find(m => m.player_a_name === null && m.player_b_name === null); // No bye in this structure
        summary.textContent = `${gwLabel}: ${fixtureText} \u2022 ${playerText}`;
    }
    if (phaseElement) {
        phaseElement.textContent = roundStatus;
        phaseElement.classList.remove("phase-unavailable", "phase-upcoming", "phase-live", "phase-completed");
        phaseElement.classList.add(`phase-${roundStatus.toLowerCase()}`);
    }
    if (fixturesCount) fixturesCount.textContent = String(totalMatches);
    if (playersCount) playersCount.textContent = String(participantIds.size);
    if (byeCount) byeCount.textContent = "\u2014"; // Byes not tracked in this endpoint

    // Update headings
    if (headingA) {
        headingA.innerHTML = `
            <span class="grp-title">
                <span class="grp-chip safe">${escapeHTML(gwLabel)}</span>
                <span class="grp-vs">//</span>
                <span class="grp-chip danger">MATCHES</span>
            </span>
            <span class="grp-count" data-match-count>${totalMatches} ${totalMatches === 1 ? "MATCH" : "MATCHES"}</span>
        `;
        headingA.setAttribute("aria-label", `${gwLabel} matches \u2014 ${totalMatches} ${totalMatches === 1 ? "match" : "matches"}`);
    }
    if (headingB) {
        headingB.innerHTML = `
            <span class="grp-title">
                <span class="grp-chip normal">BYE</span>
                <span class="grp-vs">//</span>
                <span class="grp-chip normal">NO MATCH</span>
            </span>
            <span class="grp-count">0 SURVIVORS</span>
        `;
    }

    // Render matches
    const matchNumbers = new Map(matches.map((match, index) => [String(match.match_id), index + 1]));

    const projectionDemo = window.TLFForestProjectedFixtures &&
        typeof window.TLFForestProjectedFixtures.isProjectionDemoEnabled === "function" &&
        window.TLFForestProjectedFixtures.isProjectionDemoEnabled(window.location);
    const canProject = selectedGw === "current" &&
        String(gwStatus || "").toUpperCase() === "PENDING" &&
        forestPublicLoaded && forestPlayersById.size === 14 &&
        window.TLFForestProjectedFixtures &&
        typeof window.TLFForestProjectedFixtures.projectForestMatchups === "function";

    if (totalMatches === 0) {
        const projection = canProject
            ? window.TLFForestProjectedFixtures.projectForestMatchups(
                Array.from(forestPlayersById.values()),
                forestMatchesData.gameweeks,
                Number(gwData.gw_number)
              )
            : null;

        if (projection && projection.status === "PROJECTED") {
            if (kicker) kicker.textContent = `${gwLabel} // PROJECTED OPPONENTS`;
            if (summary) summary.textContent = "7 projected matchups • 14 survivors • not official yet";
            if (phaseElement) {
                phaseElement.textContent = "PROJECTED";
                phaseElement.classList.remove("phase-unavailable", "phase-live", "phase-completed");
                phaseElement.classList.add("phase-upcoming");
            }
            if (fixturesCount) fixturesCount.textContent = "7*";
            if (playersCount) playersCount.textContent = "14";
            if (headingA) {
                headingA.innerHTML = `
                    <span class="grp-title">
                        <span class="grp-chip safe">${escapeHTML(gwLabel)}</span>
                        <span class="grp-vs">//</span>
                        <span class="grp-chip danger">PROJECTED MATCHES</span>
                    </span>
                    <span class="grp-count">7 PROJECTED</span>
                `;
                headingA.setAttribute("aria-label", `${gwLabel} projected matchups — not official`);
            }
            groupA.innerHTML = `
                <aside class="forest-projection-notice" role="note">
                    <strong>PROJECTED OPPONENTS — NOT OFFICIAL</strong>
                    <span>Based on current Survival Points and completed H2H points. The official draw may differ if a ranking tie-break is needed or if multiple pairings have the same repeat count.</span>
                </aside>
                <div class="match-status-grid forest-projection-grid">
                    ${projection.matches.map((match, index) => renderForestMatchCard(match, index + 1)).join("")}
                </div>
            `;
        } else if (projection && projection.reason === "BOUNDARY_TIE_REQUIRES_OFFICIAL_TIEBREAK") {
            groupA.innerHTML = `<div class="group-message">The TOP 7 / BOTTOM 7 boundary is tied. Official tie-break data is needed before a reliable opponent projection can be shown.</div>`;
        } else {
            groupA.innerHTML = `<div class="group-message">No fixtures are registered for ${escapeHTML(gwLabel)} yet.</div>`;
        }
    } else {
        let projectionDemoMarkup = "";
        if (projectionDemo && canProject) {
            const projection = window.TLFForestProjectedFixtures.projectForestMatchups(
                Array.from(forestPlayersById.values()),
                forestMatchesData.gameweeks,
                Number(gwData.gw_number)
            );
            if (projection.status === "PROJECTED") {
                projectionDemoMarkup = `
                    <section class="forest-projection-demo" aria-label="Preview projected opponents">
                        <aside class="forest-projection-notice" role="note">
                            <strong>PREVIEW SIMULATION — NOT OFFICIAL</strong>
                            <span>This QA-only panel is shown by an explicit Preview URL flag. The official TEST fixtures below remain unchanged.</span>
                        </aside>
                        <div class="match-status-grid forest-projection-grid">
                            ${projection.matches.map((match, index) => renderForestMatchCard(match, index + 1)).join("")}
                        </div>
                    </section>
                `;
            } else {
                projectionDemoMarkup = `
                    <aside class="forest-projection-notice" role="note">
                        <strong>PREVIEW SIMULATION UNAVAILABLE</strong>
                        <span>${escapeHTML(projection.reason || "Official tie-break data is required.")}</span>
                    </aside>
                `;
            }
        }
        const matchSections = [
            { key: "live", title: "LIVE MATCHES", matches: liveMatches },
            { key: "upcoming", title: "UPCOMING MATCHES", matches: upcomingMatches },
            { key: "completed", title: "COMPLETED MATCHES", matches: matches.filter(m => m.status === "COMPLETED") }
        ].filter(section => section.matches.length > 0);

        groupA.innerHTML = projectionDemoMarkup + matchSections.map(section => `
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
    renderLiveStanding(gwData);
}

function renderMatchCenterUnavailable() {
    const groupA = document.getElementById("groupA-list");
    const groupB = document.getElementById("groupB-list");
    if (groupA) {
        groupA.innerHTML = `<div class="group-message">Match data is unavailable. Please try again later.</div>`;
        groupA.removeAttribute("aria-busy");
    }
    if (groupB) {
        groupB.innerHTML = `<div class="group-message">Match data is unavailable. Please try again later.</div>`;
        groupB.removeAttribute("aria-busy");
    }
    renderLiveStanding(null);
}

function renderForestMatchCard(match, number = 0) {
    const matchNumber = number
        ? `MATCH ${String(number).padStart(2, "0")}`
        : `MATCH #${escapeHTML(match.match_id)}`;
    const status = String(match.status || "PENDING").trim().toUpperCase();
    const statusClass = status.toLowerCase().replace(/[^a-z0-9]+/g, "-") || "pending";
    const pointsA = match.points_a;
    const pointsB = match.points_b;
    const bothScored = pointsA !== null && pointsB !== null;
    const isCompleted = status === "COMPLETED";
    const isDraw = match.is_draw === true;
    const winnerId = match.winner_id;

    const playerAName = match.player_a_name || `Player ${match.player_a_id}`;
    const playerBName = match.player_b_name || `Player ${match.player_b_id}`;

    function formatPoints(points) {
        if (points === null || points === undefined) return { value: "\u2014", pending: true };
        return { value: String(points), pending: false };
    }

    function playerMarkup(name, playerId, points, isWinner, isDraw) {
        const formattedPoints = formatPoints(points);
        const result = isCompleted && !isDraw && isWinner ? "winner" : (isCompleted && isDraw ? "draw" : "");
        const resultClass = result ? `is-${result}` : "";
        const resultTag = isCompleted && !isDraw
            ? (isWinner ? `<span class="match-result-tag winner">WINNER</span>` : `<span class="match-result-tag loser">LOSER</span>`)
            : (isDraw ? `<span class="match-result-tag draw">DRAW</span>` : "");
        const rosterPlayer = getPlayerById(playerId);
        const playerName = rosterPlayer?.name || name || `Player ${playerId}`;
        const playerTrigger = rosterPlayer
            ? `<button type="button" class="match-name match-name-trigger" title="View FPL lineup for ${escapeHTML(playerName)}" aria-haspopup="dialog" data-lineup-player="${escapeHTML(rosterPlayer.id)}">${escapeHTML(playerName)}</button>`
            : `<span class="match-name">${escapeHTML(playerName)}</span>`;

        return `
            <div class="match-player ${resultClass}" data-player-id="${escapeHTML(playerId)}">
                <span class="match-avatar" aria-hidden="true">${escapeHTML(getInitials(playerName))}</span>
                ${playerTrigger}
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
                ${playerMarkup(playerAName, match.player_a_id, pointsA, isWinnerA, isDraw)}
                <div class="match-vs${isDraw ? " is-draw" : ""}" aria-hidden="true">${isDraw ? "DRAW" : "VS"}</div>
                ${playerMarkup(playerBName, match.player_b_id, pointsB, isWinnerB, isDraw)}
            </div>
        </article>
    `;
}

function renderMatchHistory() {
    const grid = document.getElementById("matchHistoryGrid");
    if (!grid) return;

    if (!forestMatchesLoaded || !forestMatchesData) {
        grid.innerHTML = `
            <div class="match-history-loading">
                <span class="loading-spinner" aria-hidden="true"></span>
                <span>Loading match history&hellip;</span>
            </div>
        `;
        return;
    }

    const selectedGw = getSelectedHistoryGw();
    const gameweeks = Array.isArray(forestMatchesData.gameweeks) ? forestMatchesData.gameweeks : [];
    const filteredGws = selectedGw === "all"
        ? gameweeks.filter(gw => gw.is_complete && gw.completed_match_count > 0)
        : gameweeks.filter(gw => Number(gw.gw_number) === Number(selectedGw) && gw.is_complete && gw.completed_match_count > 0);

    if (filteredGws.length === 0) {
        const label = selectedGw === "all" ? "any completed round" : `GW${selectedGw}`;
        grid.innerHTML = `<div class="match-history-empty">No completed fixtures found for ${escapeHTML(label)}.</div>`;
        return;
    }

    // Sort by gameweek descending (latest first)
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

// Bind event listeners for match center selectors
function bindMatchCenterSelectors() {
    const matchCenterSelect = document.getElementById("matchCenterGwSelect");
    if (matchCenterSelect) {
        matchCenterSelect.addEventListener("change", () => {
            renderMatchCenter();
        });
    }

    const historySelect = document.getElementById("matchHistoryGwSelect");
    if (historySelect) {
        historySelect.addEventListener("change", () => {
            renderMatchHistory();
        });
    }
}

// P1 (Chapter III): official public Forest ranking. Source of truth is the
// trusted /api/forest-public cohort (forestPlayersById, exactly 14 when
// forestPublicLoaded) ranked by forest-ranking.js (Survival Points desc,
// then Hearts desc, shared rank on equal SP+Hearts). No Chapter II status /
// hearts / FPL-points order is ever substituted: when the Forest data is
// loading or incomplete this returns null and rankings show an honest
// loading/unavailable state. getSortedRoster/getRankMap above remain the
// legacy registry order for historical/community layers only (e.g. Press)
// and are no longer used by Standings, Dossier, Podium, or Featured.
function getForestRankingEntries() {
    if (!forestPublicLoaded || forestPlayersById.size !== 14) return null;
    // Cohort identity validation: the current player IDs must exactly match
    // the official 14 IDs captured from chapter_player_state on first load.
    if (forestOfficialCohortIds === null) return null;
    const currentIds = new Set(forestPlayersById.keys());
    if (currentIds.size !== forestOfficialCohortIds.size) return null;
    for (const id of currentIds) {
        if (!forestOfficialCohortIds.has(id)) return null;
    }
    const api = window.TLFForestRanking;
    if (!api || typeof api.computeForestRanking !== "function") return null;
    return api.computeForestRanking([...forestPlayersById.values()]);
}

function forestRankingState() {
    if (forestPublicLoaded) return "loaded";
    if (window.forestPublicLoaded === false) {
        return forestPlayersById.size > 0 || forestPublicMeta ? "partial" : "unavailable";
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
    const rosterPlayer = entry ? getPlayerById(entry.id) : null;
    if (rosterPlayer && rosterPlayer.name) return rosterPlayer.name;
    return entry ? `PLAYER ${entry.id}` : "—";
}

// P9 (Chapter III): the SURVIVAL page is static official tournament
// structure, not per-player case files. This hook is preserved so the
// existing init call and element guards keep working unchanged.
function renderInfected() {
    const totalElement = document.getElementById("infectedTotal");
    if (totalElement) {
        totalElement.textContent = "14";
    }

    const sectorCount = document.getElementById("sectorInfected");
    if (sectorCount) sectorCount.textContent = "14";

    const registryCount = document.getElementById("infectedRegistry");
    if (registryCount) {
        registryCount.textContent = "Chapter III // GW15\u2013GW22";
    }

    const caseRange = document.getElementById("infectedCaseRange");
    if (caseRange) {
        caseRange.textContent = "SURVIVAL // THE FOREST";
    }
    // The survival cards inside #infectedDossier are static Chapter III
    // facts rendered in markup. Live per-player STABLE / CRITICAL status,
    // hearts and resources now come from /api/forest-public (P25) when the
    // initialized 14-player cohort loads; on failure the live panel keeps
    // its unavailable message and nothing is derived from roster data
    // (and never from players.is_infected).
    const setStat = (id, value) => {
        const element = document.getElementById(id);
        if (element) element.textContent = value;
    };
    const liveGrid = document.getElementById("svLiveGrid");
    const liveMeta = document.getElementById("svLiveMeta");
    if (liveGrid) {
        if (forestPublicLoaded && forestPlayersById.size === 14) {
            const meta = forestPublicMeta || {};
            const infected = Number.isFinite(Number(meta.infected_count)) ? Number(meta.infected_count) : [...forestPlayersById.values()].filter(p => p.infection_status === "INFECTED").length;
            const clean = Number.isFinite(Number(meta.clean_count)) ? Number(meta.clean_count) : [...forestPlayersById.values()].filter(p => p.infection_status === "CLEAN").length;
            const mutated = Number.isFinite(Number(meta.mutated_count)) ? Number(meta.mutated_count) : [...forestPlayersById.values()].filter(p => p.infection_status === "MUTATED").length;
            const totalHearts = Number.isFinite(Number(meta.total_hearts)) ? Number(meta.total_hearts) : [...forestPlayersById.values()].reduce((sum, p) => sum + (Number(p.hearts) || 0), 0);
            setStat("svStatSurvivors", String(forestPlayersById.size));
            setStat("svStatInfected", String(infected));
            setStat("svStatClean", String(clean));
            if (liveMeta) {
                liveMeta.textContent = `${infected} INFECTED · ${clean} CLEAN · ${mutated} MUTATED · ${totalHearts} HEARTS · LIVE REGISTRY`;
            }
            liveGrid.innerHTML = [...forestPlayersById.values()].map(player => {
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
        } else if (forestPublicMeta || forestPlayersById.size > 0) {
            // Partial data is never presented as the complete cohort.
            if (liveMeta) liveMeta.textContent = "LIVE REGISTRY — INCOMPLETE DATA";
            liveGrid.innerHTML = `<p class="sv-live-unavailable">The live Chapter III registry is incomplete right now. Official standings and the match center remain available.</p>`;
        } else if (window.forestPublicLoaded === false) {
            // P26: settled failure replaces the static loading placeholder
            // with an honest unavailable message (no Chapter II fallback).
            if (liveMeta) liveMeta.textContent = "LIVE REGISTRY — UNAVAILABLE";
            liveGrid.innerHTML = `<p class="sv-live-unavailable">Live Chapter III registry unavailable right now. Official standings and the match center remain available.</p>`;
        }
        // Otherwise (still loading): the static loading message in markup
        // stays as-is; no values are invented.
    }
}

function syncSearchClear() {
    const searchInput = document.getElementById("playerSearch");
    const clearButton = document.getElementById("searchClear");

    if (!searchInput || !clearButton) return;

    clearButton.hidden = searchInput.value.length === 0;
}

// P1: the podium is the top of the official Chapter III Forest ranking
// (shared ranks: tied players share both the rank number and its place
// label). Independent from search. No Chapter II fallback when the Forest
// registry is loading/incomplete.
function renderLeaderboardPodium() {
    const container = document.getElementById("leaderboard-podium");
    if (!container) return;

    const ranking = getForestRankingEntries();

    if (ranking === null) {
        container.innerHTML = `
            <div class="podium-empty" role="status">
                <span class="podium-empty-title">${escapeHTML(forestRankingUnavailableText())}</span>
                <span class="podium-empty-text">The official Chapter III Forest registry (14 players) is not available right now.</span>
            </div>
        `;
        return;
    }

    const places = { 1: "FIRST", 2: "SECOND", 3: "THIRD" };

    container.innerHTML = ranking.slice(0, 3).map((entry, index) => `
            <article class="podium-card podium-place-${index + 1}" data-player-id="${escapeHTML(entry.id)}">
                <div class="podium-card-head">
                    <span class="podium-place-label">${places[entry.rank] || `RANK ${entry.rank}`}</span>
                    <span class="podium-rank">#${String(entry.rank).padStart(2, "0")}</span>
                </div>
                <div class="podium-player-name">${escapeHTML(forestEntryDisplayName(entry))}</div>
                <div class="podium-points">
                    <strong>${entry.survival_points}</strong>
                    <span>SURVIVAL PTS</span>
                </div>
            </article>
        `).join("");
}

// P1: standings/dossier filtering is search-only over the official Forest
// ranking. The legacy Chapter II status filter (SAFE/NORMAL/DANGER/
// INFECTED) no longer has any effect here; the parameter is accepted for
// call-site compatibility and always resolves to ALL. The CF layer in
// index.html additionally filters by Forest survival/infection chips.
function filterStandings(status = null, button = null) {
    activeStatusFilter = "ALL";

    document.querySelectorAll(".filter-group .f-btn").forEach(item => {
        const active = item.dataset.filter === activeStatusFilter;
        item.classList.toggle("active", active);
        item.setAttribute("aria-pressed", String(active));
    });

    const searchInput = document.getElementById("playerSearch");
    activeSearch = (searchInput?.value || "").trim().toLowerCase();

    const ranking = getForestRankingEntries();
    const filtered = ranking === null
        ? null
        : ranking.filter(entry => forestEntryDisplayName(entry).toLowerCase().includes(activeSearch));

    renderStandings(filtered);
    renderSurvivorCards(filtered);
    renderLeaderboardPodium();
    syncSearchClear();

    const count = document.getElementById("survivorDossierCount");
    if (count) {
        count.textContent = filtered === null
            ? "— SURVIVORS DISPLAYED"
            : `${filtered.length} ${filtered.length === 1 ? "SURVIVOR" : "SURVIVORS"} DISPLAYED`;
    }

    publishDebugState();
}

function initPlayerSearch() {
    const searchInput = document.getElementById("playerSearch");
    const clearButton = document.getElementById("searchClear");

    if (searchInput) {
        searchInput.addEventListener("input", () => {
            syncSearchClear();
            filterStandings();
        });

        searchInput.addEventListener("search", () => {
            syncSearchClear();
            filterStandings();
        });

        searchInput.addEventListener("keydown", event => {
            if (event.key !== "Escape" || searchInput.value === "") return;

            event.preventDefault();
            searchInput.value = "";
            searchInput.focus();
            filterStandings();
        });
    }

    if (clearButton && searchInput) {
        clearButton.addEventListener("click", () => {
            searchInput.value = "";
            searchInput.focus();
            filterStandings();
        });
    }

    syncSearchClear();
}

// ---------------------------------------------------------
// 4. HOME PAGE METRICS — Chapter III (THE FOREST) Dashboard
// All metrics sourced exclusively from /api/forest-public (forestPublicLoaded,
// forestPublicMeta, forestPlayersById, forestChallenges). No Chapter II
// legacy registry/fixtures/points are used. When Forest data is unavailable,
// honest loading/unavailable states are shown — no silent fallback.
// ---------------------------------------------------------

function syncJourneyLedger() {
    const setDashboardText = (id, value) => {
        const element = document.getElementById(id);
        if (element) element.textContent = value;
    };

    const forestState = forestRankingState(); // "loading" | "partial" | "unavailable" | "loaded"
    const isLoaded = forestPublicLoaded === true;
    const meta = forestPublicMeta || {};
    const players = isLoaded ? [...forestPlayersById.values()] : [];
    const challenges = Array.isArray(forestChallenges) ? forestChallenges : [];

    // ----- Registry Status -----
    setDashboardText("homeRegistryStatus", isLoaded
        ? "FOREST REGISTRY // CONNECTED"
        : forestState === "loading" ? "FOREST REGISTRY // LOADING…"
        : forestState === "partial" ? "FOREST REGISTRY // INCOMPLETE"
        : "FOREST REGISTRY // UNAVAILABLE");

    // ----- Cohort Overview (the 14 survivors) -----
    const totalSurvivors = meta.player_count ?? (isLoaded ? 14 : "—");
    const totalHearts = meta.total_hearts ?? "—";
    const cleanCount = meta.clean_count ?? "—";
    const infectedCount = meta.infected_count ?? "—";
    const mutatedCount = meta.mutated_count ?? "—";
    const criticalCount = meta.critical_count ?? "—";
    const stableCount = (isLoaded && typeof criticalCount === "number") ? 14 - criticalCount : "—";

    // Update data-stat elements for cohort overview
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
        document.querySelectorAll(`[data-stat="${key}"]`).forEach(el => el.textContent = value);
    });

    // ----- Current Chapter III Gameweek -----
    // Derive from challenges (active assignments) or meta if available
    let currentGwLabel = "GW—";
    let currentGwStatus = "—";
    let gwChapterLabel = "—";

    if (isLoaded && challenges.length > 0) {
        // Find the challenge with the highest GW number that has opened or is current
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
        // Fallback: latest GW with any challenge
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

    // Chapter label from meta or challenges
    if (isLoaded) {
        gwChapterLabel = "CHAPTER III — THE FOREST";
        if (currentGwLabel !== "GW—") {
            gwChapterLabel += ` · ${currentGwLabel} ${currentGwStatus.toLowerCase()}`;
        }
    }

    setDashboardText("homeGwNumber", currentGwLabel);
    setDashboardText("homeGwStatus", currentGwStatus);
    setDashboardText("homeGwChapter", gwChapterLabel);

    // ----- Fixtures / Challenges Summary -----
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

    // Update data-stat for challenges metric
    document.querySelectorAll('[data-stat="challenges"]').forEach(el => {
        el.textContent = isLoaded ? `${completedChallenges}/${totalChallenges}` : "—/—";
    });

    // ----- Bye / Rest (not applicable in Chapter III 14-player cohort) -----
    setDashboardText("homeByeName", isLoaded ? "N/A (14-PLAYER COHORT)" : "—");
    setDashboardText("homeByeNote", isLoaded
        ? "Chapter III uses a fixed 14-player cohort with no bye rounds."
        : "Bye information unavailable — Forest registry not loaded.");

    // ----- Top Score → Chapter III: Highest Survival Points (Featured Player) -----
    const forestRanking = getForestRankingEntries();
    const featuredEntry = forestRanking ? forestRanking[0] : null;
    const topSp = featuredEntry ? featuredEntry.survival_points : null;
    const topSpLabel = featuredEntry ? "SURVIVAL PTS LEADER" : "—";

    // Update data-stat for topscore (repurposed for SP leader)
    document.querySelectorAll('[data-stat="topscore"]').forEach(el => el.textContent = topSp !== null ? topSp : "—");
    document.querySelectorAll('[data-stat="topscorelabel"]').forEach(el => el.textContent = topSpLabel);

    // ----- Featured Player (already using Forest ranking from P1) -----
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

    // ----- Survival Status Tiles (STABLE / CRITICAL) -----
    if (isLoaded && meta) {
        const survivalText = criticalCount > 0 ? `${criticalCount} CRITICAL` : "ALL STABLE";
        document.querySelectorAll(".metric-status-value, .lb-stat-status-value").forEach(element => {
            element.textContent = survivalText;
        });
    }

    publishDebugState();
}

function syncPageLabels() {
    const gwLabel = getCurrentGwLabel();
    const kicker = document.getElementById("standingsKicker");
    const subtitle = document.getElementById("standingsSubtitle");
    const pointsHeader = document.getElementById("standingsPointsHeader");
    const dossierKicker = document.getElementById("dossierKicker");

    if (kicker) {
        kicker.textContent = currentGameweek
            ? `Registry // ${gwLabel}`
            : "Registry // Current";
    }

    if (subtitle) {
        subtitle.textContent = getForestRankingEntries()
            ? `Forest ranking by Survival Points, then Hearts • ${gwLabel}`
            : `Forest ranking unavailable • ${gwLabel}`;
    }

    if (pointsHeader) {
        pointsHeader.textContent = "Survival Points";
    }

    if (dossierKicker) {
        dossierKicker.textContent = "Field Registry // Survival Points";
    }
}

// ---------------------------------------------------------
// 5. NAVIGATION
// ---------------------------------------------------------

function switchTab(tabName) {
    const targetId = `page-${tabName}`;
    const target = document.getElementById(targetId);

    if (!target) {
        console.warn(`Page not found: ${targetId}`);
        return;
    }

    document.querySelectorAll(".tab-page").forEach(page => {
        const active = page.id === targetId;
        page.classList.toggle("active", active);
        page.hidden = !active;
    });

    document.querySelectorAll(".nav-btn").forEach(button => {
        const active =
            button.getAttribute("onclick") === `switchTab('${tabName}')`;

        button.classList.toggle("active", active);

        if (active) {
            button.setAttribute("aria-current", "page");
        } else {
            button.removeAttribute("aria-current");
        }
    });

    if (tabName === "matchups") {
        if (!forestMatchesLoaded) {
            loadForestMatches().then(() => {
                renderMatchCenter();
                renderMatchHistory();
            });
        } else {
            renderMatchCenter();
            renderMatchHistory();
        }
        bindMatchCenterSelectors();
        // Refresh immediately whenever the user returns to the live match centre.
        loadLiveScores();
    }

    if (window.scrollY > 0) {
        const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
        window.scrollTo({ top: 0, behavior: reduceMotion ? "auto" : "smooth" });
    }
}

// ---------------------------------------------------------
// 6. MATCHUP CARD RENDERING
// ---------------------------------------------------------

function formatMatchPoints(points) {
    if (points === null || points === undefined || points === "") {
        return { value: "—", pending: true };
    }

    const numeric = Number(points);

    return Number.isFinite(numeric)
        ? { value: String(numeric), pending: false }
        : { value: "—", pending: true };
}

function renderMatchCard(match, number = 0, type = "other") {
    const playerA = getPlayerById(match.player_a_id);
    const playerB = getPlayerById(match.player_b_id);
    const matchNumber = number
        ? `MATCH ${String(number).padStart(2, "0")}`
        : `MATCH #${escapeHTML(match.id)}`;
    const status = String(match.status || "PENDING").trim().toUpperCase();
    const statusClass = status.toLowerCase().replace(/[^a-z0-9]+/g, "-") || "pending";
    const pointsA = Number(match.points_a);
    const pointsB = Number(match.points_b);
    const bothScored =
        match.points_a !== null && match.points_a !== undefined && match.points_a !== "" &&
        match.points_b !== null && match.points_b !== undefined && match.points_b !== "";
    const isCompleted = status === "COMPLETED";
    let winnerId = match.winner_id === null || match.winner_id === undefined
        ? null
        : String(match.winner_id);

    if (
        !winnerId &&
        isCompleted &&
        bothScored &&
        Number.isFinite(pointsA) &&
        Number.isFinite(pointsB) &&
        pointsA !== pointsB
    ) {
        winnerId = pointsA > pointsB
            ? String(match.player_a_id)
            : String(match.player_b_id);
    }
    const isDraw = isCompleted &&
        !winnerId &&
        bothScored &&
        Number.isFinite(pointsA) &&
        Number.isFinite(pointsB) &&
        pointsA === pointsB;

    if (!playerA || !playerB) {
        console.warn("Missing player for match:", match.id, {
            player_a_id: match.player_a_id,
            player_b_id: match.player_b_id
        });

        return `
            <article class="match-card match-card--missing" data-match-id="${escapeHTML(match.id)}">
                <div class="match-card-head">
                    <span class="match-number">${matchNumber}</span>
                    <span class="match-badge unknown">DATA CHECK</span>
                </div>
                <div class="match-missing">
                    <strong>Pairing unavailable</strong>
                    <span>One or both player records could not be resolved.</span>
                </div>
            </article>
        `;
    }

    function playerMarkup(player, points) {
        const formattedPoints = formatMatchPoints(points);
        const result = isCompleted && winnerId
            ? (String(player.id) === winnerId ? "winner" : "loser")
            : "";
        const resultClass = result ? `is-${result}` : "";
        const drawClass = isDraw ? "is-draw" : "";
        const resultTag = result
            ? `<span class="match-result-tag ${result}">${result === "winner" ? "WINNER" : "LOSER"}</span>`
            : "";

        // P15 (Chapter III): no legacy registry state/hearts/infection is
        // shown on Forest fixture cards. Live survival status is not
        // published publicly, so cards carry only name, points and result.
        return `
            <div class="match-player ${resultClass} ${drawClass}" data-player-id="${escapeHTML(player.id)}">
                <span class="match-avatar" aria-hidden="true">${escapeHTML(getInitials(player.name))}</span>
                <button type="button" class="match-name match-name-trigger" title="View FPL lineup for ${escapeHTML(player.name)}" aria-haspopup="dialog" data-lineup-player="${escapeHTML(player.id)}">${escapeHTML(player.name)}</button>
                ${resultTag}
                <div class="match-vitals">
                    <span class="match-points ${formattedPoints.pending ? "is-pending" : ""}">
                        <strong>${escapeHTML(formattedPoints.value)}</strong>
                        <small>${escapeHTML(getCurrentGwLabel())} PTS</small>
                    </span>
                </div>
            </div>
        `;
    }

    return `
        <article class="match-card match-card--${type}${isDraw ? " match-card--draw" : ""}" data-match-id="${escapeHTML(match.id)}" data-match-status="${statusClass}" data-winner-id="${escapeHTML(winnerId || "")}">
            <div class="match-card-head">
                <span class="match-number">${matchNumber}</span>
                <span class="match-card-meta">
                    ${isDraw ? '<span class="match-draw-badge">DRAW</span>' : ""}
                    <span class="match-badge ${statusClass}">${escapeHTML(status)}</span>
                </span>
            </div>
            <div class="match-body">
                ${playerMarkup(playerA, match.points_a)}
                <div class="match-vs${isDraw ? " is-draw" : ""}" aria-hidden="true">${isDraw ? "DRAW" : "VS"}</div>
                ${playerMarkup(playerB, match.points_b)}
            </div>
        </article>
    `;
}

// ---------------------------------------------------------
// 7. CURRENT GAMEWEEK MATCHUPS — DATABASE DRIVEN
// Fixtures and the bye are read from the gameweek selected from
// the `gameweeks` table; nothing here is hardcoded per gameweek.
// ---------------------------------------------------------

function renderByeCard(bye) {
    if (!bye) {
        return `<div class="group-message">No bye is registered for this gameweek.</div>`;
    }

    const player = bye.player;

    if (!player) {
        return `
            <article class="match-bye-card" data-bye-player-id="${escapeHTML(bye.player_id)}">
                <div class="match-bye-head">
                    <span class="c2-label">BYE // NO MATCH</span>
                    <span class="match-badge bye">BYE</span>
                </div>
                <p class="match-bye-note">Bye record exists but the player record could not be resolved.</p>
            </article>
        `;
    }

    // P15 (Chapter III): bye card shows no legacy state/hearts/infection.
    return `
        <article class="match-bye-card" data-bye-player-id="${escapeHTML(player.id)}">
            <div class="match-bye-head">
                <span class="c2-label">BYE // NO MATCH</span>
                <span class="match-badge bye">BYE</span>
            </div>
            <div class="match-bye-body">
                <span class="match-avatar" aria-hidden="true">${escapeHTML(getInitials(player.name))}</span>
                <div class="match-bye-id">
                    <h3 class="match-bye-name">${escapeHTML(player.name)}</h3>
                </div>
            </div>
            <p class="match-bye-note">No fixture this gameweek — the survivor advances without a match.</p>
        </article>
    `;
}

function renderMatchups() {
    const groupA = document.getElementById("groupA-list");
    const groupB = document.getElementById("groupB-list");

    if (!groupA && !groupB) {
        console.warn("Matchup containers not found in index.html.");
        return;
    }

    const gwLabel = getCurrentGwLabel();
    const hasGameweek = Boolean(currentGameweek);
    const matches = Array.isArray(currentMatches) ? currentMatches : [];
    const bye = currentGameweekBye;
    const matchStatusOf = match => String(match.status || "PENDING").trim().toUpperCase();
    const isLiveStatus = status => ["LIVE", "IN_PROGRESS", "IN PROGRESS"].includes(status);
    const liveMatches = matches.filter(match => isLiveStatus(matchStatusOf(match)));
    const completedMatches = matches.filter(match => matchStatusOf(match) === "COMPLETED");
    const upcomingMatches = matches.filter(match =>
        !isLiveStatus(matchStatusOf(match)) && matchStatusOf(match) !== "COMPLETED"
    );
    const gameweekStatus = String(currentGameweek?.status || "").trim().toUpperCase();
    const allMatchesCompleted = matches.length > 0 && completedMatches.length === matches.length;
    const roundStatus = !hasGameweek || !matchesLoadedFromDatabase
        ? "UNAVAILABLE"
        : gameweekStatus === "COMPLETED" || gameweekStatus === "FINISHED" || allMatchesCompleted
            ? "COMPLETED"
            : isLiveStatus(gameweekStatus) || liveMatches.length > 0
                ? "LIVE"
                : "UPCOMING";

    const kicker = document.getElementById("matchupsKicker");
    const title = document.getElementById("matchupsTitle");
    const summary = document.getElementById("matchupSummary");
    const legend = document.getElementById("matchupsLegendNote");
    const setMatchupsText = (id, value) => {
        const element = document.getElementById(id);
        if (element) element.textContent = value;
    };

    const participantIds = new Set();
    matches.forEach(match => {
        [match.player_a_id, match.player_b_id].forEach(playerId => {
            if (playerId !== null && playerId !== undefined) {
                participantIds.add(String(playerId));
            }
        });
    });
    if (bye?.player_id !== null && bye?.player_id !== undefined) {
        participantIds.add(String(bye.player_id));
    }

    const phaseElement = document.getElementById("matchupsHeroStatus");
    if (phaseElement) {
        phaseElement.textContent = roundStatus;
        phaseElement.classList.remove(
            "phase-unavailable",
            "phase-upcoming",
            "phase-live",
            "phase-completed"
        );
        phaseElement.classList.add(`phase-${roundStatus.toLowerCase()}`);
    }
    setMatchupsText("matchupsHeroFixtures", matchesLoadedFromDatabase ? String(matches.length) : "—");
    setMatchupsText("matchupsHeroPlayers", matchesLoadedFromDatabase ? String(participantIds.size) : "—");
    setMatchupsText(
        "matchupsHeroBye",
        !matchesLoadedFromDatabase ? "—" : bye ? bye.player?.name || "UNRESOLVED" : "NONE"
    );

    if (kicker) {
        kicker.textContent = hasGameweek
            ? `Current Round // ${gwLabel}`
            : "Current Round // Unavailable";
    }

    if (title) {
        title.textContent = "MATCH CENTER";
    }

    if (summary) {
        if (!hasGameweek || !matchesLoadedFromDatabase) {
            summary.textContent = "Current fixtures are unavailable.";
        } else {
            const fixtureText = `${matches.length} ${matches.length === 1 ? "fixture" : "fixtures"}`;
            const playerText = `${participantIds.size} ${participantIds.size === 1 ? "player" : "players"}`;
            const byeText = bye && bye.player
                ? ` • ${bye.player.name} on bye`
                : "";
            summary.textContent = `${gwLabel}: ${fixtureText} • ${playerText}${byeText}`;
        }
    }

    if (legend) {
        legend.textContent = roundStatus === "UNAVAILABLE"
            ? "Fixture data unavailable"
            : `${gwLabel} · ${roundStatus.toLowerCase()}`;
    }

    const headingA = groupA?.parentElement?.querySelector(".grp-header");
    const headingB = groupB?.parentElement?.querySelector(".grp-header");

    if (headingA) {
        headingA.classList.remove("grp-b");
        headingA.classList.add("grp-a");
        headingA.innerHTML = `
            <span class="grp-title">
                <span class="grp-chip safe">${escapeHTML(gwLabel)}</span>
                <span class="grp-vs">//</span>
                <span class="grp-chip danger">MATCHES</span>
            </span>
            <span class="grp-count" data-match-count>${matches.length} ${matches.length === 1 ? "MATCH" : "MATCHES"}</span>
        `;
        headingA.setAttribute(
            "aria-label",
            `${gwLabel} matches — ${matches.length} ${matches.length === 1 ? "match" : "matches"}`
        );
    }

    if (headingB) {
        headingB.classList.remove("grp-a");
        headingB.classList.add("grp-b");
        const byeCount = bye ? 1 : 0;
        headingB.innerHTML = `
            <span class="grp-title">
                <span class="grp-chip normal">BYE</span>
                <span class="grp-vs">//</span>
                <span class="grp-chip normal">NO MATCH</span>
            </span>
            <span class="grp-count">${byeCount} ${byeCount === 1 ? "SURVIVOR" : "SURVIVORS"}</span>
        `;
        headingB.setAttribute(
            "aria-label",
            `Bye — ${byeCount} ${byeCount === 1 ? "survivor" : "survivors"} without a match`
        );
    }

    const matchNumbers = new Map(
        matches.map((match, index) => [String(match.id), index + 1])
    );

    if (groupA) {
        if (!hasGameweek || !matchesLoadedFromDatabase) {
            groupA.innerHTML = `<div class="group-message">Fixture data is unavailable. Please try again later.</div>`;
        } else if (matches.length === 0) {
            groupA.innerHTML = `<div class="group-message">No fixtures are registered for ${escapeHTML(gwLabel)}.</div>`;
        } else {
            // The default page can render through this legacy Match Center path
            // before switchTab() invokes renderMatchCenter(). Keep the Preview-only
            // projection visible in both render paths, without changing official fixtures.
            let projectionDemoMarkup = "";
            const projectionDemoEnabled = window.TLFForestProjectedFixtures &&
                typeof window.TLFForestProjectedFixtures.isProjectionDemoEnabled === "function" &&
                window.TLFForestProjectedFixtures.isProjectionDemoEnabled(window.location);

            if (projectionDemoEnabled) {
                const forestGw = getCurrentForestMatchGameweek();
                const projectionReasons = [];
                if (!forestGw) projectionReasons.push("Current Forest gameweek is unavailable.");
                if (forestGw && String(forestGw.status || "").toUpperCase() !== "PENDING") {
                    projectionReasons.push("The current Forest gameweek is not pending.");
                }
                if (!forestPublicLoaded) projectionReasons.push("The initialized public Forest registry is not loaded.");
                if (forestPlayersById.size !== 14) {
                    projectionReasons.push(`Expected 14 survivors; received ${forestPlayersById.size}.`);
                }
                if (!forestMatchesData || !Array.isArray(forestMatchesData.gameweeks)) {
                    projectionReasons.push("Forest gameweek history is unavailable.");
                }

                if (projectionReasons.length) {
                    projectionDemoMarkup = `
                        <aside class="forest-projection-notice" role="note">
                            <strong>PREVIEW SIMULATION BLOCKED</strong>
                            <span>${escapeHTML(projectionReasons.join(" "))}</span>
                        </aside>
                    `;
                } else {
                    const projection = window.TLFForestProjectedFixtures.projectForestMatchups(
                        [...forestPlayersById.values()],
                        forestMatchesData.gameweeks,
                        Number(forestGw.gw_number)
                    );
                    if (projection.status === "PROJECTED") {
                        projectionDemoMarkup = `
                            <section class="forest-projection-demo" aria-label="Preview projected opponents">
                                <aside class="forest-projection-notice" role="note">
                                    <strong>PREVIEW SIMULATION — NOT OFFICIAL</strong>
                                    <span>This QA-only panel is shown by an explicit Preview URL flag. The official TEST fixtures below remain unchanged.</span>
                                </aside>
                                <div class="match-status-grid forest-projection-grid">
                                    ${projection.matches.map((match, index) =>
                                        renderForestMatchCard(match, index + 1)
                                    ).join("")}
                                </div>
                            </section>
                        `;
                    } else {
                        projectionDemoMarkup = `
                            <aside class="forest-projection-notice" role="note">
                                <strong>PREVIEW SIMULATION UNAVAILABLE</strong>
                                <span>${escapeHTML(projection.reason || "Official tie-break data is required.")}</span>
                            </aside>
                        `;
                    }
                }
            }

            const matchSections = [
                { key: "live", title: "LIVE MATCHES", matches: liveMatches },
                { key: "upcoming", title: "UPCOMING MATCHES", matches: upcomingMatches },
                { key: "completed", title: "COMPLETED MATCHES", matches: completedMatches }
            ].filter(section => section.matches.length > 0);

            groupA.innerHTML = projectionDemoMarkup + matchSections.map(section => `
                <section class="match-status-section match-status-section--${section.key}" aria-label="${section.title}">
                    <header class="match-status-heading">
                        <h3>${section.title}</h3>
                        <span>${section.matches.length} ${section.matches.length === 1 ? "FIXTURE" : "FIXTURES"}</span>
                    </header>
                    <div class="match-status-grid">
                        ${section.matches.map(match =>
                            renderMatchCard(match, matchNumbers.get(String(match.id)), "sd")
                        ).join("")}
                    </div>
                </section>
            `).join("");
        }
        groupA.removeAttribute("aria-busy");
    }

    if (groupB) {
        groupB.innerHTML = hasGameweek && matchesLoadedFromDatabase
            ? renderByeCard(bye)
            : `<div class="group-message">Bye data is unavailable. Please try again later.</div>`;
        groupB.removeAttribute("aria-busy");
    }

    if (LIVE_ENABLED && liveState.data) {
        applyLiveScores();
    }

    publishDebugState();
}


// ---------------------------------------------------------
// 7B. LIVE MATCH CENTRE — provisional scores (display only)
// ---------------------------------------------------------

function renderLiveStanding(gwData) {
    const body = document.getElementById("liveStandingBody");
    const statusEl = document.getElementById("liveStandingStatus");
    if (!body || !statusEl) return;

    const selected = getSelectedMatchCenterGw();
    const currentGw = getCurrentGwNumber();
    const isCurrent = selected === "current" && gwData && currentGw &&
        Number(gwData.gw_number) === Number(currentGw);

    if (!isCurrent) {
        statusEl.textContent = "CURRENT ROUND ONLY";
        body.innerHTML = `<tr><td colspan="5" class="live-standing-empty">LIVE STANDING is shown for the current gameweek only.</td></tr>`;
        return;
    }

    const livePlayers = liveState.data && liveState.data.players;
    const liveGw = liveState.data && Number(liveState.data.gw);
    if (!livePlayers || (Number.isFinite(liveGw) && liveGw !== Number(gwData.gw_number))) {
        statusEl.textContent = "WAITING FOR LIVE DATA";
        body.innerHTML = `<tr><td colspan="5" class="live-standing-empty">Live scores are not available yet. Standings will appear when both players in a matchup have a valid score.</td></tr>`;
        return;
    }

    const ranked = [];
    const pending = [];
    (gwData.matches || []).forEach(match => {
        if (String(match.status || "").toUpperCase() === "CANCELLED") return;
        const aId = String(match.player_a_id);
        const bId = String(match.player_b_id);
        const a = livePlayers[aId];
        const b = livePlayers[bId];
        const aPoints = a && a.points !== null && a.points !== undefined && Number.isFinite(Number(a.points))
            ? Number(a.points) : null;
        const bPoints = b && b.points !== null && b.points !== undefined && Number.isFinite(Number(b.points))
            ? Number(b.points) : null;

        if (aPoints === null || bPoints === null) {
            pending.push({ id: aId, name: match.player_a_name || `Player ${aId}`, points: aPoints });
            pending.push({ id: bId, name: match.player_b_name || `Player ${bId}`, points: bPoints });
            return;
        }

        const aResult = aPoints > bPoints ? "WIN" : aPoints < bPoints ? "LOSS" : "DRAW";
        const bResult = bPoints > aPoints ? "WIN" : bPoints < aPoints ? "LOSS" : "DRAW";
        const aGroup = aResult === "WIN" ? 0 : aResult === "DRAW" ? 1 : 2;
        const bGroup = bResult === "WIN" ? 0 : bResult === "DRAW" ? 1 : 2;
        ranked.push({ id: aId, name: match.player_a_name || `Player ${aId}`, result: aResult, group: aGroup, points: aPoints, diff: aPoints - bPoints });
        ranked.push({ id: bId, name: match.player_b_name || `Player ${bId}`, result: bResult, group: bGroup, points: bPoints, diff: bPoints - aPoints });
    });

    ranked.sort((x, y) =>
        x.group - y.group || y.diff - x.diff || y.points - x.points ||
        x.name.localeCompare(y.name)
    );

    let previousKey = null;
    let rank = 0;
    const rows = ranked.map((entry, index) => {
        const key = `${entry.group}|${entry.diff}|${entry.points}`;
        if (key !== previousKey) rank = index + 1;
        previousKey = key;
        const resultClass = entry.result.toLowerCase();
        const diffText = entry.diff > 0 ? `+${entry.diff}` : String(entry.diff);
        return `<tr class="live-standing-${resultClass}">
            <td class="live-standing-rank">${rank}</td>
            <td class="live-standing-player">${escapeHTML(entry.name)}</td>
            <td><span class="live-standing-result ${resultClass}">${entry.result}</span></td>
            <td class="live-standing-points">${entry.points}</td>
            <td class="live-standing-diff">${diffText}</td>
        </tr>`;
    });

    if (pending.length) {
        const uniquePending = [...new Map(pending.map(player => [player.id, player])).values()];
        uniquePending.forEach(player => rows.push(`<tr class="live-standing-pending">
            <td>—</td><td class="live-standing-player">${escapeHTML(player.name)}</td>
            <td><span class="live-standing-result pending">PENDING</span></td>
            <td>${player.points === null || player.points === undefined ? "—" : player.points}</td><td>—</td>
        </tr>`));
    }

    body.innerHTML = rows.length
        ? rows.join("")
        : `<tr><td colspan="5" class="live-standing-empty">No eligible matchups found for this gameweek.</td></tr>`;
    statusEl.textContent = liveState.stale ? "STALE · LAST KNOWN DATA" : "PROVISIONAL · LIVE";
}

function ensureLiveMeta() {
    const page = document.getElementById("page-matchups");
    if (!page) return null;

    let meta = page.querySelector(".match-live-meta");
    if (!meta) {
        meta = document.createElement("div");
        meta.className = "match-live-meta";
        meta.setAttribute("role", "status");
        meta.setAttribute("aria-live", "polite");
        const anchor = page.querySelector(".groups-layout");
        if (anchor && anchor.parentElement) {
            anchor.parentElement.insertBefore(meta, anchor);
        } else {
            page.appendChild(meta);
        }
    }

    const stamp = liveState.updatedAt
        ? liveState.updatedAt.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
        : "—";
    const unavailable = Boolean(liveState.error) && !liveState.data;
    const label = unavailable
        ? "LIVE SCORE UNAVAILABLE"
        : liveState.stale
            ? "LIVE · PROVISIONAL — STALE"
            : "LIVE · PROVISIONAL";
    const stampText = unavailable
        ? "Provisional live points could not be loaded."
        : liveState.stale
            ? `Last update ${stamp}`
            : `Updated ${stamp}`;

    const autosubsNote = liveState.data && liveState.data.autosubs_ready
        ? "Autosubs calculated after all gameweek fixtures finish"
        : "Autosubs pending until all gameweek fixtures finish";

    meta.classList.toggle("is-stale", Boolean(liveState.stale) && !unavailable);
    meta.classList.toggle("is-error", unavailable);
    meta.innerHTML = unavailable
        ? `
        <span class="live-dot" aria-hidden="true"></span>
        <span class="live-label">${label}</span>
        <span class="live-stamp">${stampText}</span>
        <span class="live-note">Fixtures and stored results remain unaffected. Live points refresh automatically.</span>
    `
        : `
        <span class="live-dot" aria-hidden="true"></span>
        <span class="live-label">${label}</span>
        <span class="live-stamp">${stampText}</span>
        <span class="live-note">Bench (incl. Bench Boost) &amp; Triple Captain bonus excluded · Captain ×2 · Hits deducted · ${autosubsNote}</span>
    `;

    const liveGwData = currentGameweek ? findGameweekData(currentGameweek.gw_number) : null;
    renderLiveStanding(liveGwData);
    return meta;
}

function renderNextDeadline() {
    const countdown = document.getElementById("fplDeadlineCountdown");
    const detail = document.getElementById("fplDeadlineDetail");
    if (!countdown || !detail) return;

    const payload = liveState.data;
    if (!payload || payload.event_deadlines_stale === true || !Array.isArray(payload.event_deadlines)) {
        countdown.textContent = "—";
        detail.textContent = "Official deadline data is temporarily unavailable";
        return;
    }

    const now = Date.now();
    const upcoming = payload.event_deadlines
        .map(item => ({ gw: Number(item.gw), time: new Date(item.deadline_time).getTime() }))
        .filter(item => Number.isInteger(item.gw) && item.gw >= 1 && item.gw <= 38 && Number.isFinite(item.time) && item.time > now)
        .sort((a, b) => a.time - b.time)[0];

    if (!upcoming) {
        countdown.textContent = "NO UPCOMING DEADLINE";
        detail.textContent = "FPL has not published another future deadline yet";
        return;
    }

    const remaining = Math.max(0, upcoming.time - now);
    const days = Math.floor(remaining / 86400000);
    const hours = Math.floor((remaining % 86400000) / 3600000);
    const minutes = Math.floor((remaining % 3600000) / 60000);
    const seconds = Math.floor((remaining % 60000) / 1000);
    countdown.textContent = `${days}d ${String(hours).padStart(2, "0")}h ${String(minutes).padStart(2, "0")}m ${String(seconds).padStart(2, "0")}s`;

    const dateText = new Date(upcoming.time).toLocaleString([], {
        weekday: "short", day: "numeric", month: "short",
        hour: "2-digit", minute: "2-digit"
    });
    detail.textContent = `GW${upcoming.gw} · ${dateText}`;
}

function applyLiveScores() {
    if (!LIVE_ENABLED || !liveState.data || !liveState.data.players) return;
    if (!currentGameweek) return;
    if (
        liveState.data.gw !== undefined &&
        Number(liveState.data.gw) !== Number(currentGameweek.gw_number)
    ) {
        return;
    }

    const playersLive = liveState.data.players;
    const cards = document.querySelectorAll("#page-matchups .match-card[data-match-id]");

    cards.forEach(card => {
        if (String(card.dataset.matchStatus || "").toLowerCase() === "completed") return;

        let cardHasLive = false;

        card.querySelectorAll(".match-player[data-player-id]").forEach(playerEl => {
            const existing = playerEl.querySelector(".match-live-score");
            if (existing) existing.remove();
            playerEl.classList.remove("has-live");

            const record = playersLive[playerEl.dataset.playerId];
            if (!record || record.points === null || record.points === undefined) return;

            const chip = document.createElement("span");
            chip.className = "match-live-score" + (liveState.stale ? " is-stale" : "");
            chip.title = "Provisional live score — no Bench Boost or Triple Captain bonus; captain ×2; transfer hits deducted; " + (liveState.data.autosubs_ready ? "automatic substitutions calculated" : "automatic substitutions pending until all fixtures finish");
            chip.setAttribute("aria-label", "Provisional live score: " + record.points + " points");
            chip.innerHTML = `<strong>${escapeHTML(record.points)}</strong><small>LIVE</small>`;

            const name = playerEl.querySelector(".match-name");
            if (name) {
                name.insertAdjacentElement("afterend", chip);
            } else {
                playerEl.appendChild(chip);
            }

            playerEl.classList.add("has-live");
            cardHasLive = true;
        });

        card.classList.toggle("has-live", cardHasLive);

        let badge = card.querySelector(".match-badge.live-provisional");
        if (cardHasLive && !badge) {
            const head = card.querySelector(".match-card-head");
            if (head) {
                badge = document.createElement("span");
                badge.className = "match-badge live-provisional";
                badge.textContent = "LIVE · PROVISIONAL";
                const badgeContainer = head.querySelector(".match-card-meta") || head;
                badgeContainer.appendChild(badge);
            }
        } else if (!cardHasLive && badge) {
            badge.remove();
        }
    });

    ensureLiveMeta();
    renderNextDeadline();
}

function restoreCachedLiveScores(gw) {
    if (liveState.data && Number(liveState.data.gw) === Number(gw)) return true;
    try {
        const raw = window.localStorage.getItem("tlof_live_snapshot_v1");
        if (!raw) return false;
        const saved = JSON.parse(raw);
        if (!saved || Number(saved.gw) !== Number(gw) || !saved.payload ||
            !saved.payload.players || typeof saved.payload.players !== "object") return false;
        liveState.data = saved.payload;
        liveState.updatedAt = saved.updatedAt ? new Date(saved.updatedAt) : new Date(saved.payload.updated_at || Date.now());
        liveState.stale = true;
        liveState.error = null;
        applyLiveScores();
        return true;
    } catch (error) {
        return false;
    }
}

function persistCachedLiveScores(payload) {
    if (!payload || !payload.players || typeof payload.players !== "object") return;
    const hasAnyScore = Object.values(payload.players).some(player =>
        player && player.points !== null && player.points !== undefined && Number.isFinite(Number(player.points))
    );
    if (!hasAnyScore) return;
    try {
        window.localStorage.setItem("tlof_live_snapshot_v1", JSON.stringify({
            gw: Number(payload.gw),
            updatedAt: new Date().toISOString(),
            payload
        }));
    } catch (error) {
        // Storage may be disabled or full; live fetching must continue regardless.
    }
}

async function loadLiveScores() {
    if (!LIVE_ENABLED || liveState.inFlight) return;

    if (!currentGameweek) {
        liveState.error = new Error("No current gameweek");
        ensureLiveMeta();
        return;
    }

    const gw = Number(currentGameweek.gw_number);
    restoreCachedLiveScores(gw);
    liveState.inFlight = true;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 52000);

    try {
        const response = await fetch(`/api/live?gw=${encodeURIComponent(gw)}`, {
            method: "GET",
            headers: {
                Accept: "application/json",
                "Cache-Control": "no-cache"
            },
            cache: "no-store",
            signal: controller.signal
        });

        if (!response.ok) throw new Error("HTTP " + response.status);

        const payload = await response.json();
        if (!payload || payload.ok !== true || !payload.players || typeof payload.players !== "object") {
            throw new Error("Invalid live payload");
        }
        if (payload.gw !== undefined && Number(payload.gw) !== gw) {
            throw new Error("Gameweek mismatch");
        }

        const previous = liveState.data && Number(liveState.data.gw) === gw ? liveState.data : null;
        if (previous && previous.players) {
            for (const [playerId, record] of Object.entries(payload.players)) {
                const valid = record && record.points !== null && record.points !== undefined &&
                    Number.isFinite(Number(record.points));
                const old = previous.players[playerId];
                if (!valid && old && old.points !== null && old.points !== undefined &&
                    Number.isFinite(Number(old.points))) {
                    payload.players[playerId] = { ...old, stale: true, fallback: "browser_last_known_good" };
                    payload.stale = true;
                }
            }
        }

        liveState.data = payload;
        liveState.updatedAt = payload.updated_at ? new Date(payload.updated_at) : new Date();
        liveState.stale = Boolean(payload.stale);
        liveState.error = null;
        persistCachedLiveScores(payload);
        applyLiveScores();
        window.dispatchEvent(new CustomEvent("fpl-live-updated", { detail: payload }));
    } catch (error) {
        liveState.error = error;
        if (liveState.data && Number(liveState.data.gw) === gw) {
            liveState.stale = true;
            applyLiveScores();
        } else {
            ensureLiveMeta();
        }
        window.dispatchEvent(new CustomEvent("fpl-live-updated", {
            detail: liveState.data ? Object.assign({}, liveState.data, { stale: true }) : null
        }));
    } finally {
        clearTimeout(timer);
        liveState.inFlight = false;
    }
}

function startLiveScores() {
    if (!LIVE_ENABLED) return;

    loadLiveScores();

    if (!liveDeadlineTimer) {
        liveDeadlineTimer = setInterval(() => {
            if (!document.hidden) renderNextDeadline();
        }, 1000);
    }

    if (liveState.timer) clearInterval(liveState.timer);
    liveState.timer = setInterval(() => {
        if (document.hidden) return;
        const page = document.getElementById("page-matchups");
        if (page && page.classList.contains("active")) loadLiveScores();
    }, LIVE_REFRESH_MS);

    if (!liveState.recoveryListenersBound) {
        liveState.recoveryListenersBound = true;
        document.addEventListener("visibilitychange", () => {
            if (document.hidden) return;
            const page = document.getElementById("page-matchups");
            if (page && page.classList.contains("active")) loadLiveScores();
        });
        window.addEventListener("pageshow", () => {
            const page = document.getElementById("page-matchups");
            if (page && page.classList.contains("active")) loadLiveScores();
        });
        window.addEventListener("online", () => {
            const page = document.getElementById("page-matchups");
            if (page && page.classList.contains("active")) loadLiveScores();
        });
    }
}

// ---------------------------------------------------------
// 8. TEAM LINEUP VIEWER — read-only, fetched on demand
// ---------------------------------------------------------

const TEAM_LINEUP_ENDPOINT = "/api/team";
const TEAM_LINEUP_TIMEOUT_MS = 10000;
const TEAM_LINEUP_SILHOUETTE = `<svg class="tlv-silhouette" viewBox="0 0 64 76" aria-hidden="true" focusable="false"><path class="tlv-sil-head" d="M32 7c6.1 0 11 4.9 11 11s-4.9 11-11 11-11-4.9-11-11S25.9 7 32 7Z"/><path class="tlv-sil-body" d="M32 32c-9.6 0-17.2 5.9-19.5 15.2L9.1 70h11.2l3.2-14.4h17l3.2 14.4h11.2l-3.4-22.8C49.2 37.9 41.6 32 32 32Z"/><path class="tlv-sil-shirt" d="M24.6 35.4 32 40.2l7.4-4.8 5.3 2.6-3.5 6.4L32 48.9l-9.2-4.5-3.5-6.4 5.3-2.6Z"/></svg>`;

const TEAM_LINEUP_CHIPS = {
    "3xc": "Triple Captain",
    bboost: "Bench Boost",
    freehit: "Free Hit",
    wildcard: "Wildcard"
};

const teamLineupState = {
    initialized: false,
    dialog: null,
    body: null,
    participantEl: null,
    teamEl: null,
    statusEl: null,
    metaEl: null,
    announcer: null,
    closeButton: null,
    controller: null,
    requestId: 0,
    playerId: null,
    lastTrigger: null
};

function makeLineupElement(tag, className, text) {
    const element = document.createElement(tag);
    if (className) element.className = className;
    if (text !== undefined && text !== null) element.textContent = String(text);
    return element;
}

function formatLineupStat(value) {
    if (value === null || value === undefined || value === "") return "—";
    const numeric = Number(value);
    return Number.isFinite(numeric) ? String(numeric) : "—";
}

function formatLineupTime(value) {
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return "";

    try {
        return date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
    } catch (error) {
        return "";
    }
}

function getLineupChipLabel(chip) {
    if (!chip) return "";
    return TEAM_LINEUP_CHIPS[chip] || String(chip);
}

function setLineupStatus(text, tone) {
    if (!teamLineupState.statusEl) return;
    teamLineupState.statusEl.textContent = text;
    teamLineupState.statusEl.dataset.tone = tone || "unknown";
}

function setLineupMeta(parts) {
    if (!teamLineupState.metaEl) return;
    teamLineupState.metaEl.textContent = (parts || []).filter(Boolean).join(" · ");
}

function announceLineup(message) {
    if (!teamLineupState.announcer) return;
    teamLineupState.announcer.textContent = message;
}

function setLineupHeader(participantName, teamName) {
    if (teamLineupState.participantEl) {
        teamLineupState.participantEl.textContent = participantName || "Participant";
    }
    if (teamLineupState.teamEl) {
        teamLineupState.teamEl.textContent = teamName || "";
    }
}

function createLineupBadge(club, className) {
    const record = club && typeof club === "object" ? club : {};
    if (!record.badge_url) return null;

    const badge = document.createElement("img");
    badge.className = className || "tlv-pcard-badge";
    badge.src = String(record.badge_url);
    badge.alt = "";
    badge.width = 12;
    badge.height = 12;
    badge.loading = "lazy";
    badge.decoding = "async";
    badge.addEventListener("error", () => badge.remove());
    return badge;
}

function buildLineupMarker(record) {
    if (record.is_captain) {
        const multiplier = Number(record.multiplier);
        const hasMultiplier = Number.isFinite(multiplier) && multiplier > 1;
        const label = hasMultiplier ? `C ×${multiplier}` : "C";
        const marker = makeLineupElement("span", "tlv-marker is-captain", label);
        marker.setAttribute("aria-label", hasMultiplier ? `Captain, multiplier ${multiplier}` : "Captain");
        return marker;
    }

    if (record.is_vice_captain) {
        const marker = makeLineupElement("span", "tlv-marker is-vice", "VC");
        marker.setAttribute("aria-label", "Vice-captain");
        return marker;
    }

    return null;
}

function getLineupPhotoSources(record) {
    const sources = [];
    const current = record && record.photo_url ? String(record.photo_url) : "";
    const previous = record && record.photo_url_previous ? String(record.photo_url_previous) : "";

    if (current) sources.push(current);
    if (previous && previous !== current) sources.push(previous);
    return sources;
}

function attachLineupPhoto(portrait, record, eager) {
    const sources = getLineupPhotoSources(record);
    portrait.dataset.photoState = sources.length ? "loading" : "fallback";

    if (!sources.length) return;

    const img = document.createElement("img");
    img.className = "tlv-pcard-img";
    img.alt = "";
    img.decoding = "async";
    img.loading = eager ? "eager" : "lazy";
    img.draggable = false;

    let sourceIndex = 0;
    let settled = false;

    img.addEventListener("load", () => {
        if (settled) return;
        settled = true;
        img.classList.add("is-loaded");
        portrait.classList.add("has-photo");
        portrait.dataset.photoState = "loaded";
    });

    img.addEventListener("error", () => {
        if (settled) return;
        sourceIndex += 1;
        if (sourceIndex < sources.length) {
            img.src = sources[sourceIndex];
            return;
        }
        settled = true;
        img.remove();
        portrait.dataset.photoState = "fallback";
    });

    portrait.appendChild(img);
    img.src = sources[0];
}

function attachLineupKit(portrait, record, eager) {
    const club = record && record.club && typeof record.club === "object" ? record.club : {};
    const source = club.kit_url ? String(club.kit_url) : "";
    portrait.classList.add("is-kit");
    portrait.dataset.photoState = source ? "loading" : "fallback";

    if (!source) {
        const badge = createLineupBadge(club, "tlv-kit-fallback-badge");
        if (badge) portrait.appendChild(badge);
        return;
    }

    const img = document.createElement("img");
    img.className = "tlv-pcard-kit";
    img.alt = club.name ? String(club.name) + " 2026/27 shirt" : "2026/27 club shirt";
    img.decoding = "async";
    img.loading = eager ? "eager" : "lazy";
    img.draggable = false;
    img.addEventListener("load", () => {
        portrait.classList.add("has-kit");
        portrait.dataset.photoState = "loaded";
    }, { once: true });
    img.addEventListener("error", () => {
        img.remove();
        portrait.dataset.photoState = "fallback";
        const badge = createLineupBadge(club, "tlv-kit-fallback-badge");
        if (badge) portrait.appendChild(badge);
    }, { once: true });
    portrait.appendChild(img);
    img.src = source;
}

function buildLineupPitchCard(player, options) {
    const record = player && typeof player === "object" ? player : {};
    const club = record.club && typeof record.club === "object" ? record.club : {};
    const isBench = Boolean(options && options.bench);
    const nameText = record.name || record.full_name || "Unknown player";

    const card = makeLineupElement("article", "tlv-pcard" + (isBench ? " is-bench" : ""));

    const portrait = makeLineupElement("div", "tlv-pcard-photo");
    portrait.innerHTML = TEAM_LINEUP_SILHOUETTE;
    attachLineupKit(portrait, record, !isBench);
    card.appendChild(portrait);

    const plate = makeLineupElement("div", "tlv-pcard-plate");

    const nameRow = makeLineupElement("div", "tlv-pcard-namerow");
    const name = makeLineupElement("strong", "tlv-pcard-name", nameText);
    name.title = String(record.full_name || nameText);
    nameRow.appendChild(name);

    const marker = buildLineupMarker(record);
    if (marker) nameRow.appendChild(marker);
    plate.appendChild(nameRow);

    const metaRow = makeLineupElement("div", "tlv-pcard-meta");
    const badge = createLineupBadge(club);
    if (badge) metaRow.appendChild(badge);

    if (isBench) {
        const position = makeLineupElement(
            "span",
            "tlv-pcard-position",
            record.position_short || record.position_name || "—"
        );
        if (record.position_name) position.title = String(record.position_name);
        metaRow.appendChild(position);
    } else {
        metaRow.appendChild(makeLineupElement(
            "span",
            "tlv-pcard-club",
            club.short_name || club.name || "Club"
        ));
    }
    plate.appendChild(metaRow);

    const stats = makeLineupElement("div", "tlv-pcard-stats");
    const points = makeLineupElement("span", "tlv-pcard-stat");
    points.appendChild(makeLineupElement("strong", "", formatLineupStat(record.points)));
    points.appendChild(makeLineupElement("small", "", "PTS"));
    points.title = record.is_captain
        ? "Official raw FPL points; the captain multiplier is not included."
        : "Official FPL points";
    if (record.is_captain) {
        points.appendChild(makeLineupElement(
            "span",
            "tlv-sr-only",
            "Official raw points; captain multiplier not included."
        ));
    }
    stats.appendChild(points);

    const minutes = makeLineupElement("span", "tlv-pcard-stat");
    minutes.appendChild(makeLineupElement("strong", "", formatLineupStat(record.minutes)));
    minutes.appendChild(makeLineupElement("small", "", "MIN"));
    minutes.title = "Official FPL minutes played";
    stats.appendChild(minutes);
    plate.appendChild(stats);

    card.appendChild(plate);
    return card;
}

function buildLineupPitch(xi, formation) {
    const pitch = makeLineupElement("div", "tlv-pitch");
    pitch.setAttribute("role", "group");
    pitch.setAttribute(
        "aria-label",
        `Starting XI pitch${formation ? `, formation ${formation}` : ""}`
    );

    const markings = makeLineupElement("div", "tlv-pitch-markings");
    markings.setAttribute("aria-hidden", "true");
    ["outer", "half", "circle", "spot-top", "spot-bottom", "box-top", "box-bottom", "goal-top", "goal-bottom"]
        .forEach(mark => markings.appendChild(makeLineupElement("span", `tlv-mark is-${mark}`)));
    pitch.appendChild(markings);

    const rows = makeLineupElement("div", "tlv-pitch-rows");
    const lineKeys = ["GKP", "DEF", "MID", "FWD"];
    const lines = new Map(lineKeys.map(key => [key, []]));
    const ungrouped = [];

    xi.forEach(player => {
        const key = String(player && player.position_short || "").toUpperCase();
        if (lines.has(key)) lines.get(key).push(player);
        else ungrouped.push(player);
    });

    lineKeys.forEach(key => {
        const players = lines.get(key);
        if (!players.length) return;

        const row = makeLineupElement("div", "tlv-pitch-row");
        row.dataset.line = key;
        if (key === "GKP") row.classList.add("is-keeper");
        players.forEach(player => row.appendChild(buildLineupPitchCard(player)));
        rows.appendChild(row);
    });

    if (ungrouped.length) {
        const row = makeLineupElement("div", "tlv-pitch-row");
        row.dataset.line = "OTHER";
        ungrouped.forEach(player => row.appendChild(buildLineupPitchCard(player)));
        rows.appendChild(row);
    }

    pitch.appendChild(rows);
    return pitch;
}

function renderLineupWarnings(warnings) {
    const list = (warnings || []).filter(item => typeof item === "string" && item.trim());
    if (!list.length) return null;

    const section = makeLineupElement("section", "tlv-warnings");
    section.appendChild(makeLineupElement("h3", "", "Data notes"));
    const ul = document.createElement("ul");
    list.forEach(item => ul.appendChild(makeLineupElement("li", "", item)));
    section.appendChild(ul);
    return section;
}

function renderTeamLineup(participant, data) {
    const body = teamLineupState.body;
    if (!body) return;

    const teamName = data.entry && data.entry.team_name
        ? String(data.entry.team_name)
        : "Team name unavailable";
    setLineupHeader(participant.name, teamName);

    const final = data.final === true || String(data.status || "").toUpperCase() === "FINAL";
    const xi = Array.isArray(data.xi) ? data.xi : [];
    const bench = Array.isArray(data.bench) ? data.bench : [];

    setLineupStatus(
        final ? "FINAL" : "PROVISIONAL",
        final ? "final" : "provisional"
    );

    const meta = [];
    if (data.gw !== null && data.gw !== undefined) meta.push(`GW ${data.gw}`);
    if (data.formation) meta.push(String(data.formation));
    const chipLabel = getLineupChipLabel(data.chip);
    if (chipLabel) meta.push(chipLabel);
    const updatedAt = formatLineupTime(data.updated_at);
    if (updatedAt) meta.push(`Updated ${updatedAt}`);
    if (data.stale) meta.push("Cached data");
    setLineupMeta(meta);

    const fragment = document.createDocumentFragment();

    fragment.appendChild(makeLineupElement(
        "p",
        "tlv-banner " + (final ? "is-final" : "is-provisional"),
        final
            ? "FINAL — FPL has checked this gameweek."
            : "PROVISIONAL — FPL has not finalised this gameweek. Points, bonus and automatic substitutions may still change."
    ));

    const xiSection = makeLineupElement("section", "tlv-squad tlv-pitch-squad");
    const xiHead = makeLineupElement("div", "tlv-squad-head");
    xiHead.appendChild(makeLineupElement("h3", "", "Starting XI"));
    const xiSummary = [`${xi.length} players`];
    if (data.formation) xiSummary.push(String(data.formation));
    if (chipLabel) xiSummary.push(chipLabel);
    xiHead.appendChild(makeLineupElement("span", "", xiSummary.join(" · ")));
    xiSection.appendChild(xiHead);

    xiSection.appendChild(buildLineupPitch(xi, data.formation));
    fragment.appendChild(xiSection);

    const benchSection = makeLineupElement("section", "tlv-squad tlv-bench");
    const benchHead = makeLineupElement("div", "tlv-squad-head");
    benchHead.appendChild(makeLineupElement("h3", "", "Bench"));
    benchHead.appendChild(makeLineupElement("span", "", `${bench.length} players · not counted in the tournament LIVE SCORE`));
    benchSection.appendChild(benchHead);

    const benchGrid = makeLineupElement("div", "tlv-bench-grid");
    bench.forEach(player => benchGrid.appendChild(buildLineupPitchCard(player, { bench: true })));
    benchSection.appendChild(benchGrid);
    fragment.appendChild(benchSection);

    const warnings = renderLineupWarnings(data.warnings);
    if (warnings) fragment.appendChild(warnings);

    body.setAttribute("aria-busy", "false");
    body.replaceChildren(fragment);
    announceLineup(
        `${participant.name}: ${teamName}. ${xi.length} starters${data.formation ? ` in a ${data.formation} formation` : ""}, ${bench.length} bench players.`
    );
}

function renderLineupLoading(participant) {
    const body = teamLineupState.body;
    if (!body) return;

    setLineupStatus("LOADING", "loading");
    setLineupMeta([]);
    body.setAttribute("aria-busy", "true");

    const wrap = makeLineupElement("div", "tlv-loading");
    const spinner = makeLineupElement("span", "tlv-spinner");
    spinner.setAttribute("aria-hidden", "true");
    wrap.appendChild(spinner);
    wrap.appendChild(makeLineupElement("p", "tlv-loading-text", "Loading FPL lineup…"));
    body.replaceChildren(wrap);
    announceLineup(`Loading FPL lineup for ${participant.name}.`);
}

function renderLineupProblem(options) {
    const body = teamLineupState.body;
    if (!body) return;

    setLineupStatus(options.status, options.tone || "unknown");
    setLineupMeta([]);
    body.setAttribute("aria-busy", "false");

    const wrap = makeLineupElement("div", "tlv-state " + (options.className || ""));
    wrap.appendChild(makeLineupElement("h3", "", options.title));
    wrap.appendChild(makeLineupElement("p", "", options.message));
    if (options.detail) {
        wrap.appendChild(makeLineupElement("p", "tlv-state-detail", options.detail));
    }

    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "tlv-retry";
    retry.dataset.tlvRetry = "true";
    retry.textContent = "Try again";
    wrap.appendChild(retry);

    body.replaceChildren(wrap);
    announceLineup(options.announcement || options.title);
}

async function loadTeamLineup(playerId) {
    const participant = getPlayerById(playerId);
    if (!participant || !teamLineupState.dialog) return;

    teamLineupState.playerId = playerId;
    const requestId = ++teamLineupState.requestId;

    if (teamLineupState.controller) teamLineupState.controller.abort();
    const controller = new AbortController();
    teamLineupState.controller = controller;
    let timedOut = false;
    const timeoutId = setTimeout(() => {
        timedOut = true;
        controller.abort();
    }, TEAM_LINEUP_TIMEOUT_MS);

    setLineupHeader(participant.name, "Loading FPL team…");
    renderLineupLoading(participant);

    try {
        const response = await fetch(
            `${TEAM_LINEUP_ENDPOINT}?player=${encodeURIComponent(playerId)}`,
            {
                headers: { Accept: "application/json" },
                signal: controller.signal
            }
        );

        let payload = null;
        try {
            payload = await response.json();
        } catch (error) {
            payload = null;
        }

        if (requestId !== teamLineupState.requestId) return;

        if (!response.ok || !payload || payload.ok !== true) {
            const errorCode = payload && payload.error ? String(payload.error) : "";
            if (response.status === 404 || errorCode === "picks_unavailable") {
                setLineupHeader(participant.name, "Team name unavailable");
                renderLineupProblem({
                    status: "UNAVAILABLE",
                    tone: "unavailable",
                    className: "is-unavailable",
                    title: "Lineup unavailable",
                    message: "FPL has not published a lineup for this gameweek yet. Please try again later.",
                    detail: errorCode ? `Reference: ${errorCode}` : `Reference: HTTP ${response.status}`,
                    announcement: `Lineup unavailable for ${participant.name}.`
                });
                return;
            }

            setLineupHeader(participant.name, "Team name unavailable");
            renderLineupProblem({
                status: "ERROR",
                tone: "error",
                className: "is-error",
                title: "Could not load this lineup",
                message: "The lineup request failed. Check your connection and try again.",
                detail: errorCode ? `Reference: ${errorCode}` : `Reference: HTTP ${response.status}`,
                announcement: `Could not load the lineup for ${participant.name}.`
            });
            return;
        }

        const xi = Array.isArray(payload.xi) ? payload.xi : [];
        const bench = Array.isArray(payload.bench) ? payload.bench : [];

        if (!xi.length && !bench.length) {
            setLineupHeader(
                participant.name,
                payload.entry && payload.entry.team_name ? String(payload.entry.team_name) : "Team name unavailable"
            );
            renderLineupProblem({
                status: "EMPTY",
                tone: "unavailable",
                className: "is-unavailable",
                title: "No lineup available",
                message: "This team has no published picks for the current gameweek.",
                detail: "",
                announcement: `No lineup available for ${participant.name}.`
            });
            return;
        }

        renderTeamLineup(participant, payload);
    } catch (error) {
        if (error && error.name === "AbortError") {
            if (!timedOut) return;
            if (requestId !== teamLineupState.requestId) return;

            setLineupHeader(participant.name, "Team name unavailable");
            renderLineupProblem({
                status: "TIMEOUT",
                tone: "error",
                className: "is-error",
                title: "Request timed out",
                message: "The lineup request took too long to respond. Check your connection and try again.",
                detail: "Reference: timeout",
                announcement: `The lineup request for ${participant.name} timed out.`
            });
            return;
        }
        if (requestId !== teamLineupState.requestId) return;

        setLineupHeader(participant.name, "Team name unavailable");
        renderLineupProblem({
            status: "ERROR",
            tone: "error",
            className: "is-error",
            title: "Could not load this lineup",
            message: "The lineup request failed. Check your connection and try again.",
            detail: "Reference: network_error",
            announcement: `Could not load the lineup for ${participant.name}.`
        });
    } finally {
        clearTimeout(timeoutId);
        if (requestId === teamLineupState.requestId) {
            teamLineupState.controller = null;
            if (teamLineupState.body) teamLineupState.body.setAttribute("aria-busy", "false");
        }
    }
}

function openTeamLineup(playerId, trigger) {
    const dialog = teamLineupState.dialog;
    const participant = getPlayerById(playerId);
    if (!dialog || !participant) return;

    teamLineupState.lastTrigger = trigger || null;

    if (!dialog.open) {
        dialog.showModal();
        document.body.classList.add("tlv-modal-open");
    }

    setLineupHeader(participant.name, "Loading FPL team…");
    if (teamLineupState.closeButton) {
        teamLineupState.closeButton.focus({ preventScroll: true });
    }
    loadTeamLineup(playerId);
}

function handleLineupTriggerClick(event) {
    const target = event.target instanceof Element ? event.target : null;
    const trigger = target ? target.closest(".match-name-trigger") : null;
    if (!trigger) return;

    const playerId = Number(trigger.dataset.lineupPlayer);
    if (!Number.isInteger(playerId) || playerId < 1 || playerId > 24) return;

    event.preventDefault();
    openTeamLineup(playerId, trigger);
}

function handleLineupClose() {
    // The close event fires asynchronously; if the dialog was reopened in the
    // meantime this close belongs to the previous open and must not cancel it.
    if (teamLineupState.dialog && teamLineupState.dialog.open) return;

    if (teamLineupState.controller) {
        teamLineupState.controller.abort();
        teamLineupState.controller = null;
    }
    teamLineupState.requestId += 1;
    document.body.classList.remove("tlv-modal-open");
    if (teamLineupState.body) teamLineupState.body.setAttribute("aria-busy", "false");

    const trigger = teamLineupState.lastTrigger;
    const playerId = teamLineupState.playerId;

    if (trigger && trigger.isConnected) {
        trigger.focus({ preventScroll: true });
    } else if (playerId !== null) {
        const fallback = document.querySelector(
            `#page-matchups .match-player[data-player-id="${Number(playerId)}"] .match-name-trigger`
        );
        if (fallback) fallback.focus({ preventScroll: true });
    }

    teamLineupState.playerId = null;
    teamLineupState.lastTrigger = null;
}

function closeTeamLineup() {
    const dialog = teamLineupState.dialog;
    if (dialog && dialog.open) {
        dialog.close();
    } else {
        document.body.classList.remove("tlv-modal-open");
    }
}

function initTeamLineupViewer() {
    if (teamLineupState.initialized) return;

    const dialog = document.getElementById("team-lineup-dialog");
    const matchups = document.getElementById("page-matchups");
    const body = document.getElementById("tlv-body");
    const participantEl = document.getElementById("tlv-participant-name");
    const teamEl = document.getElementById("tlv-team-name");
    const statusEl = document.getElementById("tlv-status");
    const metaEl = document.getElementById("tlv-meta");
    const announcer = document.getElementById("tlv-announcer");
    const closeButton = document.getElementById("tlv-close");

    if (!dialog || !matchups || !body || !participantEl || !teamEl || !statusEl || !closeButton) {
        console.warn("Team lineup viewer markup is incomplete.");
        return;
    }

    teamLineupState.dialog = dialog;
    teamLineupState.body = body;
    teamLineupState.participantEl = participantEl;
    teamLineupState.teamEl = teamEl;
    teamLineupState.statusEl = statusEl;
    teamLineupState.metaEl = metaEl;
    teamLineupState.announcer = announcer;
    teamLineupState.closeButton = closeButton;

    closeButton.addEventListener("click", closeTeamLineup);

    dialog.addEventListener("cancel", event => {
        event.preventDefault();
        closeTeamLineup();
    });

    dialog.addEventListener("click", event => {
        if (event.target === dialog) closeTeamLineup();
    });

    dialog.addEventListener("close", handleLineupClose);

    body.addEventListener("click", event => {
        const target = event.target instanceof Element ? event.target : null;
        const retry = target ? target.closest("[data-tlv-retry]") : null;
        if (!retry) return;
        event.preventDefault();
        if (teamLineupState.playerId !== null) {
            loadTeamLineup(teamLineupState.playerId);
            if (teamLineupState.closeButton) {
                teamLineupState.closeButton.focus({ preventScroll: true });
            }
        }
    });

    // Capture phase keeps the delegated trigger reliable even if an inner
    // match-card control stops bubbling before the page handler sees it.
    matchups.addEventListener("click", handleLineupTriggerClick, true);

    teamLineupState.initialized = true;
    console.log("Team lineup viewer ready.");
}

// ---------------------------------------------------------
// 9. STARTUP
// ---------------------------------------------------------

document.addEventListener("DOMContentLoaded", async () => {
    console.log("THE LAST OF FPL: script.js started.");

    initPlayerSearch();

    await loadPlayersFromSupabase();

    const gameweeks = await loadGameweeksFromSupabase();
    currentGameweek = pickCurrentGameweek(gameweeks || []);
    latestCompletedGameweek = pickLatestCompletedGameweek(gameweeks || []);

    publishDebugState();

    if (latestCompletedGameweek) {
        await loadGameweekPoints(latestCompletedGameweek);
    }

    if (currentGameweek) {
        await loadCurrentGameweekMatches();
    }

    // P25: load the live public Forest cohort before the sync/render pass so
    // dashboard, SURVIVAL and the CF layer bind the same validated data.
    window.__forestPublicReady = loadForestPublic();
    await window.__forestPublicReady;
    if (window.__cfRefresh) {
        try { window.__cfRefresh(); } catch (error) { console.error("CF refresh after Forest load failed:", error); }
    }

    // P5: Load Forest matches for Match Center & Match History
    window.__forestMatchesReady = loadForestMatches();
    await window.__forestMatchesReady;

    syncPageLabels();
    syncPointsNote();
    filterStandings();
    renderInfected();
    syncJourneyLedger();
    renderMatchups();

    initTeamLineupViewer();
    startLiveScores();

    publishDebugState();

    console.log("THE LAST OF FPL: initialization finished.", {
        gameweek: currentGameweek ? currentGameweek.gw_number : null,
        pointsGameweek: gwPointsGameweek ? gwPointsGameweek.gw_number : null,
        players: roster.length,
        matches: currentMatches.length,
        bye: currentGameweekBye ? currentGameweekBye.player_id : null
    });
});

// Public functions for existing HTML onclick handlers.
window.switchTab = switchTab;
window.filterStandings = filterStandings;
window.renderMatchups = renderMatchups;
window.loadCurrentMatches = loadCurrentGameweekMatches;
window.syncJourneyLedger = syncJourneyLedger;
window.getForestMatchData = getForestMatchData;
window.currentMatches = currentMatches;
window.roster = roster;
