"use strict";

const { buildGameweekPreview } = require("./tournament-engine");
const { generateFixtures, filterPreviousMatchesToChapter, pairKey } = require("./fixture-generator");
const { auditChapterMatchHistory } = require("./chapter-history");

function participantIds(matches, byes) {
    return [...new Set([
        ...matches.flatMap(match => [match.player_a_id, match.player_b_id]),
        ...byes.map(bye => bye.player_id)
    ].map(String))];
}

function normalizeFplEntryId(value) {
    if (value === null || value === undefined || String(value).trim() === "") {
        throw new Error("FPL_MAPPING_INVALID");
    }
    const numeric = Number(value);
    if (!Number.isSafeInteger(numeric) || numeric <= 0) throw new Error("FPL_MAPPING_INVALID");
    return numeric;
}

function validateFplMapping({ players, matches, byes, live, fplLinks }) {
    if (!Array.isArray(players) || !Array.isArray(matches) || !Array.isArray(byes) ||
        !live || !live.players || typeof live.players !== "object" ||
        !fplLinks || typeof fplLinks !== "object") {
        throw new Error("FPL_MAPPING_INPUT_INVALID");
    }

    const playerById = new Map(players.map(player => [String(player.id), player]));
    const participantPlayerIds = participantIds(matches, byes);
    const configuredEntryIds = new Set();
    for (const playerId of Object.keys(fplLinks)) {
        if (!playerById.has(playerId)) throw new Error("FPL_PLAYER_UNKNOWN");
    }
    for (const entryId of Object.values(fplLinks)) {
        const normalized = normalizeFplEntryId(entryId);
        if (configuredEntryIds.has(normalized)) throw new Error("FPL_MAPPING_DUPLICATE");
        configuredEntryIds.add(normalized);
    }
    const participantMapping = {};

    for (const playerId of participantPlayerIds) {
        const player = playerById.get(playerId);
        if (!player || player.is_active === false || Number(player.hearts) <= 0) {
            throw new Error("FPL_PARTICIPANT_NOT_ACTIVE");
        }
        const entryId = fplLinks[playerId];
        if (entryId === null || entryId === undefined || String(entryId).trim() === "") {
            throw new Error("FPL_MAPPING_MISSING");
        }
        const normalizedEntryId = normalizeFplEntryId(entryId);
        const livePlayer = live.players[playerId];
        if (!livePlayer || livePlayer.error) throw new Error("FPL_PLAYER_DATA_MISSING");
        if (normalizeFplEntryId(livePlayer.fpl_entry_id) !== normalizedEntryId) {
            throw new Error("FPL_ENTRY_ID_MISMATCH");
        }
        if (livePlayer.points === null || livePlayer.points === undefined ||
            livePlayer.points === "" || !Number.isFinite(Number(livePlayer.points))) {
            throw new Error("FPL_PLAYER_POINTS_INVALID");
        }
        participantMapping[playerId] = normalizedEntryId;
    }

    // The live endpoint deliberately fetches every configured entry, including
    // inactive tournament players. Allow those known links, but reject records
    // that cannot be reconciled to the configured map.
    for (const [playerId, livePlayer] of Object.entries(live.players)) {
        const entryId = fplLinks[playerId];
        if (entryId === null || entryId === undefined) throw new Error("FPL_PLAYER_UNKNOWN");
        if (!livePlayer || normalizeFplEntryId(livePlayer.fpl_entry_id) !== normalizeFplEntryId(entryId)) {
            throw new Error("FPL_ENTRY_ID_MISMATCH");
        }
    }

    if (Object.keys(participantMapping).length !== participantPlayerIds.length) {
        throw new Error("FPL_COVERAGE_INCOMPLETE");
    }
    return participantMapping;
}

function verifyFixtureSet({ players, fixtures, byePlayerId, previousMatches }) {
    const active = new Set(players
        .filter(player => player && player.is_active !== false && Number(player.hearts) > 0)
        .map(player => String(player.id)));
    const expectedByeCount = active.size % 2;
    if (!Array.isArray(fixtures) || fixtures.length !== Math.floor(active.size / 2)) {
        throw new Error("FIXTURE_COVERAGE_INVALID");
    }
    if ((byePlayerId === null || byePlayerId === undefined ? 0 : 1) !== expectedByeCount) {
        throw new Error("FIXTURE_BYE_COUNT_INVALID");
    }
    const seen = new Set();
    const oldPairs = new Set(previousMatches.map(match => pairKey(match.player_a_id, match.player_b_id)));
    for (const fixture of fixtures) {
        const a = String(fixture.player_a_id);
        const b = String(fixture.player_b_id);
        if (a === b || !active.has(a) || !active.has(b) || seen.has(a) || seen.has(b)) {
            throw new Error("FIXTURE_PARTICIPANT_INVALID");
        }
        if (oldPairs.has(pairKey(a, b))) throw new Error("REMATCH_NOT_ALLOWED");
        seen.add(a);
        seen.add(b);
    }
    if (byePlayerId !== null && byePlayerId !== undefined) {
        const bye = String(byePlayerId);
        if (!active.has(bye) || seen.has(bye)) throw new Error("BYE_PLAYER_NOT_ACTIVE");
        seen.add(bye);
    }
    if (seen.size !== active.size) throw new Error("FIXTURE_COVERAGE_INVALID");
}

