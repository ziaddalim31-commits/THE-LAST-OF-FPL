/**
 * THE LAST OF FPL — Community Page Logic (ESM)
 * STUB — To be implemented in Phase 1
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initCommunity() {
  console.log('[TLF] Initializing Community page... (STUB)');
  await initializeTournamentData();
  updateActiveNav('community');
  initSidebarToggle();
  console.log('[TLF] Community page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initCommunity);
} else {
  initCommunity();
}

export default initCommunity;