"use strict";

// Pure Chapter III challenge evaluator.
// It never writes to Supabase. Missing or stale source data blocks evaluation.
// Competitive winner: highest tournament points among achievers, then
// vice-captain points, then the sum of four bench scores. An unresolved tie
// is returned as an auditable exception and awards no competitive bonus.

const CHALLENGES = new Set([
  "THE_PERFECT_HUNT",
  "THE_INFECTED_ASSIST",
  "THE_DOUBLE_CLEANSE",
  "THE_PLAYMAKER",
  "THE_CAPTAINS_DOMINANCE",
  "INFECTED_HUNT",
  "THE_BENCH_OF_LEGENDS",
  "THE_BLOODLINE",
  "THE_LAST_STAND",
  "THE_PENALTY_HUNTER",
  "THE_DOUBLE_IMPACT",
  "THE_FINAL_PREDATOR"
]);

function asNumber(value) {
  if (value === null || value === undefined || value === "") return null;
  const n = Number(value);
  return Number.isFinite(n) ? n : null;
}

function readElement(liveElements, elementId) {
  if (liveElements instanceof Map) return liveElements.get(Number(elementId)) || null;
  return liveElements && liveElements[String(elementId)] || null;
}

function readElementTypeByElement(elementTypes, elementId) {
  if (elementTypes instanceof Map) return elementTypes.get(Number(elementId)) ?? null;
  return (elementTypes && elementTypes[String(elementId)]) ?? null;
}

function readElementName(elementNames, elementId) {
  if (elementNames instanceof Map) return elementNames.get(Number(elementId)) || null;
  return (elementNames && elementNames[String(elementId)]) || null;
}

function getPlayerStats(liveElements, elementId) {
  const element = readElement(liveElements, elementId);
  if (!element || !element.stats) throw new Error("FOREST_CHALLENGE_LIVE_ELEMENT_MISSING");
  const stats = element.stats;
  const totalPoints = asNumber(stats.total_points);
  const goals = asNumber(stats.goals_scored);
  const assists = asNumber(stats.assists);
  const cleanSheets = asNumber(stats.clean_sheets);
  if (totalPoints === null) throw new Error("FOREST_CHALLENGE_PLAYER_POINTS_MISSING");
  if (goals === null || assists === null || cleanSheets === null) {
    throw new Error("FOREST_CHALLENGE_PLAYER_STATS_INCOMPLETE");
  }
  return { totalPoints, goals, assists, cleanSheets };
}

function evaluateTeam(team, liveElements, elementTypes, elementNames) {
  const picks = team && team.picksPayload && team.picksPayload.picks;
  if (!Array.isArray(picks) || picks.length !== 15) {
    throw new Error("FOREST_CHALLENGE_PICKS_INCOMPLETE");
  }

  const starters = [];
  const bench = [];
  let tournamentPoints = 0;
  let viceCaptainPoints = null;
  let captainPoints = null;
  let missing = 0;

  for (const pick of picks) {
    const position = asNumber(pick.position);
    const elementId = asNumber(pick.element);
    if (!position || !elementId) throw new Error("FOREST_CHALLENGE_PICK_INVALID");

    const stats = getPlayerStats(liveElements, elementId);
    const typeId = asNumber(pick.element_type ?? readElementTypeByElement(elementTypes, elementId));
    if (![1, 2, 3, 4].includes(typeId)) throw new Error("FOREST_CHALLENGE_ELEMENT_TYPE_MISSING");

    const item = {
      elementId,
      name: readElementName(elementNames, elementId),
      position,
      typeId,
      stats,
      multiplier: Math.min(asNumber(pick.multiplier) || 0, 2),
      isCaptain: pick.is_captain === true,
      isViceCaptain: pick.is_vice_captain === true
    };

    if (item.isViceCaptain) viceCaptainPoints = stats.totalPoints;
    if (item.isCaptain) captainPoints = stats.totalPoints;

    if (position <= 11) {
      starters.push(item);
      if (item.multiplier > 0) tournamentPoints += stats.totalPoints * item.multiplier;
      else missing++;
    } else {
      bench.push(item);
    }
  }

  if (starters.length !== 11 || bench.length !== 4 || missing > 0) {
    throw new Error("FOREST_CHALLENGE_LINEUP_INVALID");
  }
  if (viceCaptainPoints === null || captainPoints === null) {
    throw new Error("FOREST_CHALLENGE_CAPTAIN_DATA_MISSING");
  }

  const transferCost = asNumber(team.picksPayload.entry_history?.event_transfers_cost);
  tournamentPoints -= transferCost !== null && transferCost > 0 ? transferCost : 0;

  return {
    starters,
    bench,
    tournamentPoints,
    viceCaptainPoints,
    benchPoints: bench.reduce((sum, item) => sum + item.stats.totalPoints, 0),
    captainPoints
  };
}

