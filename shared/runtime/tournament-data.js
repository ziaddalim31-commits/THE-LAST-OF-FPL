/**
 * THE LAST OF FPL — Tournament Data Module (ESM)
 * Shared data loading, state management, and utilities for all pages.
 * Extracted from script.js — single source of truth for tournament data.
 */

import { getSupabaseClient, isSupabaseReady, initSupabaseClient } from './supabase-client.js';

// ---- Runtime State ----
const state = {
  roster: [],
  gameweeks: [],
  currentGameweek: null,
  latestCompletedGameweek: null,
  currentMatches: [],
  currentGameweekBye: null,
  gwPointsByPlayerId: new Map(),
  gwPointsGameweek: null,
  gwPointsLoaded: false,
  playersLoadedFromDatabase: false,
  matchesLoadedFromDatabase: false,
  activeStatusFilter: 'ALL',
  activeSearch: '',
  dataError: null,
};

// ---- Constants ----
export const STATUS_ORDER = {
  SAFE: 0,
  NORMAL: 1,
  DANGER: 2,
  ELIMINATED: 3,
};

export function normalizeStatus(value) {
  const status = String(value || 'NORMAL').trim().toUpperCase();
  return ['SAFE', 'NORMAL', 'DANGER'].includes(status) ? status : 'NORMAL';
}

