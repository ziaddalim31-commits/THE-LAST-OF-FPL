/**
 * THE LAST OF FPL — Match Center Page Logic (ESM)
 * STUB — To be implemented in Phase 1
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initMatchCenter() {
  console.log('[TLF] Initializing Match Center page... (STUB)');
  await initializeTournamentData();
  updateActiveNav('match-center');
  initSidebarToggle();
  // TODO: Implement match center logic
  console.log('[TLF] Match Center page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initMatchCenter);
} else {
  initMatchCenter();
}

export default initMatchCenter;