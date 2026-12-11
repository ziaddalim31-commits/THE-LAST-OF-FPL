/**
 * THE LAST OF FPL — Activity Center Page Logic (ESM)
 * STUB — New page, to be implemented in Phase 4
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initActivity() {
  console.log('[TLF] Initializing Activity Center page... (STUB - NEW PAGE)');
  await initializeTournamentData();
  updateActiveNav('activity');
  initSidebarToggle();
  console.log('[TLF] Activity Center page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initActivity);
} else {
  initActivity();
}

export default initActivity;