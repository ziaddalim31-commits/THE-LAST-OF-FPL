"use strict";

const FPL_LINKS = require("../../data/fpl-links.json");
const { buildAtomicGameweekPreview } = require("./atomic-gameweek-preview");

async function loadGameweekApplyPreview({ db, getLive, byePlayerId = null, gameweekId = null }) {
    const [players, gameweeks, matches, byes] = await Promise.all([
        db("players?select=id,name,status,hearts,is_infected,is_active&order=id.asc"),
        db("gameweeks?select=id,gw_number,chapter,status&order=gw_number.asc"),
        db("matches?select=id,gameweek_id,player_a_id,player_b_id,points_a,points_b,winner_id,winner_method,tiebreak,status&order=id.asc"),
        db("gameweek_byes?select=id,gameweek_id,player_id")
    ]);
    const candidates = gameweeks
        .filter(row => gameweekId === null || String(row.id) === String(gameweekId))
        .filter(row => String(row.status || "").trim().toUpperCase() === "PENDING")
        .sort((a, b) => Number(a.gw_number) - Number(b.gw_number));
    const gameweek = candidates[0];
    if (!gameweek) throw new Error("PENDING_GAMEWEEK_NOT_FOUND");

    const liveResult = await getLive(gameweek.gw_number);
    if (!liveResult || liveResult.statusCode < 200 || liveResult.statusCode >= 300 ||
        !liveResult.payload || liveResult.payload.ok !== true) {
        const live = liveResult && liveResult.payload;
        const error = new Error("FPL_DATA_UNAVAILABLE");
        error.detail = live && (live.detail || live.error) ||
            `LIVE_API_HTTP_${liveResult && liveResult.statusCode}`;
        throw error;
    }

    const currentMatches = matches.filter(row => String(row.gameweek_id) === String(gameweek.id));
    const currentByes = byes.filter(row => String(row.gameweek_id) === String(gameweek.id));
    const built = buildAtomicGameweekPreview({
        gameweek, players, matches: currentMatches, byes: currentByes, live: liveResult.payload,
        fplLinks: FPL_LINKS, gameweeks, allMatches: matches, allByes: byes, byePlayerId
    });
    return { gameweek, live: liveResult.payload, built };
}

module.exports = { loadGameweekApplyPreview };
