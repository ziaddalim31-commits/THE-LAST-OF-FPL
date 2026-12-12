"use strict";

const PL_BASE = "https://sdp-prem-prod.premier-league-prod.pulselive.com";
const REQUEST_TIMEOUT_MS = 5000;
const MATCH_EVENT_CONCURRENCY = 5;

function asArrayPayload(payload) {
  if (Array.isArray(payload)) return payload;
  if (payload && Array.isArray(payload.data)) return payload.data;
  if (payload && Array.isArray(payload.matches)) return payload.matches;
  if (payload && Array.isArray(payload.results)) return payload.results;
  return null;
}

function getTeamId(match, side) {
  const team = match && match[side];
  const value = team && typeof team === "object" ? team.id : null;
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}

function getMatchId(match) {
  const id = Number(match && (match.matchId ?? match.id));
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}

function parsePremierLeagueKickoff(value) {
  if (typeof value !== "string") return new Date(value).getTime();
  const normalized = value.includes("T") ? value : value.replace(" ", "T");
  const utc = /(?:Z|[+-]\\d{2}:?\\d{2})$/i.test(normalized) ? normalized : normalized + "Z";
  return new Date(utc).getTime();
}

function hasCompleteMatchEventCoverage(payload) {
  return Boolean(
    payload && payload.homeTeam && payload.awayTeam &&
    Array.isArray(payload.homeTeam.goals) &&
    Array.isArray(payload.awayTeam.goals)
  );
}

function getPlayerId(event) {
  const candidates = [
    event && event.playerId,
    event && event.player_id,
    event && event.scorerId,
    event && event.scorer_id,
    event && event.player && event.player.id,
    event && event.scorer && event.scorer.id,
    event && event.player1 && event.player1.id
  ];
  for (const value of candidates) {
    const id = Number(value);
    if (Number.isSafeInteger(id) && id > 0) return id;
  }
  return null;
}

function isSuccessfulPenaltyGoal(event) {
  if (!event || typeof event !== "object") return false;
  const text = [
    event.type, event.eventType, event.event_type, event.goalType,
    event.goal_type, event.description, event.detail, event.outcome,
    event.action, event.name, event.label
  ].filter(value => typeof value === "string").join(" ").toLowerCase();
  const explicitPenalty = event.penalty === true || event.isPenalty === true ||
    event.is_penalty === true || event.penaltyGoal === true || event.penalty_goal === true;
  const penalty = explicitPenalty || /penalt/.test(text);
  const goalType = String(event.goalType || event.goal_type || "").toLowerCase();
  const goal = event.isGoal === true || event.is_goal === true ||
    /goal|scored/.test(text) || /penalt/.test(goalType);
  const failed = /missed|miss|saved|save|awarded|won|conceded|shoot.?out/.test(text);
  const ownGoal = event.ownGoal === true || event.own_goal === true;
  return penalty && goal && !failed && !ownGoal && getPlayerId(event) !== null;
}

function collectPenaltyPlayerIds(payload) {
  const found = new Set();
  const visited = new Set();
  function walk(value) {
    if (!value || typeof value !== "object" || visited.has(value)) return;
    visited.add(value);
    if (!Array.isArray(value) && isSuccessfulPenaltyGoal(value)) {
      found.add(getPlayerId(value));
    }
    if (Array.isArray(value)) {
      for (const item of value) walk(item);
    } else {
      for (const child of Object.values(value)) {
        if (child && typeof child === "object") walk(child);
      }
    }
  }
  walk(payload);
  return [...found].filter(Boolean);
}

function seasonStartYear(kickoff) {
  const date = new Date(kickoff);
  if (!Number.isFinite(date.getTime())) return null;
  const year = date.getUTCFullYear();
  return date.getUTCMonth() >= 7 ? year : year - 1;
}

function dateOnly(value) {
  const date = new Date(value);
  if (!Number.isFinite(date.getTime())) return null;
  return date.toISOString().slice(0, 10);
}

function nextDate(value) {
  const date = new Date(value + "T00:00:00.000Z");
  date.setUTCDate(date.getUTCDate() + 1);
  return date.toISOString().slice(0, 10);
}

