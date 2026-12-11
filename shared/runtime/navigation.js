/**
 * THE LAST OF FPL — Navigation Module (ESM)
 * Handles active navigation state, sidebar toggle, and page detection.
 */

import { initSidebarToggle, updateActiveNav } from './components.js';

// ---- Page Detection ----
export function getCurrentPage() {
  const path = window.location.pathname;
  if (path === '/' || path === '/index.html' || path === '/public/index.html') return 'index';
  if (path === '/match-center' || path === '/match-center.html' || path === '/public/match-center.html') return 'match-center';
  if (path === '/match-history' || path === '/match-history.html' || path === '/public/match-history.html') return 'match-history';
  if (path === '/leaderboard' || path === '/leaderboard.html' || path === '/public/leaderboard.html') return 'leaderboard';
  if (path === '/chapters' || path === '/chapters.html' || path === '/public/chapters.html') return 'chapters';
  if (path === '/infected' || path === '/infected.html' || path === '/public/infected.html') return 'infected';
  if (path === '/activity' || path === '/activity.html' || path === '/public/activity.html') return 'activity';
  if (path === '/comparison' || path === '/comparison.html' || path === '/public/comparison.html') return 'comparison';
  if (path === '/community' || path === '/community.html' || path === '/public/community.html') return 'community';
  if (path === '/rules' || path === '/rules.html' || path === '/public/rules.html') return 'rules';
  if (path.startsWith('/admin')) return 'admin';
  return 'index';
}

// ---- Initialize Navigation ----
export function initializeNavigation() {
  const currentPage = getCurrentPage();

  // Update active states
  updateActiveNav(currentPage);

  // Initialize sidebar toggle
  initSidebarToggle();

  // Handle logo click (home)
  document.querySelectorAll('.logo-box').forEach(logo => {
    logo.addEventListener('click', () => { window.location.href = '/'; });
  });

  // Keyboard navigation for nav links
  document.querySelectorAll('.nav-btn, .sidebar-item').forEach(el => {
    el.addEventListener('keydown', e => {
      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
        const href = el.getAttribute('href') || el.dataset.href;
        if (href) window.location.href = href;
      }
    });
  });

  console.log('[TLF] Navigation initialized for page:', currentPage);
  return currentPage;
}

// ---- Programmatic Navigation ----
export function navigateTo(page) {
  const routes = {
    index: '/',
    'match-center': '/match-center',
    'match-history': '/match-history',
    leaderboard: '/leaderboard',
    chapters: '/chapters',
    infected: '/infected',
    activity: '/activity',
    comparison: '/comparison',
    community: '/community',
    rules: '/rules',
  };
  const href = routes[page] || '/';
  window.location.href = href;
}

// ---- Back/Forward Support ----
window.addEventListener('popstate', () => {
  initializeNavigation();
});

// ---- Export ----
export default { getCurrentPage, initializeNavigation, navigateTo };