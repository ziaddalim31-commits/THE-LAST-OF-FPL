/**
 * THE LAST OF FPL — Dashboard Page Logic (ESM)
 * STUB — To be implemented in Phase 1
 */

import { initializeTournamentData } from './tournament-data.js';
import { initializeNavigation } from './navigation.js';

async function initDashboard() {
  console.log('[TLF] Initializing Dashboard page... (STUB)');
  await initializeTournamentData();
  initializeNavigation();
  // TODO: Implement dashboard-specific logic
  console.log('[TLF] Dashboard page ready (STUB)');
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initDashboard);
} else {
  initDashboard();
}

export default initDashboard;