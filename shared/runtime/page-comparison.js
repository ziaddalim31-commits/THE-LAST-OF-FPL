/**
 * THE LAST OF FPL — Player Comparison Page Logic (ESM)
 * STUB — New page, to be implemented in Phase 4
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initComparison() {
  console.log('[TLF] Initializing Player Comparison page... (STUB - NEW PAGE)');
  await initializeTournamentData();
  updateActiveNav('comparison');
  initSidebarToggle();
  console.log('[TLF] Player Comparison page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initComparison);
} else {
  initComparison();
}

export default initComparison;