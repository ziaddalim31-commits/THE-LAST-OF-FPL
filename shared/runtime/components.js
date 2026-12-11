/**
 * THE LAST OF FPL — Shared Component Renderers (ESM)
 * Reusable UI rendering functions extracted from script.js.
 */

import { escapeHTML, renderHeartMarks, getPlayerById, getPlayerHearts, getDisplayHearts, getDisplayState, getStateClass, isInfectedPlayer, getThreatStatus, getThreatTone, formatGameweekPoints, getCurrentGwLabel, getPointsGwLabel, normalizeStatus } from './tournament-data.js';
import { classNames } from './utils.js';

// ---- Status Chip Renderer ----
export function renderStatusChip(state, infected = false) {
  const displayState = normalizeStatus(state);
  const classes = classNames('status-chip', displayState.toLowerCase(), { infected });
  const label = infected ? 'INFECTED' : displayState;
  return `<span class="${classes}">${escapeHTML(label)}</span>`;
}

// ---- Heart Display Renderer ----
export function renderHeartsDisplay(hearts, showCount = true) {
  const h = getDisplayHearts({ hearts });
  const heartsHtml = renderHeartMarks(h);
  const countHtml = showCount ? `<span class="heart-count">${h}/3</span>` : '';
  return `<span class="hearts" role="img" aria-label="${h} of 3 hearts remaining">${heartsHtml}</span>${countHtml}`;
}

// ---- Threat Box Renderer ----
export function renderThreatBox(player) {
  const threat = getThreatStatus(player);
  const tone = getThreatTone(player);
  return `<span class="threat-box ${tone}"><span class="threat-dot" aria-hidden="true"></span>${escapeHTML(threat)}</span>`;
}

// ---- Survivor Table Row Renderer ----
export function renderSurvivorRow(player, rank) {
  const hearts = getDisplayHearts(player);
  const displayState = getDisplayState(player);
  const stateClass = getStateClass(player);
  const threat = getThreatStatus(player);
  const threatTone = getThreatTone(player);
  const infected = isInfectedPlayer(player);
  const points = formatGameweekPoints(player);
  const pointsLabel = getPointsGwLabel();

  return `
    <tr class="row-${stateClass}${infected ? ' row-infected' : ''}" data-player-id="${escapeHTML(player.id)}">
      <td class="cell-rank" data-label="Rank">${String(rank).padStart(2, '0')}</td>
      <td class="cell-player" data-label="Participant">
        <strong class="player-name">${escapeHTML(player.name)}</strong>
        ${infected ? '<span class="status infected c2-infected-tag">INFECTED</span>' : ''}
      </td>
      <td class="cell-state" data-label="Current state">
        <span class="status ${stateClass}">${escapeHTML(displayState)}</span>
      </td>
      <td class="cell-points" data-label="${escapeHTML(pointsLabel)} points">
        <strong>${points}</strong><span class="unit">PTS</span>
      </td>
      <td class="cell-hearts" data-label="Hearts">
        <span class="hearts" role="img" aria-label="${hearts} of 3 hearts remaining">${renderHeartMarks(hearts)}</span>
        <span class="heart-count">${hearts}/3</span>
      </td>
      <td class="cell-threat" data-label="Threat assessment">
        <span class="threat-box ${threatTone}"><span class="threat-dot" aria-hidden="true"></span>${escapeHTML(threat)}</span>
      </td>
    </tr>
  `;
}

