/**
 * THE LAST OF FPL — Match History Page Logic (ESM)
 * STUB — New page, to be implemented in Phase 4
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initMatchHistory() {
  console.log('[TLF] Initializing Match History page... (STUB - NEW PAGE)');
  await initializeTournamentData();
  updateActiveNav('match-history');
  initSidebarToggle();
  console.log('[TLF] Match History page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initMatchHistory);
} else {
  initMatchHistory();
}

export default initMatchHistory;