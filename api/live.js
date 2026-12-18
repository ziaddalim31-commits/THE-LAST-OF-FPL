"use strict";

require("./_lib/env").requireAppEnv(process.env, { requireSupabase: false });

// THE LAST OF FPL — Live Match Centre, Phase 1A
// Read-only proxy for Fantasy Premier League. Any valid gameweek 1–38.
// No Supabase client, no credentials, no writes of any kind.

const FPL_LINKS = require("../data/fpl-links.json");
const { getPenaltyScorerElementIds } = require("./_lib/forest/penalty-events");

const GW_MIN = 1;
const GW_MAX = 38;
const FPL_BASE = "https://fantasy.premierleague.com/api";
const LIVE_TTL_MS = 20 * 1000;
const PICKS_TTL_MS = 30 * 1000;
const EVENTS_TTL_MS = 10 * 60 * 1000;
const ELEMENT_TYPES_TTL_MS = 10 * 60 * 1000;
const BOOTSTRAP_TTL_MS = 60 * 60 * 1000;
const FETCH_TIMEOUT_MS = 6000;
const TOTAL_BUDGET_MS = 50000;
const PICK_CONCURRENCY = 4;
const PICK_GAP_MS = 180;

const cache = {
    live: new Map(),
    picks: new Map(),
    events: { at: 0, data: null },
    elementTypes: { at: 0, data: null },
    bootstrap: { at: 0, data: null },
    snapshots: new Map()
};

const USER_AGENT =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126 Safari/537.36";

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

async function fplFetch(path, deadline) {
    const remaining = Math.max(0, deadline - Date.now());
    if (remaining < 400) return { ok: false, status: 0, error: "budget_exhausted" };

    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), Math.min(FETCH_TIMEOUT_MS, remaining));

    try {
        const response = await fetch(FPL_BASE + path, {
            headers: {
                "User-Agent": USER_AGENT,
                Accept: "application/json",
                Referer: "https://fantasy.premierleague.com/"
            },
            signal: controller.signal
        });

        if (response.status === 429) return { ok: false, status: 429, error: "rate_limited" };
        if (!response.ok) return { ok: false, status: response.status, error: "http_" + response.status };

        return { ok: true, status: response.status, data: await response.json() };
    } catch (error) {
        const reason = error && error.name === "AbortError" ? "timeout" : "network";
        return { ok: false, status: 0, error: reason };
    } finally {
        clearTimeout(timer);
    }
}

function parseGameweek(value) {
    if (value === null || value === undefined) return null;

    const text = String(value).trim();
    if (!text) return null;

    const numeric = Number(text);
    if (!Number.isInteger(numeric) || numeric < GW_MIN || numeric > GW_MAX) {
        return NaN;
    }

    return numeric;
}

async function getEvents(deadline) {
    const now = Date.now();
    if (cache.events.data && now - cache.events.at < EVENTS_TTL_MS) {
        return { ok: true, data: cache.events.data, stale: false };
    }

    const result = await fplFetch("/events/", deadline);
    if (!result.ok) {
        if (cache.events.data) return { ok: true, data: cache.events.data, stale: true };
        return result;
    }

    const data = Array.isArray(result.data) ? result.data : [];
    cache.events = { at: now, data };
    return { ok: true, data, stale: false };
}

function chooseCurrentEvent(events) {
    if (!Array.isArray(events) || events.length === 0) return null;

    return (
        events.find(event => event.is_current === true) ||
        events.find(event => event.is_next === true) ||
        events.filter(event => event.finished === false).sort((a, b) => a.id - b.id)[0] ||
        events.slice().sort((a, b) => b.id - a.id)[0] ||
        null
    );
}