// ---- Survivor Card (Dossier) Renderer ----
export function renderSurvivorCard(player, rank) {
    const hearts = getDisplayHearts(player);
    const displayState = getDisplayState(player);
    const stateClass = getStateClass(player);
    const threat = getThreatStatus(player);
    const threatTone = getThreatTone(player);
    const infected = isInfectedPlayer(player);
    const threatLabel = threat === 'ELIMINATED' ? 'ELIMINATED' : `${threat} THREAT`;
    const points = formatGameweekPoints(player);
    const pointsLabel = getPointsGwLabel();
    const rankLabel = rank === null || rank === undefined ? '—' : `#${String(rank).padStart(2, '0')}`;

    return `
    <article class="survivor-card ${stateClass}${infected ? ' c2-infected' : ''}" data-player-id="${escapeHTML(player.id)}" data-state="${stateClass}">
      <div class="survivor-top">
        <span class="survivor-rank">${rankLabel}</span>
        ${infected ? '<span class="status infected c2-infected-tag">INFECTED</span>' : ''}
        <span class="survivor-state">${escapeHTML(displayState)}</span>
      </div>
      <div class="survivor-identity">
        <span class="survivor-avatar" aria-hidden="true">${escapeHTML(getPlayerById(player.id)?.name?.split(' ').map(p => p[0]).join('') || '??')}</span>
        <div class="survivor-id">
          <h3 class="survivor-name">${escapeHTML(player.name)}</h3>
          <p class="survivor-points"><strong>${points}</strong> ${escapeHTML(pointsLabel)} PTS</p>
        </div>
      </div>
      <div class="survivor-vitals">
        <span class="survivor-hearts" role="img" aria-label="${hearts} of 3 hearts remaining">${renderHeartMarks(hearts)}</span>
        <span class="survivor-heart-count">${hearts}/3</span>
      </div>
      <div class="survivor-threat ${threatTone}">
        <span class="threat-dot" aria-hidden="true"></span>
        ${escapeHTML(threatLabel)}
      </div>
    </article>
  `;
}

// ---- Match Card Renderer ----
export function renderMatchCard(match, number = 0, type = 'other') {
  const playerA = getPlayerById(match.player_a_id);
  const playerB = getPlayerById(match.player_b_id);
  const matchNumber = number ? `MATCH ${String(number).padStart(2, '0')}` : `MATCH #${escapeHTML(match.id)}`;
  const status = String(match.status || 'PENDING').trim().toUpperCase();
  const statusClass = status.toLowerCase().replace(/[^a-z0-9]+/g, '-') || 'pending';
  const pointsA = Number(match.points_a);
  const pointsB = Number(match.points_b);
  const bothScored = match.points_a !== null && match.points_a !== undefined && match.points_a !== '' &&
                     match.points_b !== null && match.points_b !== undefined && match.points_b !== '';
  const isCompleted = status === 'COMPLETED';
  let winnerId = match.winner_id === null || match.winner_id === undefined ? null : String(match.winner_id);

  if (!winnerId && isCompleted && bothScored && Number.isFinite(pointsA) && Number.isFinite(pointsB) && pointsA !== pointsB) {
    winnerId = pointsA > pointsB ? String(match.player_a_id) : String(match.player_b_id);
  }
  const isDraw = isCompleted && !winnerId && bothScored && Number.isFinite(pointsA) && Number.isFinite(pointsB) && pointsA === pointsB;

  if (!playerA || !playerB) {
    return `
      <article class="match-card match-card--missing" data-match-id="${escapeHTML(match.id)}">
        <div class="match-card-head">
          <span class="match-number">${matchNumber}</span>
          <span class="match-badge unknown">DATA CHECK</span>
        </div>
        <div class="match-missing">
          <strong>Pairing unavailable</strong>
          <span>One or both player records could not be resolved.</span>
        </div>
      </article>
    `;
  }

  function playerMarkup(player, points) {
    const hearts = getDisplayHearts(player);
    const displayState = getDisplayState(player);
    const stateClass = getStateClass(player);
    const formattedPoints = points === null || points === undefined || points === '' || !Number.isFinite(Number(points))
      ? { value: '—', pending: true }
      : { value: String(Number(points)), pending: false };
    const result = isCompleted && winnerId ? (String(player.id) === winnerId ? 'winner' : 'loser') : '';
    const resultClass = result ? `is-${result}` : '';
    const drawClass = isDraw ? 'is-draw' : '';
    const resultTag = result ? `<span class="match-result-tag ${result}">${result === 'winner' ? 'WINNER' : 'LOSER'}</span>` : '';

    return `
      <div class="match-player state-${stateClass} ${resultClass} ${drawClass}" data-player-id="${escapeHTML(player.id)}">
        <span class="match-avatar" aria-hidden="true">${escapeHTML(getInitials(player.name))}</span>
        <button type="button" class="match-name match-name-trigger" title="View FPL lineup for ${escapeHTML(player.name)}" aria-haspopup="dialog" data-lineup-player="${escapeHTML(player.id)}">${escapeHTML(player.name)}</button>
        <span class="status ${stateClass}">${escapeHTML(displayState)}</span>
        ${isInfectedPlayer(player) ? '<span class="match-infected" role="img" aria-label="Infected">🦠 INFECTED</span>' : ''}
        ${resultTag}
        <div class="match-vitals">
          <span class="match-hearts" role="img" aria-label="${hearts} of 3 hearts remaining">${renderHeartMarks(hearts)}</span>
          <span class="match-points ${formattedPoints.pending ? 'is-pending' : ''}">
            <strong>${escapeHTML(formattedPoints.value)}</strong>
            <small>${escapeHTML(getCurrentGwLabel())} PTS</small>
          </span>
        </div>
      </div>
    `;
  }

  return `
    <article class="match-card match-card--${type}${isDraw ? ' match-card--draw' : ''}" data-match-id="${escapeHTML(match.id)}" data-match-status="${statusClass}" data-winner-id="${escapeHTML(winnerId || '')}">
      <div class="match-card-head">
        <span class="match-number">${matchNumber}</span>
        <span class="match-card-meta">
          ${isDraw ? '<span class="match-draw-badge">DRAW</span>' : ''}
          <span class="match-badge ${statusClass}">${escapeHTML(status)}</span>
        </span>
      </div>
      <div class="match-body">
        ${playerMarkup(playerA, match.points_a)}
        <div class="match-vs${isDraw ? ' is-draw' : ''}" aria-hidden="true">${isDraw ? 'DRAW' : 'VS'}</div>
        ${playerMarkup(playerB, match.points_b)}
      </div>
    </article>
  `;
}