function buildAtomicGameweekPreview(input) {
    const {
        gameweek, players, matches, byes, live, fplLinks, gameweeks = [],
        allMatches = [], allByes = [], byePlayerId = null
    } = input || {};
    const fplMapping = validateFplMapping({ players, matches, byes, live, fplLinks });
    if (Number(gameweek.gw_number) < 14 && players.filter(player =>
        player && player.is_active !== false && Number(player.hearts) > 0
    ).length < 2) {
        throw new Error("TERMINAL_TOURNAMENT_REQUIRES_RULES: fewer than two active players remain before GW14; confirmation is blocked without a tournament rule decision");
    }
    const resultsPreview = buildGameweekPreview({ gameweek, players, matches, byes, live });
    let nextFixtures = null;
    let nextByePlayerId = null;

    if (Number(gameweek.gw_number) < 14) {
        const historyAudit = auditChapterMatchHistory({
            gameweeks, matches: allMatches, byes: allByes, players,
            currentGameweek: gameweek,
            throughGameweek: Number(gameweek.gw_number) - 1,
            requiredPlayerIds: players.filter(player => player.is_active !== false && Number(player.hearts) > 0)
                .map(player => player.id)
        });
        if (!historyAudit.ok) throw new Error(`CHAPTER_OPPONENT_HISTORY_FAILED:${historyAudit.code}`);
        const nextNumber = Number(gameweek.gw_number) + 1;
        const nextGameweek = gameweeks.find(row => Number(row.gw_number) === nextNumber) || {
            id: null, gw_number: nextNumber, chapter: gameweek.chapter, status: "PENDING"
        };
        if (String(nextGameweek.status || "").toUpperCase() !== "PENDING" ||
            String(nextGameweek.chapter || "") !== String(gameweek.chapter || "")) {
            throw new Error("NEXT_GAMEWEEK_INCONSISTENT");
        }

        const postResultPlayers = players.map(player => {
            const update = resultsPreview.player_updates.find(row => String(row.player_id) === String(player.id));
            return update ? { ...player, status: update.status, hearts: update.hearts,
                is_infected: update.is_infected, is_active: update.is_active } : player;
        });
        const postResultActiveCount = postResultPlayers.filter(player =>
            player && player.is_active !== false && Number(player.hearts) > 0
        ).length;
        if (postResultActiveCount < 2) {
            throw new Error("TERMINAL_TOURNAMENT_REQUIRES_RULES: fewer than two active players remain before GW14; confirmation is blocked without a tournament rule decision");
        }
        const previousMatches = filterPreviousMatchesToChapter(allMatches, gameweeks, nextGameweek);
        const existingMatches = allMatches.filter(row => String(row.gameweek_id) === String(nextGameweek.id));
        const existingByes = allByes.filter(row => String(row.gameweek_id) === String(nextGameweek.id));

        if (existingMatches.length || existingByes.length) {
            if (existingMatches.some(row => String(row.status || "").trim().toUpperCase() !== "PENDING")) {
                throw new Error("EXISTING_FIXTURE_NOT_PENDING: repair or reset the next-gameweek fixtures before generating this preview");
            }
            nextFixtures = existingMatches.map(row => ({ player_a_id: row.player_a_id, player_b_id: row.player_b_id }));
            if (existingByes.length > 1) throw new Error("FIXTURE_BYE_COUNT_INVALID");
            nextByePlayerId = existingByes.length ? existingByes[0].player_id : null;
            verifyFixtureSet({ players: postResultPlayers, fixtures: nextFixtures,
                byePlayerId: nextByePlayerId, previousMatches });
        } else {
            const generated = generateFixtures({ players: postResultPlayers, previousMatches, byePlayerId });
            nextFixtures = generated.matches.map(row => ({
                player_a_id: row.player_a_id, player_b_id: row.player_b_id
            }));
            nextByePlayerId = generated.bye ? generated.bye.player_id : null;
            verifyFixtureSet({ players: postResultPlayers, fixtures: nextFixtures,
                byePlayerId: nextByePlayerId, previousMatches });
        }
    }

    const snapshotMeta = {
        final: live.final === true,
        data_checked: live.data_checked === true,
        stale: live.stale === true,
        updated_at: live.updated_at || null
    };
    const payload = {
        gameweek_id: gameweek.id,
        results: resultsPreview.results.map(row => ({
            match_id: row.match_id, points_a: row.points_a, points_b: row.points_b,
            winner_id: row.winner_id, winner_method: row.winner_method, tiebreak: row.tiebreak
        })),
        player_updates: resultsPreview.player_updates,
        fpl_final: snapshotMeta.final,
        fpl_data_checked: snapshotMeta.data_checked,
        fpl_stale: snapshotMeta.stale,
        fpl_mapping: fplMapping,
        snapshot_meta: snapshotMeta,
        fixtures: nextFixtures,
        bye_player_id: nextByePlayerId
    };

    const playerNames = new Map(players.map(player => [String(player.id), player.name]));
    return {
        preview: { ...resultsPreview, next_gameweek_fixtures: nextFixtures,
            next_gameweek_fixture_details: nextFixtures && nextFixtures.map(fixture => ({
                ...fixture, player_a_name: playerNames.get(String(fixture.player_a_id)) || null,
                player_b_name: playerNames.get(String(fixture.player_b_id)) || null
            })),
            next_gameweek_bye_player_id: nextByePlayerId,
            next_gameweek_bye_player_name: nextByePlayerId === null ? null : playerNames.get(String(nextByePlayerId)) || null,
            fpl_mapping: fplMapping },
        fplMapping,
        snapshotMeta,
        payload
    };
}

module.exports = { buildAtomicGameweekPreview, validateFplMapping, verifyFixtureSet };
