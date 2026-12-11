/**
 * THE LAST OF FPL — Rules Page Logic (ESM)
 * STUB — To be implemented in Phase 1
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initRules() {
  console.log('[TLF] Initializing Rules page... (STUB)');
  await initializeTournamentData();
  updateActiveNav('rules');
  initSidebarToggle();
  console.log('[TLF] Rules page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initRules);
} else {
  initRules();
}

export default initRules;