// ---- Bye Card Renderer ----
export function renderByeCard(bye) {
  if (!bye) return '<div class="group-message">No bye is registered for this gameweek.</div>';

  const player = bye.player;
  if (!player) return `
    <article class="match-bye-card" data-bye-player-id="${escapeHTML(bye.player_id)}">
      <div class="match-bye-head"><span class="c2-label">BYE // NO MATCH</span><span class="match-badge bye">BYE</span></div>
      <p class="match-bye-note">Bye record exists but the player record could not be resolved.</p>
    </article>
  `;

  const hearts = getDisplayHearts(player);
  const displayState = getDisplayState(player);
  const stateClass = getStateClass(player);

  return `
    <article class="match-bye-card" data-bye-player-id="${escapeHTML(player.id)}">
      <div class="match-bye-head"><span class="c2-label">BYE // NO MATCH</span><span class="match-badge bye">BYE</span></div>
      <div class="match-bye-body">
        <span class="match-avatar" aria-hidden="true">${escapeHTML(getInitials(player.name))}</span>
        <div class="match-bye-id">
          <h3 class="match-bye-name">${escapeHTML(player.name)}</h3>
          <div class="match-bye-tags">
            <span class="status ${stateClass}">${escapeHTML(displayState)}</span>
            ${isInfectedPlayer(player) ? '<span class="match-infected" role="img" aria-label="Infected">🦠 INFECTED</span>' : ''}
          </div>
          <div class="match-vitals">
            <span class="match-hearts" role="img" aria-label="${hearts} of 3 hearts remaining">${renderHeartMarks(hearts)}</span>
            <span class="heart-count">${hearts}/3</span>
          </div>
        </div>
      </div>
      <p class="match-bye-note">No fixture this gameweek — the survivor advances without a match.</p>
    </article>
  `;
}

// ---- Podium Renderer ----
export function renderPodium(activePlayers, rankMap) {
  if (!activePlayers || activePlayers.length === 0) return `
    <div class="podium-empty" role="status">
      <span class="podium-empty-title">NO ACTIVE SURVIVORS</span>
      <span class="podium-empty-text">No active player is currently registered.</span>
    </div>
  `;

  const places = ['FIRST', 'SECOND', 'THIRD'];
  return activePlayers.slice(0, 3).map((player, index) => {
    const rank = rankMap.get(String(player.id)) || '—';
    const hearts = getPlayerHearts(player);
    const state = getDisplayState(player);
    const infected = isInfectedPlayer(player);
    return `
      <article class="podium-card podium-place-${index + 1}" data-player-id="${escapeHTML(player.id)}">
        <div class="podium-card-head">
          <span class="podium-place-label">${places[index]}</span>
          <span class="podium-rank">#${String(rank).padStart(2, '0')}</span>
        </div>
        <div class="podium-player-name">${escapeHTML(player.name)}</div>
        <div class="podium-player-tags">
          <span class="status ${getStateClass(player)}">${escapeHTML(state)}</span>
          ${infected ? '<span class="status infected c2-infected-tag">INFECTED</span>' : ''}
        </div>
        <div class="podium-vitals">
          <span class="podium-hearts">${renderHeartMarks(hearts)}</span>
          <span class="podium-heart-count">${hearts}/3</span>
        </div>
        <div class="podium-points">
          <strong>${formatGameweekPoints(player)}</strong>
          <span>${escapeHTML(getPointsGwLabel())} PTS</span>
        </div>
      </article>
    `;
  }).join('');
}

