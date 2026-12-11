/**
 * THE LAST OF FPL — Chapters Page Logic (ESM)
 * STUB — To be implemented in Phase 1
 */

import { initializeTournamentData } from './tournament-data.js';
import { updateActiveNav, initSidebarToggle } from './components.js';

async function initChapters() {
  console.log('[TLF] Initializing Chapters page... (STUB)');
  await initializeTournamentData();
  updateActiveNav('chapters');
  initSidebarToggle();
  console.log('[TLF] Chapters page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initChapters);
} else {
  initChapters();
}

export default initChapters;