async function getElementTypes(deadline) {
    const now = Date.now();
    if (cache.elementTypes.data && now - cache.elementTypes.at < ELEMENT_TYPES_TTL_MS) {
        return {
            ok: true,
            types: cache.elementTypes.data.types,
            names: cache.elementTypes.data.names,
            photos: cache.elementTypes.data.photos,
            stale: false
        };
    }
    const result = await fplFetch("/bootstrap-static/", deadline);
    if (!result.ok) {
        if (cache.elementTypes.data) {
            return {
                ok: true,
                types: cache.elementTypes.data.types,
                names: cache.elementTypes.data.names,
                photos: cache.elementTypes.data.photos,
                stale: true
            };
        }
        return result;
    }
    const types = new Map();
    const names = new Map();
    const photos = new Map();
    for (const player of result.data.elements || []) {
        const id = Number(player.id);
        const type = Number(player.element_type);
        if (Number.isInteger(id) && id > 0 && type >= 1 && type <= 4) {
            types.set(id, type);
            const name = String(player.web_name || [player.first_name, player.second_name].filter(Boolean).join(" ")).trim();
            if (name) names.set(id, name);
            const code = Number(player.code);
            if (Number.isInteger(code) && code > 0) {
                photos.set(id, `https://resources.premierleague.com/premierleague/photos/players/110x140/p${code}.png`);
            }
        }
    }
    if (!types.size) return { ok: false, error: "element_types_unavailable" };
    cache.elementTypes = { at: now, data: { types, names, photos } };
    return { ok: true, types, names, photos, stale: false };
}

async function getFixtures(gw, deadline) {
    const result = await fplFetch(`/fixtures/?event=${gw}`, deadline);
    if (!result.ok) return result;
    if (!Array.isArray(result.data) || result.data.length === 0) {
        return { ok: false, status: 502, error: "fixtures_unavailable" };
    }
    const unfinished = result.data.filter(fixture => fixture.finished !== true);
    return {
        ok: true,
        count: result.data.length,
        finished: unfinished.length === 0,
        unfinished_count: unfinished.length,
        fixtures: result.data
    };
}

async function getBootstrap(deadline) {
    const now = Date.now();
    if (cache.bootstrap.data && now - cache.bootstrap.at < BOOTSTRAP_TTL_MS) {
        return { ok: true, data: cache.bootstrap.data, stale: false };
    }
    const result = await fplFetch("/bootstrap-static/", deadline);
    if (!result.ok) {
        if (cache.bootstrap.data) return { ok: true, data: cache.bootstrap.data, stale: true };
        return result;
    }
    if (!Array.isArray(result.data.teams) || !Array.isArray(result.data.elements)) {
        return { ok: false, status: 502, error: "bootstrap_metadata_invalid" };
    }
    cache.bootstrap = { at: now, data: { teams: result.data.teams, elements: result.data.elements } };
    return { ok: true, data: cache.bootstrap.data, stale: false };
}

async function getLiveElements(gw, deadline) {
    const now = Date.now();
    const cached = cache.live.get(gw);
    if (cached && now - cached.at < LIVE_TTL_MS) {
        return { ok: true, elements: cached.elements, at: cached.at, stale: false };
    }

    const result = await fplFetch(`/event/${gw}/live/`, deadline);
    if (!result.ok) {
        if (cached) {
            return { ok: true, elements: cached.elements, at: cached.at, stale: true };
        }
        return result;
    }

    const elements = new Map();
    for (const row of result.data.elements || []) {
        const stats = row.stats || {};
        elements.set(row.id, {
            points: Number(stats.total_points) || 0,
            minutes: Number(stats.minutes) || 0,
            stats
        });
    }

    cache.live.set(gw, { at: now, elements });
    return { ok: true, elements, at: now, stale: false };
}

async function getPicks(entryId, gw, deadline) {
    const key = `${entryId}:${gw}`;
    const cached = cache.picks.get(key);
    if (cached && Date.now() - cached.at < PICKS_TTL_MS) {
        return { ok: true, data: cached.data, stale: false };
    }

    const result = await fplFetch(`/entry/${entryId}/event/${gw}/picks/`, deadline);
    if (!result.ok) {
        if (cached) return { ok: true, data: cached.data, stale: true };
        return result;
    }

    cache.picks.set(key, { at: Date.now(), data: result.data });
    return { ok: true, data: result.data, stale: false };
}

async function getAllPicks(entryIds, gw, deadline) {
    const results = new Map();
    const queue = entryIds.slice();

    const workers = Array.from({ length: Math.min(PICK_CONCURRENCY, queue.length) }, async () => {
        while (queue.length) {
            const entryId = queue.shift();
            results.set(entryId, await getPicks(entryId, gw, deadline));
            await sleep(PICK_GAP_MS);
        }
    });

    await Promise.all(workers);
    return results;
}