// ---- Utility Functions ----
export function escapeHTML(value) {
  const entities = {
    '&': String.fromCharCode(38) + 'amp;',
    '<': String.fromCharCode(38) + 'lt;',
    '>': String.fromCharCode(38) + 'gt;',
    '"': String.fromCharCode(38) + 'quot;',
    "'": String.fromCharCode(38) + '#39;'
  };

  return String(value ?? '').replace(/[&<>"']/g, character => entities[character]);
}

export function getPlayerById(id) {
  return state.roster.find(player => String(player.id) === String(id)) || null;
}

export function getPlayerHearts(player) {
  return Math.max(0, Math.min(3, Number(player.hearts) || 0));
}

export function getDisplayHearts(player) {
  return getPlayerHearts(player);
}

export function isEliminated(player) {
  return getPlayerHearts(player) <= 0;
}

export function getDisplayState(player) {
  return isEliminated(player) ? 'ELIMINATED' : normalizeStatus(player.state);
}

export function getStateClass(player) {
  return getDisplayState(player).toLowerCase();
}

export function isInfectedPlayer(player) {
  return player?.is_infected === true;
}

export function getThreatStatus(player) {
  const hearts = getPlayerHearts(player);
  if (hearts <= 0) return 'ELIMINATED';
  if (hearts <= 1) return 'CRITICAL';
  if (normalizeStatus(player.state) === 'DANGER') return 'HIGH';
  if (normalizeStatus(player.state) === 'NORMAL') return 'MEDIUM';
  return 'LOW';
}

export function getThreatTone(player) {
  const hearts = getPlayerHearts(player);
  if (hearts <= 0) return 'eliminated';
  if (hearts <= 1) return 'danger';
  return normalizeStatus(player.state).toLowerCase();
}

export function getGameweekPoints(player) {
  const points = state.gwPointsByPlayerId.get(String(player.id));
  return Number.isFinite(points) ? points : null;
}

export function formatGameweekPoints(player) {
  const points = getGameweekPoints(player);
  return points === null ? '—' : String(points);
}

export function getCurrentGwLabel() {
  return state.currentGameweek ? `GW${state.currentGameweek.gw_number}` : 'GW';
}

export function getPointsGwLabel() {
  return state.gwPointsGameweek ? `GW${state.gwPointsGameweek.gw_number}` : 'PTS';
}

export function getPointsHeaderLabel() {
  return state.gwPointsGameweek ? `GW${state.gwPointsGameweek.gw_number} Pts` : 'Pts';
}

export function getInitials(name) {
  const parts = String(name || '').trim().split(/\s+/).filter(Boolean);
  if (parts.length === 0) return '?';
  if (parts.length === 1) return parts[0].slice(0, 2).toUpperCase();
  return (parts[0][0] + parts[parts.length - 1][0]).toUpperCase();
}

export function renderHeartMarks(hearts) {
  const filledHearts = Math.max(0, Math.min(3, Number(hearts) || 0));
  return Array.from({ length: 3 }, (_, index) => {
    const filled = index < filledHearts;
    return `<span class="heart ${filled ? 'is-full' : 'is-empty'}" aria-hidden="true">${filled ? '♥' : '♡'}</span>`;
  }).join('');
}

export function getSortedRoster(players = state.roster) {
    const activePlayers = players.filter(player => player && player.is_active !== false);
    return [...activePlayers].sort((a, b) => {
        const stateDifference = (STATUS_ORDER[getDisplayState(a)] ?? 4) - (STATUS_ORDER[getDisplayState(b)] ?? 4);
        if (stateDifference !== 0) return stateDifference;
        const heartDifference = getPlayerHearts(b) - getPlayerHearts(a);
        if (heartDifference !== 0) return heartDifference;
        const pointsA = getGameweekPoints(a);
        const pointsB = getGameweekPoints(b);
        if (pointsA === null && pointsB !== null) return 1;
        if (pointsA !== null && pointsB === null) return -1;
        if (pointsA !== null && pointsB !== null && pointsA !== pointsB) return pointsB - pointsA;
        return String(a.name || '').localeCompare(String(b.name || ''), 'en', { sensitivity: 'base' });
    });
}

export function getRankMap(players = state.roster) {
    const ranks = new Map();
    getSortedRoster(players).forEach((player, index) => ranks.set(String(player.id), index + 1));
    return ranks;
}

// ---- Data Loading ----
export async function loadPlayersFromSupabase() {
  const client = getSupabaseClient();
  if (!client) { setDataError('Supabase client unavailable'); return false; }

  const { data, error } = await client.from('players').select('id, name, status, hearts, is_infected, is_active').order('name', { ascending: true });
  if (error) { console.warn('Could not load players:', error.message); setDataError('Could not load players from Supabase'); return false; }

  const loaded = (data || []).map(p => ({
    id: p.id, name: p.name || 'Unknown', state: normalizeStatus(p.status),
    hearts: Math.max(0, Math.min(3, Number(p.hearts) || 0)),
    is_infected: p.is_infected === true, is_active: p.is_active === true
  }));

  if (loaded.length === 0) { setDataError('Player registry is empty'); return false; }

  state.roster.splice(0, state.roster.length, ...loaded);
  state.playersLoadedFromDatabase = true;
  clearDataError();
  publishState();
  return true;
}

export async function loadGameweeksFromSupabase() {
  const client = getSupabaseClient();
  if (!client) { setDataError('Supabase client unavailable'); return null; }

  const { data, error } = await client.from('gameweeks').select('id, gw_number, chapter, status').order('gw_number', { ascending: true });
  if (error) { console.warn('Could not load gameweeks:', error.message); setDataError('Could not load gameweek registry'); return null; }

  state.gameweeks = (data || []).map(gw => ({ ...gw, status: String(gw.status || '').toUpperCase() }));
  return state.gameweeks;
}

export function pickCurrentGameweek(gameweeks) {
  const list = Array.isArray(gameweeks) ? gameweeks : [];
  const pending = list.filter(gw => gw.status === 'PENDING').sort((a, b) => Number(a.gw_number) - Number(b.gw_number));
  if (pending.length) return pending[0];
  const completed = list.filter(gw => gw.status === 'COMPLETED').sort((a, b) => Number(b.gw_number) - Number(a.gw_number));
  return completed[0] || null;
}

export function pickLatestCompletedGameweek(gameweeks) {
  const completed = (Array.isArray(gameweeks) ? gameweeks : []).filter(gw => gw.status === 'COMPLETED').sort((a, b) => Number(b.gw_number) - Number(a.gw_number));
  return completed[0] || null;
}

export async function loadGameweekPoints(gameweek) {
  const client = getSupabaseClient();
  if (!client || !gameweek) return false;

  const { data, error } = await client.from('matches').select('id, player_a_id, player_b_id, points_a, points_b, status').eq('gameweek_id', gameweek.id).order('id', { ascending: true });
  if (error) { console.warn('Could not load gameweek points:', error.message); return false; }

  const matches = data || [];
  const allCompleted = matches.length > 0 && matches.every(m => String(m.status || '').toUpperCase() === 'COMPLETED');
  if (!allCompleted) { console.warn('Gameweek points not final'); return false; }

  const scores = new Map();
  matches.forEach(match => {
    [[match.player_a_id, match.points_a], [match.player_b_id, match.points_b]].forEach(([pid, pts]) => {
      if (pts === null || pts === undefined || pts === '' || !Number.isFinite(Number(pts))) return;
      scores.set(String(pid), Number(pts));
    });
  });

  state.gwPointsByPlayerId.clear();
  scores.forEach((pts, pid) => state.gwPointsByPlayerId.set(pid, pts));
  state.gwPointsGameweek = gameweek;
  state.gwPointsLoaded = scores.size > 0;
  publishState();
  return state.gwPointsLoaded;
}

export async function loadCurrentGameweekMatches() {
  const client = getSupabaseClient();
  if (!client || !state.currentGameweek) { state.currentMatches = []; state.currentGameweekBye = null; state.matchesLoadedFromDatabase = false; return false; }

  const gameweekId = state.currentGameweek.id;
  const [matchesResult, byesResult] = await Promise.all([
    client.from('matches').select('id, gameweek_id, player_a_id, player_b_id, points_a, points_b, winner_id, status').eq('gameweek_id', gameweekId).order('id', { ascending: true }),
    client.from('gameweek_byes').select('id, gameweek_id, player_id').eq('gameweek_id', gameweekId)
  ]);

  if (matchesResult.error || byesResult.error) {
    console.warn('Could not load current gameweek fixtures');
    setDataError(`Could not load fixtures for GW${state.currentGameweek.gw_number}`);
    state.currentMatches = []; state.currentGameweekBye = null; state.matchesLoadedFromDatabase = false;
    publishState();
    return false;
  }

  state.currentMatches = (matchesResult.data || []).map(m => ({ ...m, gw_number: state.currentGameweek.gw_number }));
  const bye = (byesResult.data || [])[0] || null;
  state.currentGameweekBye = bye ? { ...bye, player: getPlayerById(bye.player_id) } : null;
  state.matchesLoadedFromDatabase = true;
  publishState();
  return true;
}

// ---- Error State ----
function setDataError(message) {
  state.dataError = message || 'Tournament registry unavailable.';
  const banner = document.getElementById('dataStatus');
  if (banner) { banner.textContent = state.dataError; banner.hidden = false; }
}

function clearDataError() {
  state.dataError = null;
  const banner = document.getElementById('dataStatus');
  if (banner) { banner.textContent = ''; banner.hidden = true; }
}

// ---- State Publishing ----
export function publishState() {
  window.currentMatches = state.currentMatches;
  window.roster = state.roster;
  window.playersLoadedFromDatabase = state.playersLoadedFromDatabase;
  window.matchesLoadedFromDatabase = state.matchesLoadedFromDatabase;
  window.activeStatusFilter = state.activeStatusFilter;
  window.activeSearch = state.activeSearch;
  window.currentGameweek = state.currentGameweek;
  window.currentGameweekBye = state.currentGameweekBye;
  window.latestCompletedGameweek = state.latestCompletedGameweek;
  window.gwPointsLoaded = state.gwPointsLoaded;
  window.gwPointsGameweek = state.gwPointsGameweek;
  window.gwPointsByPlayerId = Object.fromEntries(state.gwPointsByPlayerId);
  window.dataError = state.dataError;
}

// ---- Initialization Orchestrator ----
export async function initializeTournamentData() {
  console.log('[TLF] Initializing tournament data...');

  // Ensure Supabase client is initialized before any queries
  await initSupabaseClient();

  const playersOk = await loadPlayersFromSupabase();
  const gameweeks = await loadGameweeksFromSupabase();

  state.currentGameweek = pickCurrentGameweek(gameweeks || []);
  state.latestCompletedGameweek = pickLatestCompletedGameweek(gameweeks || []);

  if (state.latestCompletedGameweek) await loadGameweekPoints(state.latestCompletedGameweek);
  if (state.currentGameweek) await loadCurrentGameweekMatches();

  syncPageLabels();
  publishState();
  console.log('[TLF] Tournament data initialized', { gw: state.currentGameweek?.gw_number, players: state.roster.length });
  return true;
}

// ---- Page Label Sync ----
export function syncPageLabels() {
  const gwLabel = getCurrentGwLabel();
  const kicker = document.getElementById('standingsKicker');
  const subtitle = document.getElementById('standingsSubtitle');
  const pointsHeader = document.getElementById('standingsPointsHeader');
  const dossierKicker = document.getElementById('dossierKicker');

  if (kicker) kicker.textContent = state.currentGameweek ? `Registry // ${gwLabel}` : 'Registry // Current';
  if (subtitle) subtitle.textContent = state.currentGameweek ? `Field order by current state • ${gwLabel} ${String(state.currentGameweek.status || '').toLowerCase()}` : 'Field order by current state • Registry unavailable';
  if (pointsHeader) pointsHeader.textContent = getPointsHeaderLabel();
  if (dossierKicker) dossierKicker.textContent = state.gwPointsGameweek ? `Field Registry // ${getPointsGwLabel()} Points` : 'Field Registry';
}

// ---- Filter/ Search State ----
export function setActiveFilter(filter) {
  const next = String(filter || 'ALL').trim().toUpperCase();
  state.activeStatusFilter = ['ALL', 'SAFE', 'NORMAL', 'DANGER', 'INFECTED'].includes(next) ? next : 'ALL';
}

export function setActiveSearch(search) {
  state.activeSearch = String(search || '').trim().toLowerCase();
}

export function getActiveFilter() { return state.activeStatusFilter; }
export function getActiveSearch() { return state.activeSearch; }
export function getRoster() { return state.roster; }
export function getCurrentMatches() { return state.currentMatches; }
export function getCurrentGameweek() { return state.currentGameweek; }
export function getCurrentGameweekBye() { return state.currentGameweekBye; }
export function isPlayersLoaded() { return state.playersLoadedFromDatabase; }
export function isMatchesLoaded() { return state.matchesLoadedFromDatabase; }
export function isGwPointsLoaded() { return state.gwPointsLoaded; }

// ---- Debug ----
export function getDebugState() {
  return { ...state, gwPointsByPlayerId: Object.fromEntries(state.gwPointsByPlayerId) };
}

export default {
  initializeTournamentData, loadPlayersFromSupabase, loadGameweeksFromSupabase,
  loadGameweekPoints, loadCurrentGameweekMatches, publishState, syncPageLabels,
  getPlayerById, getPlayerHearts, getDisplayHearts, isEliminated, getDisplayState,
  getStateClass, isInfectedPlayer, getThreatStatus, getThreatTone, getGameweekPoints,
  formatGameweekPoints, getCurrentGwLabel, getPointsGwLabel, getPointsHeaderLabel,
  getInitials, renderHeartMarks, getSortedRoster, getRankMap, normalizeStatus,
  escapeHTML, setActiveFilter, setActiveSearch, getActiveFilter, getActiveSearch,
  getRoster, getCurrentMatches, getCurrentGameweek, getCurrentGameweekBye,
  isPlayersLoaded, isMatchesLoaded, isGwPointsLoaded, getDebugState,
};

