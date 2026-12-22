"use strict";

// Read-only projected Forest H2H matchups. This never writes fixtures or rankings.
// It mirrors the production TOP7-vs-BOTTOM7 ranking and repeat-avoidance rules.
// When the GW7/GW8 boundary remains tied after SP and FPL points, the official
// engine may use private VC/bench tie-break data; in that case we suppress the
// projection rather than publish a potentially incorrect opponent.

(function (global) {
  function projectForestMatchups(players, gameweeks, targetGwNumber) {
    const target = Number(targetGwNumber);
    if (!Array.isArray(players) || players.length !== 14 ||
        !Array.isArray(gameweeks) || !Number.isInteger(target) || target < 16 || target > 22) {
      return { status: "UNAVAILABLE", reason: "INVALID_INPUT" };
    }

    const seen = new Set();
    const ranked = players.map((player) => {
      const id = Number(player && (player.player_id ?? player.id));
      const sp = Number(player && player.survival_points);
      const name = typeof (player && player.name) === "string" ? player.name.trim() : "";
      if (!Number.isInteger(id) || !Number.isFinite(sp) || seen.has(id) || !name) return null;
      seen.add(id);
      return { id, name, survival_points: Math.trunc(sp), total_fpl_points: 0 };
    });
    if (ranked.some((player) => !player)) return { status: "UNAVAILABLE", reason: "INVALID_COHORT" };

    const previous = gameweeks.filter((gw) => Number(gw.gw_number) < target && gw.is_complete === true);
    const previousNumbers = new Set(previous.map((gw) => Number(gw.gw_number)));
    if (!previousNumbers.has(target - 1)) return { status: "UNAVAILABLE", reason: "PREVIOUS_GAMEWEEK_NOT_COMPLETE" };

    const byId = new Map(ranked.map((player) => [String(player.id), player]));
    const previousPairs = new Set();
    previous.forEach((gw) => {
      (Array.isArray(gw.matches) ? gw.matches : []).forEach((match) => {
        const a = String(match.player_a_id);
        const b = String(match.player_b_id);
        const pairKey = [a, b].sort().join(":");
        // The official SQL optimizer counts every previously registered fixture
        // as an opponent repeat, regardless of its final status.
        previousPairs.add(pairKey);
        if (String(match.status || "").toUpperCase() !== "COMPLETED") return;
        const playerA = byId.get(a);
        const playerB = byId.get(b);
        const pointsA = Number(match.points_a);
        const pointsB = Number(match.points_b);
        if (playerA && Number.isFinite(pointsA)) playerA.total_fpl_points += Math.trunc(pointsA);
        if (playerB && Number.isFinite(pointsB)) playerB.total_fpl_points += Math.trunc(pointsB);
      });
    });

    // Match the official generator exactly: primary SP order is stable by
    // player id; only the rank-7/rank-8 boundary is resolved by total FPL
    // points. VC/bench data is intentionally not exposed to this public preview.
    ranked.sort((a, b) =>
      b.survival_points - a.survival_points ||
      a.id - b.id
    );

    const seventh = ranked[6];
    const eighth = ranked[7];
    if (seventh.survival_points === eighth.survival_points) {
      if (seventh.total_fpl_points === eighth.total_fpl_points) {
        return { status: "UNAVAILABLE", reason: "BOUNDARY_TIE_REQUIRES_OFFICIAL_TIEBREAK" };
      }
      if (eighth.total_fpl_points > seventh.total_fpl_points) {
        ranked[6] = eighth;
        ranked[7] = seventh;
      }
    }

    const top = ranked.slice(0, 7);
    const bottom = ranked.slice(7);
    let best = null;
    let bestRepeats = Infinity;
    const used = new Array(7).fill(false);
    const candidate = [];

    function visit(depth, repeats) {
      if (repeats > bestRepeats) return;
      if (depth === 7) {
        const ids = candidate.map((player) => player.id);
        const lex = ids.join(",");
        if (repeats < bestRepeats || (repeats === bestRepeats && (!best || lex < best.lex))) {
          bestRepeats = repeats;
          best = { players: candidate.slice(), lex };
        }
        return;
      }
      for (let i = 0; i < 7; i += 1) {
        if (used[i]) continue;
        const player = bottom[i];
        const pairKey = [String(top[depth].id), String(player.id)].sort().join(":");
        used[i] = true;
        candidate.push(player);
        visit(depth + 1, repeats + (previousPairs.has(pairKey) ? 1 : 0));
        candidate.pop();
        used[i] = false;
      }
    }
    visit(0, 0);

    if (!best) return { status: "UNAVAILABLE", reason: "PAIRING_PREVIEW_FAILED" };
    return {
      status: "PROJECTED",
      gw_number: target,
      repeat_pair_count: bestRepeats,
      matches: top.map((player, index) => ({
        match_id: "projected-" + (index + 1),
        player_a_id: player.id,
        player_a_name: player.name,
        player_b_id: best.players[index].id,
        player_b_name: best.players[index].name,
        points_a: null,
        points_b: null,
        status: "PROJECTED"
      }))
    };
  }

  function isProjectionDemoEnabled(locationLike) {
    if (!locationLike || locationLike.hostname !== "the-last-of-fpl-git-feat-early-projecte-668266-ziaddalim31-6097.vercel.app") {
      return false;
    }
    try {
      return new URLSearchParams(locationLike.search || "").get("preview_projected") === "1";
    } catch (error) {
      return false;
    }
  }

  const api = { projectForestMatchups, isProjectionDemoEnabled };
  if (global) global.TLFForestProjectedFixtures = api;
  if (typeof module !== "undefined" && module.exports) module.exports = api;
})(typeof window !== "undefined" ? window : globalThis);
