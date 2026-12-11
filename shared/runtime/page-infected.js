/**
 * THE LAST OF FPL — Infected Page Logic (ESM)
 * STUB — To be implemented in Phase 1
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initInfected() {
  console.log('[TLF] Initializing Infected page... (STUB)');
  await initializeTournamentData();
  updateActiveNav('infected');
  initSidebarToggle();
  console.log('[TLF] Infected page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initInfected);
} else {
  initInfected();
}

export default initInfected;