function scoreEntry(picksPayload, elements, elementTypes, applyAutosubs) {
    const picks = picksPayload && Array.isArray(picksPayload.picks) ? picksPayload.picks : null;
    if (!picks) return { points: null, onField: 0, cost: 0, error: "picks_unavailable" };

    let total = 0;
    let onField = 0;
    let missing = 0;
    let viceCaptainPoints = null;
    const benchPoints = [];
    const ordered = picks.slice().sort((a, b) => Number(a.position) - Number(b.position));
    const starters = ordered.filter(pick => Number(pick.position) >= 1 && Number(pick.position) <= 11);
    const bench = ordered.filter(pick => Number(pick.position) >= 12 && Number(pick.position) <= 15);
    const substitutions = [];
    let autosubsCalculated = false;

    for (const pick of ordered) {
        const position = Number(pick.position);
        if (!Number.isFinite(position) || position < 1) continue;
        const element = elements.get(Number(pick.element)) || null;
        if (pick.is_vice_captain) viceCaptainPoints = element ? element.points : null;
        if (position > 11) benchPoints.push(element ? element.points : null);
        else if (!element) missing += 1;
    }

    if (applyAutosubs && elementTypes instanceof Map && starters.length === 11 && bench.length === 4 && ordered.every(pick => elementTypes.has(Number(pick.element)))) {
        const typeOf = pick => elementTypes.get(Number(pick.element)) || 0;
        const minutesOf = pick => Number(elements.get(Number(pick.element))?.minutes) || 0;
        const actual = starters.map(pick => ({ pick }));
        const usedBench = new Set();

        const formationIsValid = lineup => {
            const counts = { 2: 0, 3: 0, 4: 0 };
            for (const item of lineup) {
                const type = typeOf(item.pick);
                if (type >= 2 && type <= 4) counts[type]++;
            }
            return counts[2] >= 3 && counts[2] <= 5 &&
                counts[3] >= 2 && counts[3] <= 5 &&
                counts[4] >= 1 && counts[4] <= 3;
        };

        const startingKeeper = actual.find(item => typeOf(item.pick) === 1);
        const benchKeeper = bench.find(pick => typeOf(pick) === 1);
        if (startingKeeper && minutesOf(startingKeeper.pick) === 0 &&
            benchKeeper && minutesOf(benchKeeper) > 0) {
            const outId = Number(startingKeeper.pick.element);
            startingKeeper.pick = benchKeeper;
            usedBench.add(Number(benchKeeper.element));
            substitutions.push({ out: outId, in: Number(benchKeeper.element) });
        }

        const outfieldBench = bench.filter(pick => typeOf(pick) >= 2 && typeOf(pick) <= 4);
        // FPL processes outfield substitutes in the bench order (position 13 to 15).
        for (const substitute of outfieldBench) {
            const substituteId = Number(substitute.element);
            if (usedBench.has(substituteId) || minutesOf(substitute) <= 0) continue;
            const absentOutfield = actual
                .filter(item => typeOf(item.pick) >= 2 && typeOf(item.pick) <= 4 && minutesOf(item.pick) === 0)
                .sort((a, b) => Number(a.pick.position) - Number(b.pick.position));
            for (const absent of absentOutfield) {
                const previousPick = absent.pick;
                absent.pick = substitute;
                if (formationIsValid(actual)) {
                    usedBench.add(substituteId);
                    substitutions.push({ out: Number(previousPick.element), in: substituteId });
                    break;
                }
                absent.pick = previousPick;
            }
        }

        // Wait for every fixture to finish before applying substitutions.
        // Keep the tournament's existing x2 captain cap and transfer-hit rules.
        const captain = starters.find(pick => pick.is_captain === true);
        const viceCaptain = starters.find(pick => pick.is_vice_captain === true);
        const captainPlayed = Boolean(captain && minutesOf(captain) > 0);
        const vicePlayed = Boolean(viceCaptain && minutesOf(viceCaptain) > 0);
        const captaincyId = captainPlayed
            ? Number(captain.element)
            : (vicePlayed ? Number(viceCaptain.element) : null);

        total = 0;
        onField = 0;
        for (const item of actual) {
            const element = elements.get(Number(item.pick.element)) || null;
            if (!element) {
                missing += 1;
                continue;
            }
            const multiplier = captaincyId !== null && Number(item.pick.element) === captaincyId ? 2 : 1;
            total += element.points * multiplier;
            if (minutesOf(item.pick) > 0) onField++;
        }
        autosubsCalculated = true;
    } else {
        for (const pick of starters) {
            const element = elements.get(Number(pick.element)) || null;
            if (!element) continue;
            const multiplier = Math.min(Number(pick.multiplier) || 0, 2);
            if (multiplier <= 0) continue;
            total += element.points * multiplier;
            onField += 1;
        }
    }

    if (missing > 0) {
        return {
            points: null, onField, cost: 0, error: "element_missing",
            vice_captain_points: viceCaptainPoints,
            bench_points: benchPoints.length === 4 ? benchPoints : null,
            autosubs_calculated: autosubsCalculated,
            autosubs: substitutions
        };
    }

    const history = picksPayload.entry_history || null;
    const rawCost = history ? Number(history.event_transfers_cost) : 0;
    const cost = Number.isFinite(rawCost) && rawCost > 0 ? rawCost : 0;

    return {
        points: total - cost,
        onField,
        cost,
        error: null,
        vice_captain_points: viceCaptainPoints,
        bench_points: benchPoints.length === 4 ? benchPoints : null,
        autosubs_calculated: autosubsCalculated,
        autosubs: substitutions
    };
}

