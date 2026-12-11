/**
 * THE LAST OF FPL — Leaderboard Page Logic (ESM)
 * Handles standings table, filters, search, podium, and survivor cards.
 */

import { initializeTournamentData, publishState, getRoster, getSortedRoster, getRankMap, isPlayersLoaded, getActiveFilter, getActiveSearch, setActiveFilter, setActiveSearch, getDisplayState } from './tournament-data.js';
import { renderSurvivorRow, renderSurvivorCard, renderPodium, syncFilterLabels, syncSearchClear } from './components.js';
import { initializeNavigation } from './navigation.js';
import { debounce } from './utils.js';

// ---- DOM Elements ----
const standingsTable = document.getElementById('standingsTable');
const survivorCards = document.getElementById('survivorCards');
const inactiveCards = document.getElementById('inactiveCards');
const inactiveCount = document.getElementById('inactiveCount');
const podiumContainer = document.getElementById('leaderboard-podium');
const dossierCount = document.getElementById('survivorDossierCount');
const filterButtons = document.querySelectorAll('[data-filter]');
const searchInput = document.getElementById('playerSearch');
const searchClear = document.getElementById('searchClear');

// ---- State ----
let currentFilter = 'ALL';
let currentSearch = '';

// ---- Render Functions ----
function renderStandings() {
  if (!standingsTable) return;
  const roster = getRoster().filter(player => player.is_active !== false);
  if (!roster.length || !isPlayersLoaded()) {
    standingsTable.innerHTML = `
      <tr class="table-empty"><td colspan="6">
        <div class="empty-state">
          <span class="empty-state-mark" aria-hidden="true"></span>
          <span class="empty-state-title">No survivors found</span>
          <span class="empty-state-text">Adjust the state filter or clear the search to restore the registry.</span>
        </div>
      </td></tr>
    `;
    return;
  }

  const filtered = roster.filter(player => {
    const matchesSearch = String(player.name || '').toLowerCase().includes(currentSearch);
    const matchesFilter = currentFilter === 'ALL' ||
      (currentFilter === 'INFECTED' ? player.is_infected === true : getDisplayState(player) === currentFilter);
    return matchesSearch && matchesFilter;
  });

  const sorted = getSortedRoster(filtered);
  const rankMap = getRankMap();

  standingsTable.innerHTML = sorted.map((player, i) => renderSurvivorRow(player, rankMap.get(String(player.id)) || i + 1)).join('');
}

function renderSurvivorCards() {
  if (!survivorCards) return;
  const roster = getRoster().filter(player => player.is_active !== false);
  if (!roster.length || !isPlayersLoaded()) {
    survivorCards.innerHTML = `
      <div class="dossier-empty">
        <span class="empty-state-mark" aria-hidden="true"></span>
        <span class="empty-state-title">No survivors found</span>
        <span class="empty-state-text">Try another name or switch back to ALL.</span>
      </div>
    `;
    return;
  }

  const filtered = roster.filter(player => {
    const matchesSearch = String(player.name || '').toLowerCase().includes(currentSearch);
    const matchesFilter = currentFilter === 'ALL' ||
      (currentFilter === 'INFECTED' ? player.is_infected === true : getDisplayState(player) === currentFilter);
    return matchesSearch && matchesFilter;
  });

  const sorted = getSortedRoster(filtered);
  const rankMap = getRankMap();

  survivorCards.innerHTML = sorted.map((player, i) => renderSurvivorCard(player, rankMap.get(String(player.id)) || i + 1)).join('');
}

function renderInactiveCards() {
  if (!inactiveCards) return;
  const inactive = getRoster().filter(player => player.is_active === false);
  const filtered = inactive.filter(player => String(player.name || '').toLowerCase().includes(currentSearch));
  inactiveCards.innerHTML = filtered.length
    ? filtered.map(player => renderSurvivorCard(player, null)).join('')
    : '<div class="dossier-empty"><span class="empty-state-title">No inactive survivors</span></div>';
  if (inactiveCount) {
    inactiveCount.textContent = `${filtered.length} INACTIVE`;
  }
}

