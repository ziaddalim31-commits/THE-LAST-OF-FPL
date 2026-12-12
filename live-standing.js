"use strict";

(function (root, factory) {
    const api = factory();
    if (typeof module === "object" && module.exports) module.exports = api;
    if (root) root.TLFLiveStanding = api;
})(typeof window !== "undefined" ? window : globalThis, function () {
    function readPoints(record) {
        if (!record || record.points === null || record.points === undefined || record.points === "") return null;
        const value = Number(record.points);
        return Number.isFinite(value) ? value : null;
    }

    function buildRows(cohort, livePlayers, previousRanks, hasBaseline) {
        if (!Array.isArray(cohort)) throw new TypeError("cohort must be an array");
        if (!livePlayers || typeof livePlayers !== "object") throw new TypeError("livePlayers must be an object");

        const seen = new Set();
        const entries = cohort.map((player, index) => {
            const rawId = player ? (player.id !== undefined ? player.id : player.player_id) : "";
            const id = String(rawId === null || rawId === undefined ? "" : rawId).trim();
            if (!id || seen.has(id)) throw new TypeError("cohort player IDs must be present and unique");
            seen.add(id);
            const record = livePlayers[id];
            return {
                id,
                name: String((player && player.name) || ("PLAYER " + id)),
                points: readPoints(record),
                sourceIndex: index,
                rank: null,
                movement: null
            };
        });

        const ranked = entries.filter(entry => entry.points !== null)
            .sort((a, b) => b.points - a.points || a.sourceIndex - b.sourceIndex);

        let previousPoints = null;
        let sharedRank = 0;
        ranked.forEach((entry, index) => {
            if (index === 0 || entry.points !== previousPoints) {
                sharedRank = index + 1;
                previousPoints = entry.points;
            }
            entry.rank = sharedRank;
            const oldRank = previousRanks instanceof Map ? previousRanks.get(entry.id) : undefined;
            if (hasBaseline && oldRank !== undefined && Number.isFinite(Number(oldRank))) {
                entry.movement = Number(oldRank) - entry.rank;
            }
        });

        const nextRanks = previousRanks instanceof Map ? new Map(previousRanks) : new Map();
        ranked.forEach(entry => nextRanks.set(entry.id, entry.rank));

        const unranked = entries.filter(entry => entry.points === null)
            .sort((a, b) => a.sourceIndex - b.sourceIndex);

        return { rows: ranked.concat(unranked), nextRanks, rankedCount: ranked.length };
    }

    return { buildRows };
});