async function fetchJson(url, { fetchImpl = fetch, deadline = Date.now() + REQUEST_TIMEOUT_MS } = {}) {
  const remaining = Math.max(0, deadline - Date.now());
  if (remaining < 250) throw new Error("PENALTY_SOURCE_TIME_BUDGET_EXHAUSTED");
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), Math.min(REQUEST_TIMEOUT_MS, remaining));
  try {
    const response = await fetchImpl(url, {
      method: "GET",
      headers: { Accept: "application/json", "User-Agent": "THE-LAST-OF-FPL/1.0" },
      signal: controller.signal
    });
    if (!response.ok) throw new Error("PENALTY_SOURCE_HTTP_" + response.status);
    return await response.json();
  } catch (error) {
    if (error && error.name === "AbortError") throw new Error("PENALTY_SOURCE_TIMEOUT");
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

function matchFixturesToPremierLeague(fixtures, teams, matches) {
  if (!Array.isArray(fixtures) || fixtures.length === 0 ||
      !Array.isArray(teams) || !Array.isArray(matches)) {
    throw new Error("PENALTY_SOURCE_FIXTURE_MAPPING_INPUT_INVALID");
  }
  const teamCodes = new Map();
  for (const team of teams) {
    const id = Number(team.id);
    const code = Number(team.code);
    if (Number.isSafeInteger(id) && id > 0 && Number.isSafeInteger(code) && code > 0) {
      teamCodes.set(id, code);
    }
  }
  const usedMatchIds = new Set();
  const mapped = [];
  for (const fixture of fixtures) {
    const homeCode = teamCodes.get(Number(fixture.team_h));
    const awayCode = teamCodes.get(Number(fixture.team_a));
    const kickoff = new Date(fixture.kickoff_time).getTime();
    if (!homeCode || !awayCode || !Number.isFinite(kickoff)) {
      throw new Error("PENALTY_SOURCE_FPL_FIXTURE_INVALID");
    }
    const candidates = matches.filter(match => {
      const id = getMatchId(match);
      const matchKickoff = parsePremierLeagueKickoff(match.kickoff);
      const period = String(match.period || "").toLowerCase().replace(/[\\s_-]/g, "");
      return id && !usedMatchIds.has(id) &&
        (!period || period === "fulltime") &&
        getTeamId(match, "homeTeam") === homeCode &&
        getTeamId(match, "awayTeam") === awayCode &&
        Number.isFinite(matchKickoff) && Math.abs(matchKickoff - kickoff) <= 36 * 60 * 60 * 1000;
    });
    if (candidates.length !== 1) throw new Error("PENALTY_SOURCE_MATCH_MAPPING_AMBIGUOUS");
    const match = candidates[0];
    const id = getMatchId(match);
    usedMatchIds.add(id);
    mapped.push({ fixture_id: Number(fixture.id), match_id: id, match });
  }
  if (mapped.length !== fixtures.length) throw new Error("PENALTY_SOURCE_MATCH_COVERAGE_INCOMPLETE");
  return mapped;
}

async function mapWithConcurrency(items, concurrency, worker) {
  const results = new Array(items.length);
  let next = 0;
  const workers = Array.from({ length: Math.min(concurrency, items.length) }, async () => {
    while (true) {
      const index = next++;
      if (index >= items.length) return;
      results[index] = await worker(items[index], index);
    }
  });
  await Promise.all(workers);
  return results;
}

async function getPenaltyScorerElementIds({
  fixtures, teams, elements, fetchImpl = fetch, deadline = Date.now() + 15000
}) {
  try {
    if (!Array.isArray(elements) || elements.length === 0) {
      throw new Error("PENALTY_SOURCE_PLAYER_MAPPING_MISSING");
    }
    const kickoffTimes = fixtures.map(item => new Date(item.kickoff_time).getTime());
    if (!fixtures.length || kickoffTimes.some(value => !Number.isFinite(value))) {
      throw new Error("PENALTY_SOURCE_FIXTURE_DATES_MISSING");
    }
    const season = seasonStartYear(fixtures[0].kickoff_time);
    if (!season || fixtures.some(item => seasonStartYear(item.kickoff_time) !== season)) {
      throw new Error("PENALTY_SOURCE_SEASON_MISMATCH");
    }
    const start = dateOnly(new Date(Math.min(...kickoffTimes)).toISOString());
    const end = nextDate(dateOnly(new Date(Math.max(...kickoffTimes)).toISOString()));
    const params = new URLSearchParams({
      competition: "8",
      season: String(season),
      _limit: "100"
    });
    params.set("kickoff>", start);
    params.set("kickoff<", end);
    const matchesPayload = await fetchJson(
      `${PL_BASE}/api/v2/matches?${params.toString()}`,
      { fetchImpl, deadline }
    );
    const matches = asArrayPayload(matchesPayload);
    if (!matches) throw new Error("PENALTY_SOURCE_MATCH_FEED_INVALID");
    const mapped = matchFixturesToPremierLeague(fixtures, teams, matches);
    const eventPayloads = await mapWithConcurrency(mapped, MATCH_EVENT_CONCURRENCY, item =>
      fetchJson(`${PL_BASE}/api/v1/matches/${item.match_id}/events`, { fetchImpl, deadline })
    );
    if (!eventPayloads.every(hasCompleteMatchEventCoverage)) {
      throw new Error("PENALTY_SOURCE_MATCH_EVENT_COVERAGE_INCOMPLETE");
    }
    const scorerCodes = new Set(eventPayloads.flatMap(collectPenaltyPlayerIds));
    const codeToElement = new Map();
    for (const element of elements) {
      const code = Number(element.code);
      const id = Number(element.id);
      if (Number.isSafeInteger(code) && code > 0 && Number.isSafeInteger(id) && id > 0) {
        codeToElement.set(code, id);
      }
    }
    const scorerElementIds = [];
    for (const code of scorerCodes) {
      const elementId = codeToElement.get(Number(code));
      if (!elementId) throw new Error("PENALTY_SOURCE_SCORER_PLAYER_MAPPING_MISSING");
      scorerElementIds.push(elementId);
    }
    return {
      verified: true,
      provider: "PREMIER_LEAGUE_MATCH_EVENTS",
      season,
      matched_fixtures: mapped.length,
      penalty_scorer_element_ids: scorerElementIds.sort((a, b) => a - b)
    };
  } catch (error) {
    return {
      verified: false,
      provider: "PREMIER_LEAGUE_MATCH_EVENTS",
      error: error.message || "PENALTY_SOURCE_UNAVAILABLE",
      penalty_scorer_element_ids: []
    };
  }
}

module.exports = {
  asArrayPayload,
  getPlayerId,
  parsePremierLeagueKickoff,
  hasCompleteMatchEventCoverage,
  isSuccessfulPenaltyGoal,
  collectPenaltyPlayerIds,
  seasonStartYear,
  matchFixturesToPremierLeague,
  getPenaltyScorerElementIds
};