function deriveStatus(event) {
    if (!event) return "UNKNOWN";
    if (event.finished && event.data_checked) return "FINAL";
    if (event.finished) return "CHECKING";
    if (event.is_current) return "LIVE";
    return "UPCOMING";
}

function send(res, status, body, cacheControl) {
    res.statusCode = status;
    res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setHeader("Cache-Control", cacheControl || "no-store");
    res.end(JSON.stringify(body));
}


/*
 * Primary deployment fallback:
 * The thelastoffpl.com Vercel project can occasionally receive HTTP 403
 * from the official FPL API while the paired deployment remains healthy.
 * Reuse the same read-only Live Score API from the paired Vercel project.
 * This does not write to Supabase or alter tournament data/rules.
 */
const LIVE_SCORE_FALLBACK_BASE =
    "https://the-last-of-fpl-ziaddalim31-6097.vercel.app/api/live";

async function getFallbackLivePayload(gw) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 6500);

    try {
        const url = new URL(LIVE_SCORE_FALLBACK_BASE);
        url.searchParams.set("gw", String(gw));

        const response = await fetch(url.toString(), {
            method: "GET",
            headers: { Accept: "application/json" },
            signal: controller.signal
        });

        if (!response.ok) return null;

        const payload = await response.json();
        if (
            !payload ||
            payload.ok !== true ||
            Number(payload.gw) !== Number(gw) ||
            !payload.players ||
            typeof payload.players !== "object"
        ) {
            return null;
        }

        return payload;
    } catch (error) {
        return null;
    } finally {
        clearTimeout(timer);
    }
}