// ---- Infected Case Card Renderer ----
export function renderInfectedCard(player, index) {
  const hearts = getPlayerHearts(player);
  const displayState = getDisplayState(player);
  const stateClass = getStateClass(player);
  const threat = getThreatStatus(player);
  const threatTone = getThreatTone(player);

  return `
    <article class="c2-infected-card" data-player-id="${escapeHTML(player.id)}">
      <header class="c2-infected-card-head">
        <span class="c2-file-no">Case File ${String(index + 1).padStart(2, '0')}</span>
        <span class="status infected">Infected</span>
      </header>
      <div class="c2-infected-identity">
        <span class="c2-infected-avatar" aria-hidden="true">${escapeHTML(getInitials(player.name))}</span>
        <div>
          <h3 class="c2-infected-name">${escapeHTML(player.name)}</h3>
          <span class="c2-infected-sub">Confirmed Case // Sector 02</span>
        </div>
      </div>
      <dl class="c2-infected-data">
        <div class="c2-infected-row"><dt>Current State</dt><dd><span class="status ${stateClass}">${escapeHTML(displayState)}</span></dd></div>
        <div class="c2-infected-row"><dt>Hearts</dt><dd><span class="hearts" role="img" aria-label="${hearts} of 3 hearts remaining">${renderHeartMarks(hearts)}</span><span class="heart-count">${hearts}/3</span></dd></div>
        <div class="c2-infected-row"><dt>${escapeHTML(getPointsGwLabel())} Points</dt><dd><strong class="c2-infected-pts">${formatGameweekPoints(player)}</strong><span class="unit">PTS</span></dd></div>
        <div class="c2-infected-row"><dt>Threat</dt><dd><span class="threat-box ${threatTone}"><span class="threat-dot" aria-hidden="true"></span>${escapeHTML(threat)}</span></dd></div>
      </dl>
      <footer class="c2-infected-card-foot"><span>Registry // Supabase</span><span>Confirmed</span></footer>
    </article>
  `;
}

// ---- Chapter Row Renderer ----
export function renderChapterRow(chapter, index, total) {
  const isStart = index === 0 || (index > 0 && chapter.group !== total[index - 1].group);
  const isEnd = index === total.length - 1 || (index < total.length - 1 && chapter.group !== total[index + 1].group);
  const statusClass = chapter.status === 'completed' ? 'completed' : (chapter.status === 'active' ? 'active-now' : 'locked');
  const badgeClass = chapter.status === 'completed' ? 'COMPLETED' : (chapter.status === 'active' ? 'ACTIVE' : 'LOCKED');
  const badgeTagClass = chapter.status === 'completed' ? '' : (chapter.status === 'active' ? 'active-tag' : 'lock-tag');
  const flag = chapter.status === 'active' ? '<span class="c2-current-flag" aria-hidden="true">Current Sector</span>' : '';

  return `
    <div class="chapter-row ${statusClass} c2-file ${isStart ? 'c2-file-start' : ''} ${isEnd ? 'c2-file-end' : ''}" style="--chapter-art: url('${escapeHTML(chapter.image)}');">
      ${flag}
      <div class="chapter-content-wrapper">
        <div class="chap-status-badge ${badgeTagClass}">${badgeClass}</div>
        <div class="chap-info">
          <h3>${escapeHTML(chapter.title)}</h3>
          <span class="chap-span">${escapeHTML(chapter.span)}</span>
          <p lang="ar" dir="rtl">${escapeHTML(chapter.descriptionAr)}</p>
          ${chapter.descriptionEn ? `<p class="c2-active-brief" lang="en">${escapeHTML(chapter.descriptionEn)}</p>` : ''}
        </div>
      </div>
      <figure class="chapter-visual">
        <img src="${escapeHTML(chapter.image)}" alt="${escapeHTML(chapter.alt)}" width="1280" height="731" loading="lazy">
        <span class="chapter-visual-tag" aria-hidden="true">FIELD RECORD</span>
      </figure>
    </div>
  `;
}