function challengeAchievement(code, team, penaltyScorerElementIds) {
  const starters = team.starters;
  const bench = team.bench;
  const has = (predicate) => starters.some(predicate);

  switch (code) {
    case "THE_PERFECT_HUNT":
      return has(p => p.stats.totalPoints >= 10);
    case "INFECTED_HUNT":
      return has(p => p.stats.totalPoints >= 12);
    case "THE_INFECTED_ASSIST": {
      const vice = starters.find(p => p.isViceCaptain);
      return Boolean(vice && ((vice.stats.goals || 0) > 0 || (vice.stats.assists || 0) > 0));
    }
    case "THE_DOUBLE_CLEANSE": {
      const keeper = starters.some(p => p.typeId === 1 && (p.stats.cleanSheets || 0) > 0);
      const defender = starters.some(p => p.typeId === 2 && (p.stats.cleanSheets || 0) > 0);
      return keeper && defender;
    }
    case "THE_PLAYMAKER":
      return has(p => (p.stats.assists || 0) > 0);
    case "THE_CAPTAINS_DOMINANCE":
      return team.captainPoints >= 14;
    case "THE_BENCH_OF_LEGENDS":
      return bench.length === 4 && bench.reduce((sum, player) => sum + player.stats.totalPoints, 0) >= 7;
    case "THE_BLOODLINE":
      return has(p => p.typeId === 2 && ((p.stats.goals || 0) > 0 || (p.stats.assists || 0) > 0));
    case "THE_LAST_STAND":
      return starters.reduce((sum, p) => sum + p.stats.totalPoints * (p.multiplier || 1), 0) >= 70;
    case "THE_DOUBLE_IMPACT":
      return has(p => p.stats.totalPoints >= 15);
    case "THE_PENALTY_HUNTER": {
      const scorers = new Set((penaltyScorerElementIds || []).map(Number));
      return has(p => scorers.has(Number(p.elementId)));
    }
    case "THE_FINAL_PREDATOR":
      return false; // Assigned after comparing all eligible entries.
    default:
      throw new Error("FOREST_CHALLENGE_CODE_UNSUPPORTED");
  }
}

