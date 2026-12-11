"use strict";

// Chapter III (THE FOREST) — official public ranking (P1).
// Pure logic shared by the browser (window.TLFForestRanking) and Node tests.
// Official order (owner decision):
//   1. Survival Points descending.
//   2. Hearts descending (SP tie only).
//   3. Equal SP + Hearts share the same rank (competition ranking:
//      1, 2, 2, 4). No H2H wins, FPL points, or any other criterion
//      breaks the tie for rank purposes.
// The display order inside a shared rank is deterministic by name/id only;
// it never changes a player's rank number.
// Input must be exactly the 14-player Forest cohort (unique ids). Any other
// shape returns null so callers show an honest loading/unavailable state
// instead of substituting a Chapter II order. Legacy fields (status,
// is_infected, ...) are ignored and 0 hearts is a normal ranked value.

(function (global) {
  function toFiniteInt(value, fallback) {
    const n = Number(value);
    return Number.isFinite(n) ? Math.trunc(n) : fallback;
  }

  function normalizeHearts(value) {
    return Math.min(3, Math.max(0, toFiniteInt(value, 0)));
  }

  function normalizeEntry(player) {
    if (!player || typeof player !== "object") return null;
    const rawId = player.player_id !== undefined && player.player_id !== null
      ? player.player_id
      : player.id;
    const id = Number(rawId);
    if (!Number.isFinite(id)) return null;
    const name = typeof player.name === "string" && player.name.trim()
      ? player.name.trim()
      : null;
    return {
      ...player,
      id,
      player_id: id,
      name,
      hearts: normalizeHearts(player.hearts),
      survival_points: toFiniteInt(player.survival_points, 0)
    };
  }

  function computeForestRanking(players) {
    if (!Array.isArray(players)) return null;

    const seen = new Set();
    const entries = [];
    for (const player of players) {
      const entry = normalizeEntry(player);
      if (!entry) return null;
      if (seen.has(entry.id)) return null;
      seen.add(entry.id);
      entries.push(entry);
    }
    if (entries.length !== 14) return null;

    entries.sort((a, b) =>
      b.survival_points - a.survival_points ||
      b.hearts - a.hearts ||
      String(a.name || "").localeCompare(String(b.name || ""), "en", { sensitivity: "base" }) ||
      a.id - b.id
    );

    entries.forEach((entry, index) => {
      const previous = entries[index - 1];
      entry.rank = index > 0 &&
        entry.survival_points === previous.survival_points &&
        entry.hearts === previous.hearts
        ? previous.rank
        : index + 1;
    });

    return entries;
  }

  function buildRankMap(players) {
    const entries = computeForestRanking(players);
    const ranks = new Map();
    if (entries) {
      entries.forEach((entry) => ranks.set(String(entry.id), entry.rank));
    }
    return ranks;
  }

  const api = { computeForestRanking, buildRankMap };

  if (global) {
    global.TLFForestRanking = api;
  }
  if (typeof module !== "undefined" && module.exports) {
    module.exports = api;
  }
})(typeof window !== "undefined" ? window : globalThis);