// ---- Filter Label Sync ----
export function syncFilterLabels(roster, playersLoaded) {
  const stateCounts = {
    ALL: roster.length,
    SAFE: roster.filter(p => getDisplayState(p) === 'SAFE').length,
    NORMAL: roster.filter(p => getDisplayState(p) === 'NORMAL').length,
    DANGER: roster.filter(p => getDisplayState(p) === 'DANGER').length,
    INFECTED: roster.filter(isInfectedPlayer).length,
  };

  document.querySelectorAll('[data-filter]').forEach(button => {
    const key = button.dataset.filter;
    if (!(key in stateCounts)) return;
    button.textContent = playersLoaded ? `${key} (${stateCounts[key]})` : `${key} (—)`;
  });
}

// ---- Search Clear Sync ----
export function syncSearchClear() {
  const searchInput = document.getElementById('playerSearch');
  const clearButton = document.getElementById('searchClear');
  if (!searchInput || !clearButton) return;
  clearButton.hidden = searchInput.value.length === 0;
}

// ---- Data Status Banner ----
export function setDataStatus(message, isError = false) {
  const banner = document.getElementById('dataStatus');
  if (!banner) return;
  banner.textContent = message;
  banner.hidden = false;
  banner.style.borderColor = isError ? 'var(--danger)' : 'var(--accent)';
}

export function clearDataStatus() {
  const banner = document.getElementById('dataStatus');
  if (banner) { banner.textContent = ''; banner.hidden = true; }
}

// ---- Navigation Active State ----
export function updateActiveNav(currentPage) {
  document.querySelectorAll('.nav-btn, .sidebar-item').forEach(el => {
    const isActive = el.dataset.page === currentPage;
    el.classList.toggle('active', isActive);
    el.setAttribute('aria-current', isActive ? 'page' : 'false');
    if (el.tagName === 'A') el.toggleAttribute('aria-current', isActive);
  });
}

// ---- Sidebar Toggle ----
export function initSidebarToggle() {
  const sidebar = document.getElementById('sidebar');
  const overlay = document.getElementById('sidebarOverlay');
  const toggle = document.getElementById('sidebarToggle');
  const navToggle = document.getElementById('navToggle');
  const navLinks = document.getElementById('navLinks');

  function openSidebar() {
    sidebar?.classList.add('open');
    overlay?.classList.add('open');
    toggle?.setAttribute('aria-expanded', 'true');
  }

  function closeSidebar() {
    sidebar?.classList.remove('open');
    overlay?.classList.remove('open');
    toggle?.setAttribute('aria-expanded', 'false');
    navLinks?.classList.remove('open');
    navToggle?.setAttribute('aria-expanded', 'false');
  }

  function toggleSidebar() {
    sidebar?.classList.contains('open') ? closeSidebar() : openSidebar();
  }

  toggle?.addEventListener('click', toggleSidebar);
  overlay?.addEventListener('click', closeSidebar);
  navToggle?.addEventListener('click', () => {
    navLinks?.classList.toggle('open');
    navToggle?.setAttribute('aria-expanded', navLinks?.classList.contains('open') || 'false');
  });

  // Close on nav link click
  document.querySelectorAll('.sidebar-item, .nav-btn').forEach(el => {
    el.addEventListener('click', () => { if (window.innerWidth < 1024) closeSidebar(); });
  });

  // Keyboard: Escape closes
  document.addEventListener('keydown', e => { if (e.key === 'Escape') closeSidebar(); });

  // Resize handler
  window.addEventListener('resize', () => {
    if (window.innerWidth >= 1024) closeSidebar();
  });
}

export default {
  renderStatusChip, renderHeartsDisplay, renderThreatBox,
  renderSurvivorRow, renderSurvivorCard, renderMatchCard, renderByeCard,
  renderPodium, renderInfectedCard, renderChapterRow,
  syncFilterLabels, syncSearchClear, setDataStatus, clearDataStatus,
  updateActiveNav, initSidebarToggle,
};