module.exports = async function handler(req, res) {
    if (!req || (req.method && String(req.method).toUpperCase() !== "GET")) {
        return send(res, 405, { ok: false, error: "method_not_allowed" });
    }

    let requestedGw = null;
    try {
        const url = new URL(req.url || "/api/live", "http://localhost");
        requestedGw = url.searchParams.get("gw");
    } catch (error) {
        requestedGw = null;
    }

    const gwParam = parseGameweek(requestedGw);
    if (Number.isNaN(gwParam)) {
        return send(res, 400, {
            ok: false,
            error: "invalid_gameweek",
            detail: `Gameweek must be an integer between ${GW_MIN} and ${GW_MAX}.`
        });
    }

    if (!FPL_LINKS || typeof FPL_LINKS !== "object") {
        return send(res, 500, { ok: false, error: "mapping_unavailable" });
    }

    const deadline = Date.now() + TOTAL_BUDGET_MS;

    const eventsResult = await getEvents(deadline);
    let event = null;
    let gw = gwParam;

    if (gw === null) {
        if (!eventsResult.ok) {
            return send(res, 503, {
                ok: false,
                error: "gameweek_unavailable",
                detail: eventsResult.error || "unknown"
            });
        }

        event = chooseCurrentEvent(eventsResult.data);
        if (!event) {
            return send(res, 503, { ok: false, error: "gameweek_not_found" });
        }

        gw = event.id;
    } else if (eventsResult.ok) {
        event = eventsResult.data.find(item => Number(item.id) === gw) || null;

        if (!event) {
            return send(res, 404, { ok: false, error: "gameweek_not_found", gw });
        }
    }

    const liveResult = await getLiveElements(gw, deadline);

    if (!liveResult.ok) {
        const fallbackPayload = await getFallbackLivePayload(gw);

        if (fallbackPayload) {
            return send(res, 200, {
                ...fallbackPayload,
                fallback_source: "paired_vercel_deployment"
            }, "public, s-maxage=20, stale-while-revalidate=40");
        }

        return send(res, 503, {
            ok: false,
            error: "live_data_unavailable",
            detail: liveResult.error || "unknown",
            gw
        });
    }

    const fixturesResult = await getFixtures(gw, deadline);
    const elementTypesResult = event && event.finished === true
        ? await getElementTypes(deadline)
        : { ok: false, error: "gameweek_not_finished" };
    let stale = Boolean(liveResult.stale || eventsResult.stale);
    if (elementTypesResult.stale) stale = true;
    const autosubsReady = Boolean(
        event && event.finished === true &&
        fixturesResult.ok && fixturesResult.finished &&
        elementTypesResult.ok
    );

    const entries = Object.keys(FPL_LINKS).map(playerId => ({
        playerId,
        entryId: FPL_LINKS[playerId]
    }));

    const picksResults = await getAllPicks(
        entries.map(entry => entry.entryId),
        gw,
        deadline
    );

    const players = {};

    for (const { playerId, entryId } of entries) {
        const picksResult = picksResults.get(entryId);

        if (!picksResult || !picksResult.ok) {
            players[playerId] = {
                fpl_entry_id: entryId,
                points: null,
                error: picksResult ? picksResult.error || "picks_unavailable" : "picks_unavailable"
            };
            continue;
        }

        if (picksResult.stale) stale = true;
        const score = scoreEntry(picksResult.data, liveResult.elements, elementTypesResult.types, autosubsReady);
        const challengeLiveElements = {};
        const challengeElementTypes = {};
        const challengeElementNames = {};
        const challengeElementPhotos = {};
        const challengePicks = [];
        const sourcePicks = Array.isArray(picksResult.data.picks) ? picksResult.data.picks : [];

        if (elementTypesResult.ok && elementTypesResult.types instanceof Map) {
            for (const pick of sourcePicks) {
                const elementId = Number(pick.element);
                const liveElement = liveResult.elements.get(elementId);
                const elementType = elementTypesResult.types.get(elementId);
                if (!liveElement || !liveElement.stats || !Number.isInteger(elementType)) continue;
                challengeLiveElements[String(elementId)] = { stats: liveElement.stats };
                challengeElementTypes[String(elementId)] = elementType;
                challengeElementNames[String(elementId)] = elementTypesResult.names instanceof Map
                    ? (elementTypesResult.names.get(elementId) || null)
                    : null;
                challengeElementPhotos[String(elementId)] = elementTypesResult.photos instanceof Map
                    ? (elementTypesResult.photos.get(elementId) || null)
                    : null;
                challengePicks.push({ ...pick, element_type: elementType });
            }
        }
        const challengeDataComplete = challengePicks.length === 15;

        players[playerId] = {
            fpl_entry_id: entryId,
            points: score.points,
            on_field: score.onField,
            vice_captain_points: score.vice_captain_points,
            bench_points: score.bench_points,
            autosubs_calculated: score.autosubs_calculated,
            autosubs: score.autosubs,
            challenge_data: challengeDataComplete ? {
                picksPayload: { ...picksResult.data, picks: challengePicks },
                liveElements: challengeLiveElements,
                elementTypes: challengeElementTypes,
                elementNames: challengeElementNames,
                elementPhotos: challengeElementPhotos
            } : null,
            challenge_data_error: challengeDataComplete ? null : "challenge_player_data_incomplete",
            stale: Boolean(picksResult.stale),
            error: score.error
        };
    }

    const final = Boolean(
        event && event.finished && event.data_checked &&
        fixturesResult.ok && fixturesResult.finished
    );
    const status = final
        ? "FINAL"
        : (event && event.finished && event.data_checked) || (event && event.finished)
            ? "CHECKING"
            : deriveStatus(event);

    let penaltySource = {
        verified: false,
        provider: "PREMIER_LEAGUE_MATCH_EVENTS",
        error: "not_required_for_this_gameweek",
        penalty_scorer_element_ids: []
    };
    if (final && gw === 20) {
        const bootstrapResult = await getBootstrap(deadline);
        if (bootstrapResult.ok) {
            penaltySource = await getPenaltyScorerElementIds({
                fixtures: fixturesResult.fixtures,
                teams: bootstrapResult.data.teams,
                elements: bootstrapResult.data.elements,
                deadline
            });
            if (bootstrapResult.stale) {
                penaltySource = { ...penaltySource, verified: false, error: "FPL_BOOTSTRAP_METADATA_STALE" };
            }
        } else {
            penaltySource.error = bootstrapResult.error || "FPL_BOOTSTRAP_METADATA_UNAVAILABLE";
        }
    } else if (gw !== 20) {
        penaltySource = {
            verified: true,
            provider: "NOT_REQUIRED",
            penalty_scorer_element_ids: []
        };
    }

    const eventDeadlines = eventsResult.ok && !eventsResult.stale
        ? eventsResult.data
            .filter(item => Number.isInteger(Number(item.id)) && item.deadline_time)
            .map(item => ({ gw: Number(item.id), deadline_time: item.deadline_time }))
        : [];

    // Preserve the last complete per-player score snapshot when FPL temporarily
    // refuses or times out on individual entry-picks requests. Never replace a
    // valid score with null; label the response stale when any fallback is used.
    const previousSnapshot = cache.snapshots.get(gw) || null;
    let freshPlayerCount = 0;
    for (const player of Object.values(players)) {
        if (player && player.points !== null && player.points !== undefined && Number.isFinite(Number(player.points))) {
            freshPlayerCount += 1;
        }
    }
    if (previousSnapshot) {
        for (const [playerId, player] of Object.entries(players)) {
            const previous = previousSnapshot.players && previousSnapshot.players[playerId];
            const hasFreshScore = player && player.points !== null && player.points !== undefined &&
                Number.isFinite(Number(player.points));
            if (!hasFreshScore && previous && previous.points !== null && previous.points !== undefined &&
                Number.isFinite(Number(previous.points))) {
                players[playerId] = { ...previous, stale: true, fallback: "last_known_good" };
                stale = true;
            }
        }
        if (freshPlayerCount === 0) {
            stale = true;
        }
    }

    const responseUpdatedAt = freshPlayerCount === 0 && previousSnapshot
        ? previousSnapshot.updated_at
        : new Date(liveResult.at).toISOString();

    const responsePayload = {
        ok: true,
        phase: "1A",
        event_deadlines: eventDeadlines,
        event_deadlines_stale: !eventsResult.ok || Boolean(eventsResult.stale),
        gw,
        status,
        final,
        data_checked: Boolean(event && event.data_checked),
        fixtures_finished: Boolean(fixturesResult.ok && fixturesResult.finished),
        fixtures_count: fixturesResult.ok ? fixturesResult.count : null,
        unfinished_fixtures_count: fixturesResult.ok ? fixturesResult.unfinished_count : null,
        fixtures_error: fixturesResult.ok ? null : (fixturesResult.error || "fixtures_unavailable"),
        autosubs_ready: autosubsReady,
        provisional: !final,
        stale,
        updated_at: responseUpdatedAt,
        source: "fantasy.premierleague.com",
        penalty_source: penaltySource,
        players,
        warnings: [
            "Tournament scoring uses the starting XI only; bench points are excluded except for the official tie-break.",
            "Captain multiplier is capped at x2. Bench Boost and Triple Captain bonuses are not applied.",
            "Transfer hits (entry_history.event_transfers_cost) are deducted.",
            ...(autosubsReady
                ? ["Automatic substitutions and vice-captain handover are calculated after all gameweek fixtures finish."]
                : ["Automatic substitutions are intentionally held until every gameweek fixture has finished."]),
            ...(!fixturesResult.ok
                ? ["FPL fixture status is unavailable; the gameweek cannot be finalized."]
                : (!fixturesResult.finished
                    ? ["At least one FPL fixture is not marked finished; results cannot be approved yet."]
                    : [])),
            ...(final ? [] : ["FPL has not marked this gameweek and its fixtures as fully final; results cannot be approved yet."]),
            ...(stale ? ["Some scores are being served from the last known good snapshot while FPL data recovers."] : [])
        ]
    };

    if (freshPlayerCount > 0) {
        cache.snapshots.set(gw, {
            updated_at: responsePayload.updated_at,
            players: responsePayload.players
        });
    }

    send(res, 200, responsePayload, "public, s-maxage=5, stale-while-revalidate=10");
};