function buildAchievementEvidence(code, team, penaltyScorerElementIds, elementPhotos) {
  const positionNames = { 1: "GKP", 2: "DEF", 3: "MID", 4: "FWD" };
  const toPlayer = player => ({
    element_id: player.elementId,
    name: player.name || `FPL player #${player.elementId}`,
    photo_url: elementPhotos && elementPhotos[String(player.elementId)] || null,
    position: positionNames[player.typeId] || "—",
    points: player.stats.totalPoints,
    goals: player.stats.goals,
    assists: player.stats.assists,
    clean_sheets: player.stats.cleanSheets,
    multiplier: player.multiplier,
    weighted_points: player.stats.totalPoints * (player.multiplier || 1)
  });
  const starters = team.starters;
  const bench = team.bench;
  const select = predicate => starters.filter(predicate);
  const result = (summary, players) => ({ summary_ar: summary, players: players.map(toPlayer) });

  switch (code) {
    case "THE_PERFECT_HUNT": {
      const players = select(p => p.stats.totalPoints >= 10);
      return players.length ? result("لاعب أساسي واحد على الأقل حصل على 10 نقاط أو أكثر", players) : null;
    }
    case "INFECTED_HUNT": {
      const players = select(p => p.stats.totalPoints >= 12);
      return players.length ? result("لاعب أساسي واحد على الأقل حصل على 12 نقطة أو أكثر", players) : null;
    }
    case "THE_INFECTED_ASSIST": {
      const vice = starters.find(p => p.isViceCaptain);
      return vice && (vice.stats.goals > 0 || vice.stats.assists > 0)
        ? result("نائب القائد سجّل هدفاً أو قدّم تمريرة حاسمة", [vice]) : null;
    }
    case "THE_DOUBLE_CLEANSE": {
      const players = select(p => (p.typeId === 1 || p.typeId === 2) && p.stats.cleanSheets > 0);
      return players.some(p => p.typeId === 1) && players.some(p => p.typeId === 2)
        ? result("حارس المرمى ومدافع أساسي على الأقل حققا شباكاً نظيفة", players) : null;
    }
    case "THE_PLAYMAKER": {
      const players = select(p => p.stats.assists > 0);
      return players.length ? result("لاعب أساسي واحد على الأقل قدّم تمريرة حاسمة", players) : null;
    }
    case "THE_CAPTAINS_DOMINANCE": {
      const captain = starters.find(p => p.isCaptain);
      return captain && captain.stats.totalPoints >= 14
        ? result("القائد حصل على 14 نقطة أو أكثر", [captain]) : null;
    }
    case "THE_BENCH_OF_LEGENDS": {
      const total = bench.reduce((sum, player) => sum + player.stats.totalPoints, 0);
      return bench.length === 4 && total >= 7
        ? result(`مجموع نقاط اللاعبين الأربعة في الاحتياط بلغ ${total} نقطة (الشرط 7)`, bench) : null;
    }
    case "THE_BLOODLINE": {
      const players = select(p => p.typeId === 2 && (p.stats.goals > 0 || p.stats.assists > 0));
      return players.length ? result("مدافع أساسي سجّل هدفاً أو قدّم تمريرة حاسمة", players) : null;
    }
    case "THE_LAST_STAND": {
      const total = starters.reduce((sum, p) => sum + p.stats.totalPoints * (p.multiplier || 1), 0);
      return total >= 70
        ? result(`مجموع نقاط الأساسيين بعد المضاعفات بلغ ${total} نقطة (الشرط 70)`, starters) : null;
    }
    case "THE_PENALTY_HUNTER": {
      const scorers = new Set((penaltyScorerElementIds || []).map(Number));
      const players = select(p => scorers.has(Number(p.elementId)));
      return players.length ? result("لاعب أساسي مسجل في قائمة مسجلي ركلات الجزاء المؤكدة من FPL", players) : null;
    }
    case "THE_DOUBLE_IMPACT": {
      const players = select(p => p.stats.totalPoints >= 15);
      return players.length ? result("لاعب أساسي واحد على الأقل حصل على 15 نقطة أو أكثر", players) : null;
    }
    case "THE_FINAL_PREDATOR":
      return result(`الفريق تعادل في أعلى مجموع نقاط البطولة: ${team.tournamentPoints} نقطة بعد خصم ضربات الانتقالات`, starters);
    default:
      return null;
  }
}

function resolveCompetitiveWinner(achievers) {
  if (achievers.length === 0) return { winnerEntryId: null, exception: null };
  const sorted = achievers.slice().sort((a, b) =>
    b.tournamentPoints - a.tournamentPoints ||
    b.viceCaptainPoints - a.viceCaptainPoints ||
    b.benchPoints - a.benchPoints
  );
  const top = sorted[0];
  const tied = sorted.filter(item =>
    item.tournamentPoints === top.tournamentPoints &&
    item.viceCaptainPoints === top.viceCaptainPoints &&
    item.benchPoints === top.benchPoints
  );

  if (tied.length > 1) {
    return {
      winnerEntryId: null,
      exception: {
        code: "COMPETITIVE_WINNER_UNRESOLVED_TIE",
        candidate_entry_ids: tied.map(item => item.entryId),
        comparison: {
          tournament_points: top.tournamentPoints,
          vice_captain_points: top.viceCaptainPoints,
          bench_points: top.benchPoints
        },
        action_required: "MANUAL_REVIEW_NO_COMPETITIVE_BONUS"
      }
    };
  }
  return { winnerEntryId: top.entryId, exception: null };
}