function renderLeaderboardPodium() {
  if (!podiumContainer) return;
  if (!isPlayersLoaded()) {
    podiumContainer.innerHTML = `
      <div class="podium-empty" role="status">
        <span class="podium-empty-title">SURVIVOR RANKING UNAVAILABLE</span>
        <span class="podium-empty-text">The active player registry could not be loaded.</span>
      </div>
    `;
    return;
  }

  const activePlayers = getSortedRoster(getRoster().filter(p => p.is_active === true)).slice(0, 3);
  const rankMap = getRankMap();
  podiumContainer.innerHTML = renderPodium(activePlayers, rankMap);
}

function renderAll() {
  renderStandings();
  renderSurvivorCards();
  renderInactiveCards();
  renderLeaderboardPodium();
  syncFilterLabels(getRoster().filter(player => player.is_active !== false), isPlayersLoaded());
  syncSearchClear();
  updateDossierCount();
}

function updateDossierCount() {
  if (!dossierCount) return;
  const roster = getRoster().filter(player => player.is_active !== false);
  const filtered = roster.filter(player => {
    const matchesSearch = String(player.name || '').toLowerCase().includes(currentSearch);
    const matchesFilter = currentFilter === 'ALL' ||
      (currentFilter === 'INFECTED' ? player.is_infected === true : getDisplayState(player) === currentFilter);
    return matchesSearch && matchesFilter;
  });
  dossierCount.textContent = isPlayersLoaded()
    ? `${filtered.length} ${filtered.length === 1 ? 'SURVIVOR' : 'SURVIVORS'} DISPLAYED`
    : '— SURVIVORS DISPLAYED';
}

// ---- Event Handlers ----
function handleFilterChange(filter, button) {
  const nextFilter = String(filter).trim().toUpperCase();
  currentFilter = ['ALL', 'SAFE', 'NORMAL', 'DANGER', 'INFECTED'].includes(nextFilter) ? nextFilter : 'ALL';

  filterButtons.forEach(btn => {
    const active = btn.dataset.filter === currentFilter;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-pressed', String(active));
  });

  setActiveFilter(currentFilter);
  renderAll();
}

function handleSearch(search) {
  currentSearch = String(search || '').trim().toLowerCase();
  setActiveSearch(currentSearch);
  renderAll();
}

// ---- Initialize ----
async function initLeaderboard() {
  console.log('[TLF] Initializing Leaderboard page...');

  // Initialize tournament data (shared across pages)
  await initializeTournamentData();

  // Initialize navigation (active states, sidebar, logo click, keyboard nav)
  initializeNavigation();

  // Bind filter buttons
  filterButtons.forEach(btn => {
    btn.addEventListener('click', () => handleFilterChange(btn.dataset.filter, btn));
  });

  // Bind search
  const debouncedSearch = debounce(handleSearch, 150);
  searchInput?.addEventListener('input', e => debouncedSearch(e.target.value));
  searchInput?.addEventListener('search', e => debouncedSearch(e.target.value));
  searchInput?.addEventListener('keydown', e => {
    if (e.key === 'Escape' && searchInput.value) {
      e.preventDefault();
      searchInput.value = '';
      searchInput.focus();
      handleSearch('');
    }
  });

  searchClear?.addEventListener('click', () => {
    searchInput.value = '';
    searchInput.focus();
    handleSearch('');
  });

  syncSearchClear();

  // Initial render
  renderAll();

  // Listen for data updates
  window.addEventListener('tlf:data-updated', renderAll);

  console.log('[TLF] Leaderboard page ready');
}

// Auto-init on DOM ready
if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initLeaderboard);
} else {
  initLeaderboard();
}

export default initLeaderboard;