function evaluateChallengeAssignment({ challengeCode, entries, teamsByPlayerId, liveElements, elementTypes, elementNames, elementPhotos, penaltyScorerElementIds, penaltySourceVerified }) {
  const code = String(challengeCode || "").trim().toUpperCase();
  if (!CHALLENGES.has(code)) throw new Error("FOREST_CHALLENGE_CODE_UNSUPPORTED");
  if (!Array.isArray(entries) || entries.length === 0) throw new Error("FOREST_CHALLENGE_ENTRIES_MISSING");
  const entryIds = new Set();
  const playerIds = new Set();
  for (const entry of entries) {
    const entryId = Number(entry && entry.id);
    const playerId = Number(entry && entry.player_id);
    if (!Number.isSafeInteger(entryId) || entryId <= 0 || entryIds.has(entryId)) {
      throw new Error("FOREST_CHALLENGE_ENTRY_ID_INVALID_OR_DUPLICATE");
    }
    if (!Number.isSafeInteger(playerId) || playerId <= 0 || playerIds.has(playerId)) {
      throw new Error("FOREST_CHALLENGE_PLAYER_ID_INVALID_OR_DUPLICATE");
    }
    entryIds.add(entryId);
    playerIds.add(playerId);
  }

  if (code === "THE_PENALTY_HUNTER" &&
      (penaltySourceVerified !== true || !Array.isArray(penaltyScorerElementIds))) {
    throw new Error("FOREST_PENALTY_DATA_UNVERIFIED");
  }

  const evaluated = entries.map(entry => {
    const team = teamsByPlayerId[String(entry.player_id)];
    if (!team) throw new Error("FOREST_CHALLENGE_TEAM_MISSING");
    const metrics = evaluateTeam(team, liveElements, elementTypes, elementNames);
    return { entryId: Number(entry.id), playerId: Number(entry.player_id), ...metrics };
  });

  let results = evaluated.map(item => {
    const achieved = challengeAchievement(code, item, penaltyScorerElementIds);
    return {
      entry_id: item.entryId,
      player_id: item.playerId,
      achieved,
      achievement_evidence: achieved ? buildAchievementEvidence(code, item, penaltyScorerElementIds, elementPhotos) : null,
      competitive_win: false
    };
  });

  if (code === "THE_FINAL_PREDATOR") {
    const highest = Math.max(...evaluated.map(item => item.tournamentPoints));
    results = evaluated.map(item => {
      const achieved = item.tournamentPoints === highest;
      return {
        entry_id: item.entryId,
        player_id: item.playerId,
        achieved,
        achievement_evidence: achieved ? buildAchievementEvidence(code, item, penaltyScorerElementIds, elementPhotos) : null,
        competitive_win: false
      };
    });
  }

  const achievedIds = new Set(results.filter(item => item.achieved).map(item => item.entry_id));
  const achievers = evaluated.filter(item => achievedIds.has(item.entryId));
  const winner = resolveCompetitiveWinner(achievers);
  if (winner.winnerEntryId !== null) {
    const selected = results.find(item => item.entry_id === winner.winnerEntryId);
    selected.competitive_win = true;
  }

  const evaluationAudit = {
    challenge_code: code,
    competitive_winner_entry_id: winner.winnerEntryId,
    competitive_resolution: winner.exception ? "UNRESOLVED" : "RESOLVED",
    exception: winner.exception,
    comparison_order: ["tournament_points", "vice_captain_points", "bench_points"]
  };
  results.forEach(item => {
    item.evaluation_audit = evaluationAudit;
  });

  return {
    status: winner.exception ? "REVIEW_REQUIRED" : "READY",
    challenge_code: code,
    results,
    competitive_winner_entry_id: winner.winnerEntryId,
    exception: winner.exception,
    scoring: {
      competitive_order: ["tournament_points", "vice_captain_points", "bench_points"],
      achievement_points_per_achiever: 2,
      competitive_win_points: winner.winnerEntryId === null ? 0 : 3
    }
  };
}

module.exports = {
  evaluateTeam,
  buildAchievementEvidence,
  evaluateChallengeAssignment,
  resolveCompetitiveWinner
};
