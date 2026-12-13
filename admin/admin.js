
"use strict";

const supabaseConfig = window.TLF_SUPABASE_CONFIG;

if (!supabaseConfig) {
  throw new Error("SUPABASE_CONFIG_MISSING");
}

const supabaseClient = window.supabase.createClient(
  supabaseConfig.url,
  supabaseConfig.publishableKey
);

const loginPanel = document.getElementById("login-panel");
const dashboard = document.getElementById("dashboard");
const loginForm = document.getElementById("login-form");
const loginButton = document.getElementById("login-button");
const logoutButton = document.getElementById("logout-button");
const message = document.getElementById("message");
const adminEmail = document.getElementById("admin-email");

const recoveryPanel = document.getElementById("recovery-panel");
const recoveryForm = document.getElementById("recovery-form");
const newPasswordInput = document.getElementById("new-password");
const confirmPasswordInput = document.getElementById("confirm-password");
const forgotPasswordButton = document.getElementById("forgot-password-button");
let recoveryMode = false;

const adminData = document.getElementById("admin-data");
let initialResultsPreviewAttempted = false;

function escapeHTML(value) {
  return String(value ?? "").replace(/[&<>"']/g, (char) => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    '"': "&quot;",
    "'": "&#039;"
  })[char]);
}

async function loadAdminData(accessToken) {
  adminData.innerHTML = "<p>LOADING TOURNAMENT DATA...</p>";

  try {
    const response = await fetch("/api/admin", {
      method: "GET",
      headers: {
        Authorization: `Bearer ${accessToken}`
      }
    });

    const result = await response.json();

    if (!response.ok) {
      throw new Error(result.error || "DATA_LOAD_FAILED");
    }

    adminData.innerHTML = `
      <h2>TOURNAMENT DATABASE</h2>
      <p>PLAYERS: ${result.players.length}</p>
      <p>GAMEWEEK: GW${result.gameweek.gw_number}</p>
      <p>MATCHES: ${result.matches.length}</p>
      <p>BYES: ${result.byes.length}</p>
    `;
    renderMatchManagement(result);
  } catch (error) {
    console.error("Admin data error:", error);
    adminData.innerHTML =
      "<p>COULD NOT LOAD TOURNAMENT DATA. CHECK API CONNECTION.</p>";
  }
}
function showMessage(text, success = false) {
  message.textContent = text;
  message.style.color = success ? "#a9d995" : "#d66d63";
}

function showDashboard(user) {
  loginPanel.hidden = true;
  dashboard.hidden = false;
  adminEmail.textContent = user.email || "Authorized administrator";
}

function showLogin() {
  dashboard.hidden = true;
  if (recoveryPanel) recoveryPanel.hidden = true;
  loginPanel.hidden = false;
}

function showRecovery() {
  recoveryMode = true;
  loginPanel.hidden = true;
  dashboard.hidden = true;
  if (recoveryPanel) recoveryPanel.hidden = false;
  showMessage("");
}

async function verifyAdmin() {
  const { data: sessionData, error: sessionError } =
    await supabaseClient.auth.getSession();

  if (sessionError || !sessionData.session) {
    showLogin();
    return false;
  }

  if (recoveryMode) {
    showRecovery();
    return true;
  }

  const { data, error } = await supabaseClient.rpc("is_site_admin");

  if (error || data !== true) {
    await supabaseClient.auth.signOut();
    showLogin();
    showMessage("ACCESS DENIED — This account is not authorized.");
    return false;
  }
showDashboard(sessionData.session.user);

await loadAdminData(sessionData.session.access_token);

if (!initialResultsPreviewAttempted) {
  initialResultsPreviewAttempted = true;
  await loadInitialResultsPreview(sessionData.session.access_token);
}

return true;
}

loginForm.addEventListener("submit", async (event) => {
  event.preventDefault();

  const email = document.getElementById("email").value.trim();
  const password = document.getElementById("password").value;

  loginButton.disabled = true;
  loginButton.textContent = "AUTHENTICATING...";
  showMessage("");

  try {
    const { error } = await supabaseClient.auth.signInWithPassword({
      email,
      password
    });

    if (error) {
      console.error("Supabase signInWithPassword error:", error);
      const status = error.status ?? error.statusCode ?? "n/a";
      showMessage(`LOGIN FAILED — ${error.message || "unknown error"} (status ${status}).`);
      return;
    }

    const authorized = await verifyAdmin();

    if (authorized) {
      showMessage("");
    }
  } catch (error) {
    console.error("Admin login error:", error);
    showMessage("A connection error occurred. Please try again.");
  } finally {
    loginButton.disabled = false;
    loginButton.textContent = "AUTHENTICATE";
  }
});

logoutButton.addEventListener("click", async () => {
  await supabaseClient.auth.signOut();
  showLogin();
  loginForm.reset();
  showMessage("You have been logged out.", true);
});

forgotPasswordButton.addEventListener("click", async () => {
  const email = document.getElementById("email").value.trim();
  if (!email) {
    showMessage("ENTER YOUR ADMIN EMAIL FIRST.");
    return;
  }
  const redirectTo = `${window.location.origin}/admin/`;
  const { error } = await supabaseClient.auth.resetPasswordForEmail(email, { redirectTo });
  if (error) {
    console.error("Password recovery request error:", error);
    showMessage(`RECOVERY REQUEST FAILED — ${error.message || "unknown error"}.`);
    return;
  }
  showMessage("PASSWORD RESET EMAIL SENT — CHECK YOUR INBOX.", true);
});

recoveryForm.addEventListener("submit", async (event) => {
  event.preventDefault();
  const newPassword = newPasswordInput.value;
  const confirmPassword = confirmPasswordInput.value;

  if (!newPassword) {
    showMessage("NEW PASSWORD CANNOT BE EMPTY.");
    return;
  }
  if (newPassword !== confirmPassword) {
    showMessage("PASSWORDS DO NOT MATCH.");
    return;
  }

  const { error } = await supabaseClient.auth.updateUser({ password: newPassword });
  if (error) {
    console.error("Password update error:", error);
    showMessage(`PASSWORD UPDATE FAILED — ${error.message || "unknown error"}.`);
    return;
  }

  recoveryMode = false;
  recoveryForm.reset();
  showLogin();
  showMessage("PASSWORD UPDATED SUCCESSFULLY — YOU CAN NOW SIGN IN.", true);
});

supabaseClient.auth.onAuthStateChange((event) => {
  if (event === "PASSWORD_RECOVERY") {
    showRecovery();
  }
});

verifyAdmin().catch((error) => {
  console.error("Admin verification error:", error);
  showLogin();
  showMessage("Could not verify administrator access.");
});


const previewButton = document.getElementById("preview-gameweek-button");
const previewPanel = document.getElementById("gameweek-preview");

let lastPreviewToken = null;
let lastPreviewByePlayerId = null;
let lastPreviewGameweekId = null;

function renderGameweekPreview(preview, previewToken, confirmationInputs = {}) {
  lastPreviewToken = previewToken || null;
  lastPreviewByePlayerId = confirmationInputs.bye_player_id ?? null;
  lastPreviewGameweekId = confirmationInputs.gameweek_id ?? null;
  const rows = preview.results.map((result) => {
    const winnerIsA = String(result.winner_id) === String(result.player_a_id);
    const winnerPoints = winnerIsA ? result.points_a : result.points_b;
    const loserPoints = winnerIsA ? result.points_b : result.points_a;
    const tieValues = result.tiebreak && result.tiebreak.values;
    const decision = tieValues
      ? `${result.winner_method} (Winner: ${tieValues[String(result.winner_id)]} · Opponent: ${tieValues[String(winnerIsA ? result.player_b_id : result.player_a_id)]})`
      : result.winner_method;
    return `
      <tr>
        <td>${escapeHTML(result.winner.name)}</td>
        <td>${winnerPoints} – ${loserPoints}</td>
        <td>${escapeHTML(result.loser.name)}</td>
        <td>${escapeHTML(decision)}</td>
      </tr>
    `;
  }).join("");

  const updates = preview.player_updates.map((player) => {
    const before = player.before || {};
    const beforeInfection = before.is_infected ? "INFECTED" : "CLEAR";
    const afterInfection = player.is_infected ? "INFECTED" : "CLEAR";
    const beforeState = before.is_active ? "ACTIVE" : "ELIMINATED";
    const afterState = player.is_active ? "ACTIVE" : "ELIMINATED";
    return `
      <tr>
        <td>${escapeHTML(player.player_name || player.player_id)} (#${escapeHTML(player.player_id)})</td>
        <td>${escapeHTML(before.status)} → ${escapeHTML(player.status)}</td>
        <td>${before.hearts}/3 → ${player.hearts}/3</td>
        <td>${beforeInfection} → ${afterInfection}</td>
        <td>${beforeState} → ${afterState}</td>
      </tr>
    `;
  }).join("");

  const byeText = preview.byes.length
    ? preview.byes.map(bye => escapeHTML(bye.name || bye.player_id)).join(", ")
    : "No bye";
  const nextFixtures = preview.next_gameweek_fixture_details;
  const nextFixtureText = nextFixtures === null || nextFixtures === undefined
    ? "No next gameweek — GW14 ends the chapter."
    : `GW${Number(preview.gameweek.gw_number) + 1}: ${nextFixtures.map(match => `${escapeHTML(match.player_a_name || match.player_a_id)} vs ${escapeHTML(match.player_b_name || match.player_b_id)}`).join(", ") || "No matches"}${preview.next_gameweek_bye_player_id === null ? "" : ` · BYE: ${escapeHTML(preview.next_gameweek_bye_player_name || preview.next_gameweek_bye_player_id)}`}`;

  previewPanel.innerHTML = `
    <h3>GW${preview.gameweek.gw_number} — RESULTS PREVIEW</h3>
    <p>FPL: ${escapeHTML(preview.fpl.status)} · Updated: ${escapeHTML(preview.fpl.updated_at || "—")}</p>
    <p>Matches: ${preview.summary.matches} · Active players: ${preview.summary.active_players} · Eliminations: ${preview.summary.eliminations} · Infection transfers: ${preview.summary.infection_transfers}</p>
    <p>BYE: ${byeText}</p>
    <p><strong>Next round included in this atomic confirmation:</strong> ${nextFixtureText}</p>
    <h4>Fixture results</h4>
    <div class="table-scroll"><table><thead><tr><th>Winner</th><th>Winner – opponent points</th><th>Opponent</th><th>Decision</th></tr></thead><tbody>${rows}</tbody></table></div>
    <h4>Survivor changes</h4>
    <div class="table-scroll"><table><thead><tr><th>Player</th><th>Status (before → after)</th><th>Hearts (before → after)</th><th>Infection (before → after)</th><th>State (before → after)</th></tr></thead><tbody>${updates}</tbody></table></div>
    <p><strong>PREVIEW ONLY — no tournament data has been changed.</strong></p>
    <button id="confirm-results-button" type="button" ${lastPreviewToken ? "" : "disabled"}>CONFIRM AND SAVE RESULTS</button>
  `;
}

async function loadInitialResultsPreview(accessToken) {
  if (!previewButton || !previewPanel || !accessToken) return;

  previewButton.disabled = true;
  previewButton.textContent = "AUTOMATICALLY CHECKING FPL...";
  previewPanel.textContent = "Checking whether the current gameweek is final and preparing a read-only results preview...";

  try {
    const result = await requestGameweekResultsPreview(accessToken);
    if (!result) return;
    renderGameweekPreview(result.preview, result.preview_token, result.confirmation_inputs);
    setupConfirmResultsButton();
    showMessage("AUTOMATIC CHECK COMPLETE — RESULTS ARE READY FOR YOUR REVIEW.", true);
  } catch (error) {
    previewPanel.textContent = `AUTOMATIC CHECK: ${error.message}. You can retry with the Generate Results Preview button. No database changes were made.`;
  } finally {
    previewButton.disabled = false;
    previewButton.textContent = "GENERATE RESULTS PREVIEW";
  }
}

if (previewButton) {
  previewButton.addEventListener("click", async () => {
    const { data: sessionData } = await supabaseClient.auth.getSession();
    const accessToken = sessionData && sessionData.session && sessionData.session.access_token;
    if (!accessToken) {
      showMessage("SESSION EXPIRED — Please authenticate again.");
      showLogin();
      return;
    }

    previewButton.disabled = true;
    previewButton.textContent = "FETCHING FPL & CALCULATING...";
    previewPanel.textContent = "Checking final FPL data and validating fixtures...";
    try {
      const result = await requestGameweekResultsPreview(accessToken);
      if (!result) return;
      renderGameweekPreview(result.preview, result.preview_token, result.confirmation_inputs);
      setupConfirmResultsButton();
      showMessage("PREVIEW GENERATED — DATABASE UNCHANGED.", true);
    } catch (error) {
      previewPanel.textContent = `PREVIEW BLOCKED: ${error.message}. No database changes were made.`;
      showMessage("Could not generate a safe results preview.");
    } finally {
      previewButton.disabled = false;
      previewButton.textContent = "GENERATE RESULTS PREVIEW";
    }
  });
}

async function requestGameweekResultsPreview(accessToken, byePlayerId = null) {
  const endpoint = byePlayerId
    ? `/api/admin/preview?bye_player_id=${encodeURIComponent(byePlayerId)}`
    : "/api/admin/preview";
  const response = await fetch(endpoint, {
    method: "GET",
    headers: { Authorization: `Bearer ${accessToken}` }
  });
  const result = await response.json();
  if (!response.ok || !result.success) {
    if (result.error === "BYE_PLAYER_SELECTION_REQUIRED" && Array.isArray(result.bye_candidates)) {
      renderResultsByeSelection(result.bye_candidates, accessToken);
      return null;
    }
    const detail = typeof result.detail === "string" ? result.detail
      : result.detail && typeof result.detail === "object" ? JSON.stringify(result.detail) : "";
    throw new Error(detail || result.error || "PREVIEW_FAILED");
  }
  return result;
}

function renderResultsByeSelection(candidates, accessToken) {
  const options = candidates.map(player =>
    `<option value="${escapeHTML(player.id)}">${escapeHTML(player.name)} — ${escapeHTML(player.status)} — ${escapeHTML(player.hearts)}/3 hearts</option>`
  ).join("");
  previewPanel.innerHTML = `<h3>NEXT-ROUND BYE PLAYER REQUIRED</h3><p>Select the next-round BYE. This choice will be included in the results preview token and the atomic confirmation.</p><label for="results-bye-player">SELECT BYE PLAYER</label><select id="results-bye-player">${options}</select><button id="generate-results-with-bye" type="button">GENERATE COMPLETE PREVIEW</button>`;
  const button = document.getElementById("generate-results-with-bye");
  button.addEventListener("click", async () => {
    const select = document.getElementById("results-bye-player");
    if (!select || !select.value) return;
    button.disabled = true;
    try {
      const result = await requestGameweekResultsPreview(accessToken, select.value);
      if (!result) return;
      renderGameweekPreview(result.preview, result.preview_token, result.confirmation_inputs);
      setupConfirmResultsButton();
    } catch (error) {
      previewPanel.textContent = `PREVIEW BLOCKED: ${error.message}. No database changes were made.`;
    }
  });
}


// Next-gameweek fixture generation is deliberately read-only.
const generateGw11Button = document.getElementById("generate-gw11-button");
const gw11FixturePanel = document.getElementById("gw11-fixture-preview");

let lastGw11FixturePreview = null;

function renderGw11FixturePreview(result) {
  lastGw11FixturePreview = result;
  const preview = result.preview;
  const priorityRows = Object.entries(preview.priority_counts)
    .filter(([, count]) => count > 0)
    .map(([priority, count]) => `<tr><td>${escapeHTML(priority)}</td><td>${count}</td></tr>`)
    .join("");

  const fixtureRows = preview.matches.map((match, index) => `
    <tr>
      <td>${index + 1}</td>
      <td><strong>${escapeHTML(match.player_a_name)}</strong><small>${escapeHTML(match.player_a_status)} · ${match.player_a_hearts}/3 hearts${match.player_a_is_infected ? " · 🦠 INFECTED" : ""}</small></td>
      <td>VS</td>
      <td><strong>${escapeHTML(match.player_b_name)}</strong><small>${escapeHTML(match.player_b_status)} · ${match.player_b_hearts}/3 hearts${match.player_b_is_infected ? " · 🦠 INFECTED" : ""}</small></td>
      <td>${escapeHTML(match.priority)}</td>
    </tr>
  `).join("");

  const bye = preview.bye
    ? `<p><strong>BYE:</strong> ${escapeHTML(preview.bye.name)} · ${escapeHTML(preview.bye.status)} · ${preview.bye.hearts}/3 hearts</p>`
    : "<p><strong>BYE:</strong> None — even number of active players.</p>";

  gw11FixturePanel.innerHTML = `
    <h3>GW${escapeHTML(result.gameweek.gw_number)} — FIXTURE PREVIEW</h3>
    <p>Roster source: ${escapeHTML(result.roster_source)} · Previous opponents checked through GW${result.history_checked_through} · Verified chapter opponent history through GW${result.history_integrity_checked_through} (${result.opponent_history_integrity.rounds_checked} rounds)</p>
    <p>Active players: ${preview.active_players} · Matches: ${preview.matches_count} · Repeated matchups: ${preview.rematches}</p>
    <p>SAFE: ${preview.status_counts.SAFE} · NORMAL: ${preview.status_counts.NORMAL} · DANGER: ${preview.status_counts.DANGER} · INFECTED: ${preview.infected_count}</p>
    ${preview.infected_count ? `<p><strong>INFECTED SURVIVORS:</strong> ${preview.infected_players.map(player => escapeHTML(player.name)).join(", ")}</p>` : ""}
    ${bye}
    <h4>Pairing priority breakdown</h4>
    <div class="table-scroll"><table><thead><tr><th>Priority</th><th>Matches</th></tr></thead><tbody>${priorityRows || "<tr><td colspan='2'>No matches</td></tr>"}</tbody></table></div>
    <h4>Proposed fixtures</h4>
    <div class="table-scroll"><table><thead><tr><th>#</th><th>Player A</th><th></th><th>Player B</th><th>Rule</th></tr></thead><tbody>${fixtureRows}</tbody></table></div>
    <p><strong>PREVIEW ONLY — no fixtures or tournament records were saved.</strong></p>
    <p>Fixtures are committed only with the preceding gameweek’s atomic results confirmation.</p>
  `;
}

async function requestNextGameweekFixturePreview(accessToken, byePlayerId = null) {
  const endpoint = byePlayerId
    ? `/api/admin/fixtures-preview?bye_player_id=${encodeURIComponent(byePlayerId)}`
    : "/api/admin/fixtures-preview";
  const response = await fetch(endpoint, {
    method: "GET",
    headers: { Authorization: `Bearer ${accessToken}` }
  });
  const result = await response.json();

  if (!response.ok || !result.success) {
    if (result.error === "BYE_PLAYER_SELECTION_REQUIRED" && Array.isArray(result.bye_candidates)) {
      renderByePlayerSelection(result.bye_candidates, accessToken);
      return;
    }
    throw new Error(result.detail || result.error || "FIXTURE_PREVIEW_FAILED");
  }

  renderGw11FixturePreview(result);
  showMessage(`GW${result.gameweek.gw_number} FIXTURE PREVIEW GENERATED — DATABASE UNCHANGED.`, true);
}

function renderByePlayerSelection(candidates, accessToken) {
  const options = candidates.map(player =>
    `<option value="${escapeHTML(player.id)}">${escapeHTML(player.name)} — ${escapeHTML(player.status)} — ${escapeHTML(player.hearts)}/3 hearts</option>`
  ).join("");

  gw11FixturePanel.innerHTML = `
    <h3>BYE PLAYER SELECTION REQUIRED</h3>
    <p>The active roster is odd. Select the survivor who will receive the BYE this gameweek.</p>
    <label for="next-bye-player">SELECT BYE PLAYER</label>
    <select id="next-bye-player">${options}</select>
    <button id="generate-with-bye-button" type="button">CONFIRM BYE & GENERATE FIXTURES</button>
  `;

  const button = document.getElementById("generate-with-bye-button");
  button.addEventListener("click", async () => {
    const select = document.getElementById("next-bye-player");
    if (!select || !select.value) return;
    button.disabled = true;
    button.textContent = "GENERATING FIXTURES...";
    try {
      await requestNextGameweekFixturePreview(accessToken, select.value);
    } catch (error) {
      gw11FixturePanel.textContent = `GENERATION BLOCKED: ${error.message}. No database changes were made.`;
      showMessage("Could not generate a safe next-gameweek fixture preview.");
    }
  });
}

if (generateGw11Button) {
  generateGw11Button.addEventListener("click", async () => {
    const { data: sessionData } = await supabaseClient.auth.getSession();
    const accessToken = sessionData && sessionData.session && sessionData.session.access_token;
    if (!accessToken) {
      showMessage("SESSION EXPIRED — Please authenticate again.");
      showLogin();
      return;
    }

    generateGw11Button.disabled = true;
    generateGw11Button.textContent = "CHECKING ROSTER & MATCH HISTORY...";
    gw11FixturePanel.textContent = "Checking the previous gameweek, simulating results in memory when necessary, then generating a rematch-free schedule...";
    try {
      await requestNextGameweekFixturePreview(accessToken);
    } catch (error) {
      gw11FixturePanel.textContent = `GENERATION BLOCKED: ${error.message}. No database changes were made.`;
      showMessage("Could not generate a safe next-gameweek fixture preview.");
    } finally {
      generateGw11Button.disabled = false;
      generateGw11Button.textContent = "GENERATE NEXT GAMEWEEK FIXTURE PREVIEW";
    }
  });
}

// Match Management: persisted fixtures are read-only here; FPL is the score source.
function renderMatchManagement(data) {
  const panel = document.getElementById("match-management-content");
  if (!panel) return;

  if (!data.matches || data.matches.length === 0) {
    panel.innerHTML = "<p>No fixtures are saved for the current gameweek yet. Generate and review the next-gameweek preview above.</p>";
    return;
  }

  const rows = data.matches.map((match, index) => {
    const a = match.player_a || {};
    const b = match.player_b || {};
    const status = String(match.status || "PENDING").toUpperCase();
    const score = match.points_a === null || match.points_a === undefined
      ? "—"
      : `${match.points_a} – ${match.points_b}`;
    const winner = match.winner
      ? escapeHTML(match.winner.name)
      : (match.winner_id ? escapeHTML(match.winner_id) : "Pending");
    return `
      <tr>
        <td>${index + 1}</td>
        <td>${escapeHTML(a.name || match.player_a_id)}</td>
        <td>${score}</td>
        <td>${escapeHTML(b.name || match.player_b_id)}</td>
        <td>${winner}</td>
        <td>${escapeHTML(status)}</td>
      </tr>
    `;
  }).join("");

  const byes = (data.byes || []).map(bye =>
    escapeHTML(bye.player && bye.player.name || bye.player_id)
  ).join(", ") || "None";

  panel.innerHTML = `
    <p><strong>GW${escapeHTML(data.gameweek.gw_number)} · ${data.matches.length} FIXTURES · BYE: ${byes}</strong></p>
    <div class="table-scroll"><table><thead><tr><th>#</th><th>Player A</th><th>Score</th><th>Player B</th><th>Winner</th><th>Status</th></tr></thead><tbody>${rows}</tbody></table></div>
    <p class="workflow-note">Scores are populated from the official FPL feed during Results Preview. This screen does not permit manual score changes.</p>
  `;
}

async function setupConfirmResultsButton() {
  const button = document.getElementById("confirm-results-button");
  if (!button) return;

  button.addEventListener("click", async () => {
    if (!lastPreviewToken) {
      showMessage("GENERATE A FRESH RESULTS PREVIEW FIRST.");
      return;
    }
    if (!window.confirm("Confirm this exact results preview and save all match results, player changes and history? This action cannot be repeated.")) {
      return;
    }

    const { data: sessionData } = await supabaseClient.auth.getSession();
    const accessToken = sessionData && sessionData.session && sessionData.session.access_token;
    if (!accessToken) {
      showMessage("SESSION EXPIRED — Please authenticate again.");
      showLogin();
      return;
    }

    button.disabled = true;
    button.textContent = "CONFIRMING RESULTS...";
    try {
      const response = await fetch("/api/admin/confirm-results", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json"
        },
        body: JSON.stringify({
          preview_token: lastPreviewToken,
          gameweek_id: lastPreviewGameweekId,
          bye_player_id: lastPreviewByePlayerId
        })
      });
      const result = await response.json();
      if (!response.ok || !result.success) {
        throw new Error(result.detail || result.error || "CONFIRMATION_FAILED");
      }

      lastPreviewToken = null;
      lastPreviewGameweekId = null;
      lastPreviewByePlayerId = null;
      if (result.replayed) {
        previewPanel.innerHTML = `<h3>GW${escapeHTML(result.gameweek.gw_number)} — ALREADY CONFIRMED</h3><p>The earlier confirmation committed successfully. The dashboard has been refreshed.</p>`;
        showMessage("RESULTS WERE ALREADY CONFIRMED.", true);
        await loadAdminData(accessToken).catch(error => {
          showMessage(`RESULTS ARE CONFIRMED, BUT THE DASHBOARD REFRESH FAILED: ${error.message}`);
        });
        return;
      }
      const fixtures = result.fixtures || {};
      let fixtureNote;
      let fixtureOk = true;
      if (fixtures.status === "SAVED") {
        fixtureNote = `Next gameweek (GW${fixtures.gameweek ? fixtures.gameweek.gw_number : "?"}) fixtures were committed atomically (${fixtures.matches_created} matches).`;
      } else {
        fixtureNote = "No next gameweek to populate — GW14 ends the chapter.";
      }

      previewPanel.innerHTML = `
        <h3>GW${escapeHTML(result.gameweek.gw_number)} — RESULTS CONFIRMED</h3>
        <p>${escapeHTML(result.confirmation.matches_completed)} matches completed · ${escapeHTML(result.confirmation.players_updated)} survivors updated · ${escapeHTML(result.confirmation.history_rows_created)} history records created.</p>
        <p>${escapeHTML(fixtureNote)}</p>
      `;
      showMessage("RESULTS CONFIRMED AND SAVED.", true);
      await loadAdminData(accessToken).catch(error => {
        showMessage(`RESULTS ARE SAVED, BUT THE DASHBOARD REFRESH FAILED: ${error.message}`);
      });

      if (gw11FixturePanel) gw11FixturePanel.textContent = "The next-round schedule was included in the atomic results confirmation.";
    } catch (error) {
      button.disabled = false;
      button.textContent = "CONFIRM AND SAVE RESULTS";
      showMessage(`RESULTS NOT CONFIRMED: ${error.message}`);
    }
  });
}

async function loadRoundHistory() {
  const panel = document.getElementById("round-history-content");
  const button = document.getElementById("load-history-button");
  const { data: sessionData } = await supabaseClient.auth.getSession();
  const accessToken = sessionData && sessionData.session && sessionData.session.access_token;
  if (!accessToken) {
    showMessage("SESSION EXPIRED — Please authenticate again.");
    showLogin();
    return;
  }

  button.disabled = true;
  button.textContent = "LOADING HISTORY...";
  panel.textContent = "Loading completed gameweeks...";
  try {
    const response = await fetch("/api/admin/history", {
      headers: { Authorization: `Bearer ${accessToken}` }
    });
    const result = await response.json();
    if (!response.ok || !result.success) {
      throw new Error(result.error || "HISTORY_LOAD_FAILED");
    }
    renderRoundHistory(result);
  } catch (error) {
    panel.textContent = `HISTORY UNAVAILABLE: ${error.message}`;
  } finally {
    button.disabled = false;
    button.textContent = "LOAD ROUND HISTORY";
  }
}

function renderRoundHistory(data) {
  const panel = document.getElementById("round-history-content");
  if (!data.gameweeks || data.gameweeks.length === 0) {
    panel.innerHTML = "<p>No completed gameweeks with history records yet.</p>";
    return;
  }

  panel.innerHTML = `
    <p><strong>${data.totals.completed_gameweeks} completed gameweeks · ${data.totals.completed_matches} matches · ${data.totals.history_rows} survivor history records</strong></p>
    ${data.totals.gameweeks_missing_matches || data.totals.gameweeks_missing_survivor_history || data.totals.gameweeks_opponent_history_failed || data.totals.gameweeks_snapshot_integrity_failed
      ? `<p class="workflow-warning">DATA INTEGRITY WARNING: ${data.totals.gameweeks_missing_matches || 0} completed gameweeks have no match rows; ${data.totals.gameweeks_missing_survivor_history || 0} have no survivor snapshots; ${data.totals.gameweeks_opponent_history_failed || 0} fail the chapter opponent-history audit; ${data.totals.gameweeks_snapshot_integrity_failed || 0} have incomplete snapshot coverage. Snapshot gaps are diagnostic only and do not block rematch checks.</p>`
      : ""}
    ${data.gameweeks.map(gameweek => {
      const matchRows = gameweek.matches.length
        ? gameweek.matches.map(match => `
        <tr>
          <td>${escapeHTML(match.player_a && match.player_a.name || match.player_a_id)}</td>
          <td>${match.points_a ?? "—"} – ${match.points_b ?? "—"}</td>
          <td>${escapeHTML(match.player_b && match.player_b.name || match.player_b_id)}</td>
          <td>${escapeHTML(match.winner && match.winner.name || "—")}</td>
        </tr>
      `).join("")
        : `<tr><td colspan="4">No match results are stored for this gameweek.</td></tr>`;
      const byeNames = (gameweek.byes || []).map(bye => escapeHTML(bye.player && bye.player.name || bye.player_id)).join(", ") || "None";
      const historyRows = gameweek.player_history.length
        ? gameweek.player_history.map(row => `
        <tr>
          <td>${escapeHTML(row.player && row.player.name || row.player_id)}</td>
          <td>${escapeHTML(row.status_before)} → ${escapeHTML(row.status_after)}</td>
          <td>${row.hearts_before}/3 → ${row.hearts_after}/3</td>
          <td>${row.infected_before ? "INFECTED" : "CLEAR"} → ${row.infected_after ? "INFECTED" : "CLEAR"}</td>
          <td>${row.active_before ? "ACTIVE" : "OUT"} → ${row.active_after ? "ACTIVE" : "ELIMINATED"}</td>
        </tr>
      `).join("")
        : `<tr><td colspan="5">No survivor snapshots are stored for this gameweek.</td></tr>`;

      return `
        <article class="history-round">
          <h3>GW${escapeHTML(gameweek.gw_number)} — ${escapeHTML(gameweek.chapter)}</h3>
          <p class="workflow-note">BYE: ${byeNames}</p>
          ${gameweek.data_quality && !gameweek.data_quality.opponent_history_ok
            ? `<p class="workflow-warning">OPPONENT HISTORY AUDIT FAILED: ${escapeHTML(gameweek.data_quality.opponent_history_error && gameweek.data_quality.opponent_history_error.code || "UNKNOWN")}.</p>`
            : `<p class="workflow-note">CHAPTER OPPONENT HISTORY: ${gameweek.data_quality && gameweek.data_quality.opponent_history_ok ? "VERIFIED" : "NOT VERIFIED"}</p>`}
          ${gameweek.data_quality && !gameweek.data_quality.snapshot_integrity_ok
            ? `<p class="workflow-warning">SURVIVOR SNAPSHOTS: ${escapeHTML(gameweek.data_quality.snapshot_integrity_error && gameweek.data_quality.snapshot_integrity_error.code || "INCOMPLETE")} — diagnostic only; not used to determine previous opponents.</p>`
            : `<p class="workflow-note">SURVIVOR SNAPSHOTS: ${gameweek.data_quality && gameweek.data_quality.snapshot_integrity_ok ? "COMPLETE" : "NOT VERIFIED"}</p>`}
          <h4>Match Results</h4>
          <div class="table-scroll"><table><thead><tr><th>Player A</th><th>Score</th><th>Player B</th><th>Winner</th></tr></thead><tbody>${matchRows}</tbody></table></div>
          <h4>Survivor Changes</h4>
          <div class="table-scroll"><table><thead><tr><th>Player</th><th>Status</th><th>Hearts</th><th>Infection</th><th>State</th></tr></thead><tbody>${historyRows}</tbody></table></div>
        </article>
      `;
    }).join("")}
  `;
}

const refreshMatchesButton = document.getElementById("refresh-matches-button");
if (refreshMatchesButton) {
  refreshMatchesButton.addEventListener("click", async () => {
    const { data: sessionData } = await supabaseClient.auth.getSession();
    const accessToken = sessionData && sessionData.session && sessionData.session.access_token;
    if (!accessToken) {
      showMessage("SESSION EXPIRED — Please authenticate again.");
      showLogin();
      return;
    }
    await loadAdminData(accessToken);
  });
}

const loadHistoryButton = document.getElementById("load-history-button");
if (loadHistoryButton) loadHistoryButton.addEventListener("click", loadRoundHistory);

// ============================================================================
// CHAPTER III — THE FOREST (Admin UI)
// ============================================================================
(function setupForestAdminPanel() {
  const gwSelect = document.getElementById("forest-gameweek-select");
  const previewBtn = document.getElementById("forest-preview-button");
  const statusEl = document.getElementById("forest-status-message");
  const previewEl = document.getElementById("forest-ranking-preview");
  const tiebreakInputsEl = document.getElementById("forest-tiebreak-inputs");
  const saveTiebreakBtn = document.getElementById("forest-save-tiebreak-button");
  const topPlayerInput = document.getElementById("forest-top-player-id");
  const bottomPlayerInput = document.getElementById("forest-bottom-player-id");
  const tieReasonInput = document.getElementById("forest-tie-reason");
  const resolveTieBtn = document.getElementById("forest-resolve-tie-button");
  const confirmCheckbox = document.getElementById("forest-confirm-checkbox");
  const generateBtn = document.getElementById("forest-generate-fixtures-button");

  if (!gwSelect || !previewBtn) return;

  function setForestStatus(message, isError = false) {
    if (!statusEl) return;
    statusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  async function getAccessTokenOrWarn() {
    const { data: sessionData } = await supabaseClient.auth.getSession();
    const token = sessionData && sessionData.session && sessionData.session.access_token;
    if (!token) {
      setForestStatus("SESSION EXPIRED — Please authenticate again.", true);
      showLogin();
      return null;
    }
    return token;
  }

  function renderTiebreakInputs(players) {
    if (!tiebreakInputsEl) return;
    const rows = Array.isArray(players) && players.length === 14
      ? players
      : Array.from({ length: 14 }, (_, idx) => ({ player_id: "", name: `Player ${idx + 1}` }));

    tiebreakInputsEl.innerHTML = `
      <div class="table-scroll">
        <table>
          <thead>
            <tr><th>#</th><th>Player ID</th><th>Name</th><th>Vice-Captain Pts</th><th>Bench Pts</th></tr>
          </thead>
          <tbody>
            ${rows.map((p, idx) => `
              <tr data-forest-tiebreak-row="${idx}">
                <td>${idx + 1}</td>
                <td><input type="number" min="1" class="forest-tb-pid" value="${escapeHTML(p.player_id ?? p.id ?? "")}" placeholder="ID"></td>
                <td>${escapeHTML(p.name || p.player_name || `Player ${idx + 1}`)}</td>
                <td><input type="number" class="forest-tb-vc" value="${escapeHTML(p.vice_captain_points ?? 0)}" placeholder="VC"></td>
                <td><input type="number" class="forest-tb-bench" value="${escapeHTML(p.bench_points ?? 0)}" placeholder="Bench"></td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
    `;
  }

  function renderRankingPreview(data) {
    if (!previewEl) return;
    const preview = data.preview || {};
    const ranking = Array.isArray(preview.players) ? preview.players
      : Array.isArray(preview.ranking) ? preview.ranking
      : Array.isArray(preview) ? preview
      : [];
    const hasGroup = ranking.some(row => row && (row.group === "TOP7" || row.group === "BOTTOM7"));
    const top7 = Array.isArray(preview.top_7) ? preview.top_7
      : hasGroup ? ranking.filter(row => row.group === "TOP7")
      : ranking.slice(0, 7);
    const bottom7 = Array.isArray(preview.bottom_7) ? preview.bottom_7
      : hasGroup ? ranking.filter(row => row.group === "BOTTOM7")
      : ranking.slice(7, 14);
    const tieInfo = preview.boundary_tie_on_primary_points !== undefined
      ? `Boundary Tie on Primary Points: ${preview.boundary_tie_on_primary_points ? "YES (Tie-break / Admin decision may be required)" : "NO"}`
      : (preview.tie_break || preview.tie_info || null);

    if (ranking.length === 14) {
      renderTiebreakInputs(ranking);
    }

    const renderGroup = (title, list) => `
      <h4>${escapeHTML(title)}</h4>
      <div class="table-scroll">
        <table>
           <thead><tr><th>Rank</th><th>ID</th><th>Player</th><th>Ranking Pts</th><th>FPL Pts</th><th>Tie-Break</th></tr></thead>
           <tbody>
             ${list.map((row, idx) => `
               <tr>
                 <td>${escapeHTML(row.preliminary_rank ?? row.rank ?? idx + 1)}</td>
                 <td>${escapeHTML(row.player_id ?? row.id ?? "")}</td>
                 <td>${escapeHTML(row.player_name ?? row.name ?? "")}</td>
                 <td>${escapeHTML(row.ranking_points ?? row.survival_points ?? row.fpl_points ?? row.points ?? "")}</td>
                 <td>${escapeHTML(row.total_fpl_points ?? "")}</td>
                 <td>${escapeHTML(row.tiebreak_note ?? row.tie_status ?? "")}</td>
               </tr>
             `).join("")}
          </tbody>
        </table>
      </div>
    `;

    previewEl.innerHTML = `
      ${preview.ranking_basis ? `<p class="workflow-note">Ranking Basis: ${escapeHTML(preview.ranking_basis)}</p>` : ""}
      ${tieInfo ? `<p class="${preview.boundary_tie_on_primary_points ? "workflow-warning" : "workflow-note"}">${escapeHTML(typeof tieInfo === "string" ? tieInfo : JSON.stringify(tieInfo))}</p>` : ""}
      ${renderGroup("TOP 7", top7)}
      ${renderGroup("BOTTOM 7", bottom7)}
    `;
  }

  renderTiebreakInputs([]);

  previewBtn.addEventListener("click", async () => {
    const token = await getAccessTokenOrWarn();
    if (!token) return;
    const gwNumber = Number(gwSelect.value);
    setForestStatus(`Loading Survival Ranking preview for GW${gwNumber}...`);
    try {
      const response = await fetch("/api/admin/forest/preview-ranking", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json"
        },
        body: JSON.stringify({ gw_number: gwNumber })
      });
      const result = await response.json();
      if (!response.ok || !result.success) {
        throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "PREVIEW_FAILED");
      }
      renderRankingPreview(result);
      setForestStatus(`Survival Ranking preview loaded for GW${gwNumber} (ID: ${result.gameweek_id}).`);
    } catch (error) {
      setForestStatus(error.message || "Failed to load Forest preview.", true);
    }
  });

  if (saveTiebreakBtn) {
    saveTiebreakBtn.addEventListener("click", async () => {
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      const gwNumber = Number(gwSelect.value);
      const rows = Array.from(document.querySelectorAll("[data-forest-tiebreak-row]"));
      const stats = rows.map(row => ({
        player_id: Number(row.querySelector(".forest-tb-pid")?.value),
        vice_captain_points: Number(row.querySelector(".forest-tb-vc")?.value),
        bench_points: Number(row.querySelector(".forest-tb-bench")?.value)
      }));

      setForestStatus(`Saving 14-player tie-break stats for GW${gwNumber}...`);
      try {
        const response = await fetch("/api/admin/forest/record-tiebreak-stats", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify({ gw_number: gwNumber, stats })
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "SAVE_TIEBREAK_FAILED");
        }
        setForestStatus(`Saved 14-player tie-break stats for GW${gwNumber} (ID: ${result.gameweek_id}).`);
      } catch (error) {
        setForestStatus(error.message || "Failed to save tie-break stats.", true);
      }
    });
  }

  if (resolveTieBtn) {
    resolveTieBtn.addEventListener("click", async () => {
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      const gwNumber = Number(gwSelect.value);
      const topPlayerId = Number(topPlayerInput?.value);
      const bottomPlayerId = Number(bottomPlayerInput?.value);
      const reason = String(tieReasonInput?.value || "").trim();

      setForestStatus(`Recording admin tie decision for GW${gwNumber}...`);
      try {
        const response = await fetch("/api/admin/forest/resolve-tie", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify({
            gw_number: gwNumber,
            top_player_id: topPlayerId,
            bottom_player_id: bottomPlayerId,
            reason
          })
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "RESOLVE_TIE_FAILED");
        }
        setForestStatus(`Recorded admin tie decision for GW${gwNumber} (ID: ${result.gameweek_id}).`);
      } catch (error) {
        setForestStatus(error.message || "Failed to record admin tie decision.", true);
      }
    });
  }

  if (generateBtn) {
    generateBtn.addEventListener("click", async () => {
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      if (!confirmCheckbox || !confirmCheckbox.checked) {
        setForestStatus("Please check the confirmation box before generating 7 H2H fixtures.", true);
        return;
      }
      const gwNumber = Number(gwSelect.value);
      setForestStatus(`Generating 7 H2H fixtures for GW${gwNumber}...`);
      try {
        const response = await fetch("/api/admin/forest/generate-fixtures", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify({ gw_number: gwNumber, confirmed: true })
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "GENERATE_FIXTURES_FAILED");
        }
        setForestStatus(`Generated 7 H2H fixtures for GW${gwNumber} (ID: ${result.gameweek_id}).`);
      } catch (error) {
        setForestStatus(error.message || "Failed to generate Forest fixtures.", true);
      }
    });
  }
  // ==========================================================================
  // CHAPTER III — INITIALIZE (14-player cohort)
  // ==========================================================================
  const initInputsEl = document.getElementById("forest-init-inputs");
  const initConfirmCheckbox = document.getElementById("forest-init-confirm-checkbox");
  const initButton = document.getElementById("forest-init-button");
  const initFormWrapEl = document.getElementById("forest-init-form");
  const stateSummaryEl = document.getElementById("forest-state-summary");
  const adminStatusNoteEl = document.getElementById("forest-admin-status-note");

  function setInitFormVisible(visible) {
    if (initFormWrapEl) initFormWrapEl.style.display = visible ? "" : "none";
  }

  function renderForestStateTable(players) {
    if (!stateSummaryEl) return;
    if (!Array.isArray(players) || players.length === 0) {
      stateSummaryEl.innerHTML = "";
      return;
    }
    stateSummaryEl.innerHTML = `
      <p><strong>Chapter III is initialized — ${players.length} players:</strong></p>
      <div class="table-scroll">
        <table>
          <thead>
            <tr><th>Player ID</th><th>Player Name</th><th>Infection Status</th><th>Survival Status</th><th>Hearts</th><th>GW14 FPL Points</th></tr>
          </thead>
          <tbody>
            ${players.map((p) => `<tr><td>${escapeHTML(p.player_id)}</td><td>${escapeHTML(p.player_name)}</td><td>${escapeHTML(p.infection_status)}</td><td>${escapeHTML(p.survival_status)}</td><td>${escapeHTML(p.hearts)}</td><td>${escapeHTML(p.initial_gw14_fpl_points)}</td></tr>`).join("")}
          </tbody>
        </table>
      </div>`;
  }

  async function loadForestState() {
    const baseText = "Survival Ranking (GW15–GW22), TOP 7 vs BOTTOM 7 H2H fixture generation, FPL tie-break entry (14 players), and rank 7/8 administrative tie resolution.";
    const setNote = (extra) => {
      if (adminStatusNoteEl) adminStatusNoteEl.textContent = extra ? `${baseText} ${extra}` : baseText;
    };
    const token = await getAccessTokenOrWarn();
    if (!token) {
      setNote("Sign in as admin to view the Chapter III state.");
      return;
    }
    try {
      const response = await fetch("/api/admin/forest/state", {
        method: "GET",
        headers: { Authorization: `Bearer ${token}` }
      });
      const result = await response.json().catch(() => ({}));
      if (response.status === 403) {
        setNote("Forest admin is currently DISABLED on this server (ENABLE_FOREST_ADMIN is not true).");
        setInitFormVisible(true);
        return;
      }
      if (response.status === 401) {
        setNote("Admin sign-in required to view the Chapter III state.");
        setInitFormVisible(true);
        return;
      }
      if (!response.ok || !result.success) {
        setNote(`Could not load Chapter III state (${result.error || response.status}).`);
        setInitFormVisible(true);
        return;
      }
      if (result.initialized) {
        setNote(`Forest admin is ENABLED on this server. Chapter III is initialized: ${result.player_count} players (${result.infected_count} INFECTED / ${result.clean_count} CLEAN / ${result.mutated_count} MUTATED, ${result.total_hearts} hearts total).`);
        setInitFormVisible(false);
        renderForestStateTable(result.players);
      } else {
        setNote(result.player_count > 0
          ? `Forest admin is ENABLED on this server. Chapter III cohort is incomplete (${result.player_count}/14 players found).`
          : "Forest admin is ENABLED on this server. Chapter III is not initialized yet — use the form below.");
        setInitFormVisible(true);
        renderForestStateTable(result.players);
      }
    } catch (error) {
      setNote("Could not reach the Forest state endpoint.");
      setInitFormVisible(true);
    }
  }

  function renderInitInputs() {
    if (!initInputsEl) return;
    const rows = Array.from({ length: 14 }, (_, idx) => idx);
    initInputsEl.innerHTML = `
      <div class="table-scroll">
        <table>
          <thead>
            <tr><th>#</th><th>Player Name</th><th>Hearts (0-3)</th><th>Status</th><th>GW14 FPL Pts</th></tr>
          </thead>
          <tbody>
            ${rows.map((_, idx) => `
              <tr data-forest-init-row="${idx}">
                <td>${idx + 1}</td>
                <td><input type="text" class="forest-init-name" placeholder="Player name" required></td>
                <td><input type="number" min="0" max="3" class="forest-init-hearts" value="0" required></td>
                <td>
                  <select class="forest-init-status">
                    <option value="INFECTED">INFECTED</option>
                    <option value="CLEAN">CLEAN</option>
                  </select>
                </td>
                <td><input type="number" min="0" class="forest-init-fpl" value="0" required></td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
    `;
  }

  if (initInputsEl) {
    renderInitInputs();
  }

  loadForestState().catch(() => {});

  if (initButton) {
    let initInProgress = false;
    initButton.addEventListener("click", async () => {
      if (initInProgress) return;
      const token = await getAccessTokenOrWarn();
      if (!token) return;

      if (!initConfirmCheckbox || !initConfirmCheckbox.checked) {
        setForestStatus("Please check the confirmation box before initializing Chapter III.", true);
        return;
      }

      const rows = Array.from(document.querySelectorAll("[data-forest-init-row]"));
      if (rows.length !== 14) {
        setForestStatus("Exactly 14 player rows are required.", true);
        return;
      }

      const players = [];
      const seenNames = new Set();
      let infectedCount = 0;
      let cleanCount = 0;

      for (const row of rows) {
        const nameInput = row.querySelector(".forest-init-name");
        const heartsInput = row.querySelector(".forest-init-hearts");
        const statusSelect = row.querySelector(".forest-init-status");
        const fplInput = row.querySelector(".forest-init-fpl");

        const playerName = String(nameInput?.value || "").trim();
        if (!playerName) {
          setForestStatus("Player name is required for all 14 rows.", true);
          return;
        }
        if (seenNames.has(playerName)) {
          setForestStatus(`Duplicate player name: ${playerName}`, true);
          return;
        }
        seenNames.add(playerName);

        const hearts = Number(heartsInput?.value);
        if (!Number.isInteger(hearts) || hearts < 0 || hearts > 3) {
          setForestStatus(`Hearts must be an integer 0-3 (row ${row.dataset.forestInitRow}).`, true);
          return;
        }

        const status = String(statusSelect?.value || "");
        if (status !== "INFECTED" && status !== "CLEAN") {
          setForestStatus(`Invalid status for row ${row.dataset.forestInitRow}.`, true);
          return;
        }
        if (status === "INFECTED") infectedCount++;
        else cleanCount++;

        const fplPoints = Number(fplInput?.value);
        if (!Number.isInteger(fplPoints) || fplPoints < 0) {
          setForestStatus(`GW14 FPL points must be a non-negative integer (row ${row.dataset.forestInitRow}).`, true);
          return;
        }

        players.push({
          player_name: playerName,
          entered_infected: status === "INFECTED",
          hearts: hearts,
          initial_gw14_fpl_points: fplPoints
        });
      }

      if (infectedCount !== 9 || cleanCount !== 5) {
        setForestStatus(`Expected 9 INFECTED and 5 CLEAN, got ${infectedCount} INFECTED and ${cleanCount} CLEAN.`, true);
        return;
      }

      initInProgress = true;
      initButton.disabled = true;
      setForestStatus("Initializing Chapter III with 14 players...");

      try {
        const response = await fetch("/api/admin/forest/initialize", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify({ players })
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "INITIALIZE_FAILED");
        }
        setForestStatus(`Chapter III initialized successfully. ${JSON.stringify(result.result)}`);
        await loadForestState();
      } catch (error) {
        setForestStatus(error.message || "Failed to initialize Chapter III.", true);
      } finally {
        initInProgress = false;
        initButton.disabled = false;
      }
    });
  }
  // ==========================================================================
  // CHAPTER III — STEP 1: COMPLETE GAMEWEEK (status transition only)
  // ==========================================================================
  const completeGwBtn = document.getElementById("forest-complete-gw-button");
  const completeGwCheckbox = document.getElementById("forest-complete-gw-checkbox");
  const completeGwStatusEl = document.getElementById("forest-complete-gw-status");
  let completeGwInProgress = false;

  function setCompleteGwStatus(message, isError = false) {
    if (!completeGwStatusEl) return;
    completeGwStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  if (completeGwBtn) {
    completeGwBtn.addEventListener("click", async () => {
      if (completeGwInProgress) return;
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      if (!completeGwCheckbox || !completeGwCheckbox.checked) {
        setCompleteGwStatus("Please check the confirmation box before submitting.", true);
        return;
      }
      const gwNumber = Number(gwSelect.value);
      completeGwInProgress = true;
      completeGwBtn.disabled = true;
      setCompleteGwStatus(`Completing GW${gwNumber} (status transition only)...`);
      try {
        const response = await fetch("/api/admin/forest/complete-gameweek", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify({ gw_number: gwNumber })
        });
        const result = await response.json().catch(() => ({}));
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "COMPLETE_GAMEWEEK_FAILED");
        }
        const suffix = result.result?.idempotent ? " (already completed — no change made)" : "";
        setCompleteGwStatus(`GW${gwNumber} marked COMPLETED.${suffix} Next: Confirm H2H Results.`);
        completeGwCheckbox.checked = false;
      } catch (error) {
        setCompleteGwStatus(`${error.message || "Failed to complete gameweek."} — Reload and verify the gameweek status before retrying; completion is idempotent.`, true);
      } finally {
        completeGwInProgress = false;
        completeGwBtn.disabled = false;
      }
    });
  }
  // ==========================================================================
  // CHAPTER III — CONFIRM H2H RESULTS
  // ==========================================================================
  const loadFixturesBtn = document.getElementById("forest-load-fixtures-button");
  const fixturesStatusEl = document.getElementById("forest-fixtures-status");
  const fixturesTableEl = document.getElementById("forest-fixtures-table");
  const confirmH2hCheckbox = document.getElementById("forest-confirm-h2h-checkbox");
  const confirmH2hBtn = document.getElementById("forest-confirm-h2h-button");

  let loadedFixtures = null;
  let h2hInProgress = false;

  function setFixturesStatus(message, isError = false) {
    if (!fixturesStatusEl) return;
    fixturesStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  function renderFixturesTable(matches) {
    if (!fixturesTableEl) return;
    if (!Array.isArray(matches) || matches.length === 0) {
      fixturesTableEl.innerHTML = "<p>No fixtures loaded.</p>";
      return;
    }
    fixturesTableEl.innerHTML = `
      <div class="table-scroll">
        <table>
          <thead>
            <tr><th>Match ID</th><th>Player A</th><th>Points A</th><th>Player B</th><th>Points B</th><th>Status</th></tr>
          </thead>
          <tbody>
            ${matches.map((m) => `
              <tr data-h2h-match="${m.match_id}">
                <td>${escapeHTML(m.match_id)}</td>
                <td>${escapeHTML(m.player_a_name || "Unknown")} (ID: ${escapeHTML(m.player_a_id)})</td>
                <td><input type="number" min="0" class="h2h-points-a" value="${escapeHTML(m.points_a ?? "")}" placeholder="0"></td>
                <td>${escapeHTML(m.player_b_name || "Unknown")} (ID: ${escapeHTML(m.player_b_id)})</td>
                <td><input type="number" min="0" class="h2h-points-b" value="${escapeHTML(m.points_b ?? "")}" placeholder="0"></td>
                <td>${escapeHTML(m.status)}</td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
      <p class="workflow-note">Loaded ${matches.length} match(es).</p>
    `;
  }

  if (loadFixturesBtn) {
    loadFixturesBtn.addEventListener("click", async () => {
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      const gwNumber = Number(gwSelect.value);
      setFixturesStatus(`Loading fixtures for GW${gwNumber}...`);
      fixturesTableEl.innerHTML = "";
      loadedFixtures = null;
      try {
        const response = await fetch(`/api/admin/forest/fixtures?gw_number=${gwNumber}`, {
          method: "GET",
          headers: { Authorization: `Bearer ${token}` }
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "LOAD_FIXTURES_FAILED");
        }
        if (result.already_confirmed) {
          setFixturesStatus(`H2H results already confirmed for GW${gwNumber}. Reload to verify.`, true);
        } else {
          setFixturesStatus(`Loaded ${result.match_count} fixture(s) for GW${gwNumber}.`);
        }
        loadedFixtures = result;
        renderFixturesTable(result.matches);
      } catch (error) {
        setFixturesStatus(error.message || "Failed to load fixtures.", true);
        loadedFixtures = null;
      }
    });
  }

  if (confirmH2hBtn) {
    let h2hPayload = null;
    confirmH2hBtn.addEventListener("click", async () => {
      if (h2hInProgress) return;
      const token = await getAccessTokenOrWarn();
      if (!token) return;

      if (!loadedFixtures || !Array.isArray(loadedFixtures.matches) || loadedFixtures.matches.length !== 7) {
        setFixturesStatus("Load exactly 7 fixtures before confirming.", true);
        return;
      }
      if (loadedFixtures.already_confirmed) {
        setFixturesStatus("H2H results are already confirmed for this gameweek.", true);
        return;
      }
      if (!confirmH2hCheckbox || !confirmH2hCheckbox.checked) {
        setFixturesStatus("Please check the confirmation box before submitting.", true);
        return;
      }

      const gwNumber = loadedFixtures.gw_number;
      const gameweekId = loadedFixtures.gameweek_id;
      const rows = Array.from(document.querySelectorAll("[data-h2h-match]"));
      const results = [];
      const seenMatchIds = new Set();
      const allPlayerIds = [];

      for (const row of rows) {
        const matchId = Number(row.dataset.h2hMatch);
        if (!Number.isInteger(matchId) || matchId <= 0) {
          setFixturesStatus("Invalid match ID detected.", true);
          return;
        }
        if (seenMatchIds.has(matchId)) {
          setFixturesStatus(`Duplicate match ID: ${matchId}`, true);
          return;
        }
        seenMatchIds.add(matchId);

        const matchData = loadedFixtures.matches.find((m) => m.match_id === matchId);
        if (!matchData || !matchData.player_a_name || !matchData.player_b_name) {
          setFixturesStatus(`Missing player names for match ${matchId}.`, true);
          return;
        }
        if (matchData.status !== "PENDING") {
          setFixturesStatus(`Match ${matchId} is not PENDING (status: ${matchData.status}).`, true);
          return;
        }

        const pointsAInput = row.querySelector(".h2h-points-a");
        const pointsBInput = row.querySelector(".h2h-points-b");
        const pointsA = Number(pointsAInput?.value);
        const pointsB = Number(pointsBInput?.value);

        if (!Number.isInteger(pointsA) || pointsA < 0) {
          setFixturesStatus(`Points A must be a non-negative integer (match ${matchId}).`, true);
          return;
        }
        if (!Number.isInteger(pointsB) || pointsB < 0) {
          setFixturesStatus(`Points B must be a non-negative integer (match ${matchId}).`, true);
          return;
        }

        allPlayerIds.push(matchData.player_a_id, matchData.player_b_id);
        results.push({ match_id: matchId, points_a: pointsA, points_b: pointsB });
      }

      if (results.length !== 7) {
        setFixturesStatus("Exactly 7 match results are required.", true);
        return;
      }
      if (seenMatchIds.size !== 7) {
        setFixturesStatus("All 7 match IDs must be unique.", true);
        return;
      }
      const uniquePlayers = new Set(allPlayerIds);
      if (uniquePlayers.size !== 14) {
        setFixturesStatus(`Expected 14 unique players, found ${uniquePlayers.size}.`, true);
        return;
      }

      h2hPayload = {
        gw_number: gwNumber,
        results: results
      };

      h2hInProgress = true;
      confirmH2hBtn.disabled = true;
      setFixturesStatus("Confirming H2H results...");

      try {
        const response = await fetch("/api/admin/forest/confirm-h2h", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify(h2hPayload)
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          if (result.error === "FOREST_H2H_ALREADY_CONFIRMED_WITH_DIFFERENT_RESULTS") {
            setFixturesStatus("H2H already confirmed with different results. Reload fixtures to verify current state before retrying.", true);
          } else {
            throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "CONFIRM_H2H_FAILED");
          }
        } else {
          setFixturesStatus(`H2H results confirmed for GW${gwNumber}. ${JSON.stringify(result.result)}`);
          loadedFixtures = null;
          h2hPayload = null;
          if (confirmH2hCheckbox) confirmH2hCheckbox.checked = false;
        }
      } catch (error) {
        setFixturesStatus(`${error.message || "Failed to confirm H2H results."} — Payload preserved for manual retry. Reload fixtures to verify state before retrying.`, true);
      } finally {
        h2hInProgress = false;
        confirmH2hBtn.disabled = false;
      }
    });
  }
  // ==========================================================================
  // CHAPTER III — CHALLENGE RESULTS
  // ==========================================================================
  const loadChallengeBtn = document.getElementById("forest-load-challenge-button");
  const challengeStatusEl = document.getElementById("forest-challenge-status");
  const challengeListEl = document.getElementById("forest-challenge-table");

  const loadedChallenges = new Map();
  const challengePayloads = new Map();
  let challengeInProgress = false;

  function setChallengeStatus(message, isError = false) {
    if (!challengeStatusEl) return;
    challengeStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  function setBlockStatus(blockEl, message, isError = false) {
    const el = blockEl ? blockEl.querySelector(".ch-block-status") : null;
    if (!el) return;
    el.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  function renderChallengeBlock(item) {
    const a = item.assignment || {};
    const c = item.challenge || {};
    const entries = Array.isArray(item.entries) ? item.entries : [];
    const assignmentId = a.assignment_id;
    const processed = Boolean(a.results_processed_at);
    const auditResult = Array.isArray(a.results_payload)
      ? a.results_payload.find((row) => row && row.evaluation_audit)
      : null;
    const evaluationAudit = auditResult ? auditResult.evaluation_audit : null;
    const unresolvedCandidates = evaluationAudit && evaluationAudit.exception
      ? evaluationAudit.exception.candidate_entry_ids || []
      : [];
    const auditNotice = evaluationAudit && evaluationAudit.competitive_resolution === "UNRESOLVED"
      ? '<p class="workflow-warning"><strong>REVIEW REQUIRED:</strong> No unique competitive winner. +3 Competitive SP and winner-only bonuses were not awarded. Candidate entry IDs: ' + escapeHTML(unresolvedCandidates.join(", ") || "N/A") + '.</p>'
      : (c.challenge_code === "THE_PENALTY_HUNTER" && !processed
        ? '<p class="workflow-warning"><strong>MANUAL VERIFICATION:</strong> FPL public data cannot independently confirm a successful penalty scorer. Verify this challenge before processing.</p>'
        : "");
    const specialParts = [];
    if (Number(c.reward_bonus_points) > 0) specialParts.push(`+${Number(c.reward_bonus_points)} Survival Points`);
    if (Number(c.reward_medkits) > 0) specialParts.push(`${Number(c.reward_medkits)} Medkit${Number(c.reward_medkits) === 1 ? "" : "s"}`);
    if (Number(c.reward_antidotes) > 0) specialParts.push(`${Number(c.reward_antidotes)} Antidote${Number(c.reward_antidotes) === 1 ? "" : "s"}`);
    const specialRewardText = specialParts.length ? specialParts.join(" + ") : "None";
    const block = document.createElement("div");
    block.className = "forest-subpanel forest-challenge-block";
    block.dataset.assignmentId = String(assignmentId);
    block.innerHTML = `
      <div class="workflow-note">
        <p><strong>Challenge:</strong> ${escapeHTML(c.title || "")} (${escapeHTML(c.challenge_code || "")})</p>
        <p><strong>Type:</strong> ${escapeHTML(c.challenge_type || "")}</p>
        <p><strong>Description:</strong> ${escapeHTML(c.description || "")}</p>
        <p><strong>Rewards:</strong></p>
        <p>Achievement: +${escapeHTML(c.reward_achievement_points ?? 2)} Survival Points</p>
        <p>Competitive Winner: +${escapeHTML(c.reward_competitive_win_points ?? 3)} Survival Points</p>
        <p>Special Reward: ${escapeHTML(specialRewardText)}</p>
        <p><strong>Opens:</strong> ${escapeHTML(a.opens_at || "N/A")} | <strong>Deadline:</strong> ${escapeHTML(a.deadline_at || "N/A")}</p>
        <p><strong>Results Processed:</strong> ${processed ? "YES (already processed)" : "NO"}</p>
        ${auditNotice}
        <p><strong>Entries:</strong> ${escapeHTML(item.entry_count ?? entries.length)}</p>
      </div>
      ${entries.length === 0 ? "<p>No entries loaded.</p>" : `
      <div class="table-scroll">
        <table>
          <thead>
            <tr><th>Player</th><th>Eligibility</th><th>Entry Status</th><th>Achieved</th><th>Competitive Winner</th></tr>
          </thead>
          <tbody>
            ${entries.map((e) => `
              <tr data-challenge-entry="${e.entry_id}">
                <td>${escapeHTML(e.player_name || "Unknown")} (ID: ${escapeHTML(e.player_id)})</td>
                <td>${escapeHTML(e.eligibility_status_at_entry)}</td>
                <td>${escapeHTML(e.entry_status)}</td>
                <td><input type="checkbox" class="ch-achieved" ${e.achieved ? "checked" : ""} ${processed ? "disabled" : ""}></td>
                <td><input type="radio" name="competitive-winner-${escapeHTML(assignmentId)}" class="ch-competitive" value="${e.entry_id}" ${e.competitive_win ? "checked" : ""} ${processed ? "disabled" : ""}></td>
              </tr>`).join("")}
          </tbody>
        </table>
      </div>`}
      <label>
        <input type="checkbox" class="ch-confirm" ${processed ? "disabled" : ""}>
        I confirm this challenge's results are verified and ready to submit.
      </label>
      <button type="button" class="ch-process-btn" ${processed ? "disabled" : ""}>PROCESS CHALLENGE RESULTS</button>
      <div class="ch-block-status" aria-live="polite"></div>`;
    return block;
  }

  function renderChallengeBlocks(items) {
    if (!challengeListEl) return;
    challengeListEl.innerHTML = "";
    for (const item of items) {
      challengeListEl.appendChild(renderChallengeBlock(item));
    }
  }

  if (loadChallengeBtn) {
    loadChallengeBtn.addEventListener("click", async () => {
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      const gwNumber = Number(gwSelect.value);
      setChallengeStatus(`Loading challenges for GW${gwNumber}...`);
      if (challengeListEl) challengeListEl.innerHTML = "";
      loadedChallenges.clear();
      challengePayloads.clear();
      try {
        const response = await fetch(`/api/admin/forest/challenges?gw_number=${gwNumber}`, {
          method: "GET",
          headers: { Authorization: `Bearer ${token}` }
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "LOAD_CHALLENGE_FAILED");
        }
        const items = Array.isArray(result.challenges) && result.challenges.length > 0
          ? result.challenges
          : (result.assignment ? [result] : []);
        for (const item of items) {
          loadedChallenges.set(item.assignment.assignment_id, item);
        }
        renderChallengeBlocks(items);
        const processedCount = items.filter((i) => i.assignment && i.assignment.results_processed_at).length;
        const totalEntries = items.reduce((sum, i) => sum + (i.entry_count || 0), 0);
        setChallengeStatus(`Loaded ${items.length} challenge(s) for GW${gwNumber} (${totalEntries} entries). ${processedCount} already processed.`);
      } catch (error) {
        setChallengeStatus(error.message || "Failed to load challenges.", true);
      }
    });
  }

  if (challengeListEl) {
    challengeListEl.addEventListener("click", async (event) => {
      const btn = event.target.closest ? event.target.closest(".ch-process-btn") : null;
      if (!btn || btn.disabled) return;
      if (challengeInProgress) return;

      const blockEl = btn.closest("[data-assignment-id]");
      if (!blockEl) return;
      const assignmentId = Number(blockEl.dataset.assignmentId);
      const item = loadedChallenges.get(assignmentId);
      if (!item) {
        setBlockStatus(blockEl, "Reload challenges before processing.", true);
        return;
      }
      if (item.assignment && item.assignment.results_processed_at) {
        setBlockStatus(blockEl, "This challenge's results are already processed.", true);
        return;
      }

      const confirmCheckbox = blockEl.querySelector(".ch-confirm");
      if (!confirmCheckbox || !confirmCheckbox.checked) {
        setBlockStatus(blockEl, "Please check the confirmation box before submitting.", true);
        return;
      }

      const token = await getAccessTokenOrWarn();
      if (!token) return;

      const entries = item.entries || [];
      const rows = Array.from(blockEl.querySelectorAll("[data-challenge-entry]"));
      const results = [];
      const seenEntryIds = new Set();
      let competitiveWinnerCount = 0;

      for (const row of rows) {
        const entryId = Number(row.dataset.challengeEntry);
        if (!Number.isInteger(entryId) || entryId <= 0) {
          setBlockStatus(blockEl, "Invalid entry ID detected.", true);
          return;
        }
        if (seenEntryIds.has(entryId)) {
          setBlockStatus(blockEl, `Duplicate entry ID: ${entryId}`, true);
          return;
        }
        seenEntryIds.add(entryId);

        const entryData = entries.find((e) => e.entry_id === entryId);
        if (!entryData) {
          setBlockStatus(blockEl, `Entry ${entryId} not found in loaded data.`, true);
          return;
        }

        const achieved = row.querySelector(".ch-achieved")?.checked === true;
        const competitiveWin = row.querySelector(".ch-competitive")?.checked === true;

        // Eligibility check: INFECTED_ONLY challenges only allow INFECTED/MUTATED
        if (achieved && item.challenge?.challenge_type === "INFECTED_ONLY") {
          if (entryData.eligibility_status_at_entry !== "INFECTED" && entryData.eligibility_status_at_entry !== "MUTATED") {
            setBlockStatus(blockEl, `Player ${entryData.player_name} is not eligible for this INFECTED_ONLY challenge.`, true);
            return;
          }
        }

        if (competitiveWin && !achieved) {
          setBlockStatus(blockEl, `Competitive winner must be marked achieved (entry ${entryId}).`, true);
          return;
        }

        if (competitiveWin) {
          competitiveWinnerCount++;
          if (competitiveWinnerCount > 1) {
            setBlockStatus(blockEl, "At most one competitive winner is allowed per challenge.", true);
            return;
          }
        }

        results.push({
          entry_id: entryId,
          achieved: achieved,
          competitive_win: competitiveWin
        });
      }

      if (results.length !== entries.length) {
        setBlockStatus(blockEl, "Result count does not match entry count.", true);
        return;
      }

      const idempotencyKey = challengePayloads.get(assignmentId)?.idempotency_key || `challenge:${assignmentId}:${Date.now()}`;
      const payload = {
        assignment_id: assignmentId,
        results: results,
        idempotency_key: idempotencyKey
      };
      challengePayloads.set(assignmentId, payload);

      challengeInProgress = true;
      btn.disabled = true;
      setBlockStatus(blockEl, "Processing challenge results...");

      try {
        const response = await fetch("/api/admin/forest/process-challenge-results", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify(payload)
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          if (result.error === "FOREST_CHALLENGE_ALREADY_PROCESSED_WITH_DIFFERENT_RESULTS") {
            setBlockStatus(blockEl, "Challenge already processed with different results. Reload to verify before retrying.", true);
          } else {
            throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "PROCESS_CHALLENGE_FAILED");
          }
        } else {
          item.assignment.results_processed_at = new Date().toISOString();
          challengePayloads.delete(assignmentId);
          const freshBlock = renderChallengeBlock(item);
          blockEl.replaceWith(freshBlock);
          setBlockStatus(freshBlock, `Challenge results processed for assignment ${assignmentId}. ${JSON.stringify(result.result)}`);
          setChallengeStatus(`Challenge ${assignmentId} processed. Other challenges are unaffected.`);
        }
      } catch (error) {
        setBlockStatus(blockEl, `${error.message || "Failed to process challenge results."} — Payload preserved for manual retry. Reload challenges to verify state before retrying.`, true);
      } finally {
        challengeInProgress = false;
        btn.disabled = false;
      }
    });
  }
  // ==========================================================================
  // CHAPTER III — RESOURCE MANAGEMENT
  // ==========================================================================
  const loadResourcesBtn = document.getElementById("forest-load-resources-button");
  const resourcesStatusEl = document.getElementById("forest-resources-status");
  const resourcesTableEl = document.getElementById("forest-resources-table");
  const resourcePlayerSelect = document.getElementById("forest-resource-player");
  const resourceTypeSelect = document.getElementById("forest-resource-type");
  const resourceUsecaseSelect = document.getElementById("forest-resource-usecase");
  const resourceQuantityInput = document.getElementById("forest-resource-quantity");
  const resourceConfirmCheckbox = document.getElementById("forest-resource-confirm-checkbox");
  const administerResourceBtn = document.getElementById("forest-administer-resource-button");
  const correctionPlayerSelect = document.getElementById("forest-correction-player");
  const correctionTypeSelect = document.getElementById("forest-correction-type");
  const correctionBucketSelect = document.getElementById("forest-correction-bucket");
  const correctionDirectionSelect = document.getElementById("forest-correction-direction");
  const correctionQuantityInput = document.getElementById("forest-correction-quantity");
  const correctionReasonInput = document.getElementById("forest-correction-reason");
  const correctionConfirmCheckbox = document.getElementById("forest-correction-confirm-checkbox");
  const recordCorrectionBtn = document.getElementById("forest-record-correction-button");
  const resourceStatusEl = document.getElementById("forest-resource-status");

  let loadedResources = null;
  let resourceInProgress = false;
  let correctionInProgress = false;

  function setResourcesStatus(message, isError = false) {
    if (!resourcesStatusEl) return;
    resourcesStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  function setResourceStatus(message, isError = false) {
    if (!resourceStatusEl) return;
    resourceStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  function populatePlayerSelects(players) {
    const options = (players || []).map((p) => `<option value="${p.player_id}">${escapeHTML(p.player_name || "Unknown")} (ID: ${p.player_id})</option>`).join("");
    if (resourcePlayerSelect) resourcePlayerSelect.innerHTML = options;
    if (correctionPlayerSelect) correctionPlayerSelect.innerHTML = options;
  }

  function renderResourcesTable(states) {
    if (!resourcesTableEl) return;
    if (!Array.isArray(states) || states.length === 0) {
      resourcesTableEl.innerHTML = "<p>No resource states loaded.</p>";
      return;
    }
    resourcesTableEl.innerHTML = `
      <div class="table-scroll">
        <table>
          <thead>
            <tr><th>Player</th><th>Hearts</th><th>Survival</th><th>Infection</th><th>Medkits</th><th>Antidotes</th><th>Pending Antidotes</th><th>Critical H2H Wins</th><th>Win Streak</th><th>Consec Losses</th></tr>
          </thead>
          <tbody>
            ${states.map((s) => `
              <tr>
                <td>${escapeHTML(s.player_name || "Unknown")} (ID: ${escapeHTML(s.player_id)})</td>
                <td>${escapeHTML(s.hearts)}</td>
                <td>${escapeHTML(s.survival_status)}</td>
                <td>${escapeHTML(s.infection_status)}</td>
                <td>${escapeHTML(s.medkits)}</td>
                <td>${escapeHTML(s.antidotes)}</td>
                <td>${escapeHTML(s.pending_antidotes)}</td>
                <td>${escapeHTML(s.critical_h2h_wins)}</td>
                <td>${escapeHTML(s.win_streak_wins)}</td>
                <td>${escapeHTML(s.consecutive_losses)}</td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
    `;
  }

  if (loadResourcesBtn) {
    loadResourcesBtn.addEventListener("click", async () => {
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      const gwNumber = Number(gwSelect.value);
      setResourcesStatus(`Loading resource state for GW${gwNumber}...`);
      resourcesTableEl.innerHTML = "";
      loadedResources = null;
      try {
        const response = await fetch(`/api/admin/forest/resources?gw_number=${gwNumber}`, {
          method: "GET",
          headers: { Authorization: `Bearer ${token}` }
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "LOAD_RESOURCES_FAILED");
        }
        loadedResources = result;
        renderResourcesTable(result.players);
        populatePlayerSelects(result.players);
        setResourcesStatus(`Loaded ${result.player_count} resource states for GW${gwNumber}.`);
      } catch (error) {
        setResourcesStatus(error.message || "Failed to load resource state.", true);
        loadedResources = null;
      }
    });
  }

  if (administerResourceBtn) {
    let administerPayload = null;
    administerResourceBtn.addEventListener("click", async () => {
      if (resourceInProgress) return;
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      const gwNumber = Number(gwSelect.value);
      if (!loadedResources) {
        setResourceStatus("Load resource state before administering.", true);
        return;
      }
      if (!resourceConfirmCheckbox || !resourceConfirmCheckbox.checked) {
        setResourceStatus("Please check the confirmation box before submitting.", true);
        return;
      }
      const playerId = Number(resourcePlayerSelect.value);
      if (!Number.isInteger(playerId) || playerId <= 0) {
        setResourceStatus("Invalid player selection.", true);
        return;
      }
      const resourceType = resourceTypeSelect.value;
      const useCase = resourceUsecaseSelect.value;
      const quantity = Number(resourceQuantityInput.value);
      if (!Number.isInteger(quantity) || quantity <= 0) {
        setResourceStatus("Quantity must be a positive integer.", true);
        return;
      }
      const idempotencyKey = administerPayload?.idempotency_key || `resource:${playerId}:${gwNumber}:${useCase}:${Date.now()}`;
      administerPayload = {
        gw_number: gwNumber,
        player_id: playerId,
        resource_type: resourceType,
        use_case: useCase,
        quantity: quantity,
        idempotency_key: idempotencyKey
      };

      resourceInProgress = true;
      administerResourceBtn.disabled = true;
      setResourceStatus("Administering resource...");

      try {
        const response = await fetch("/api/admin/forest/administer-resource", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify(administerPayload)
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "ADMINISTER_RESOURCE_FAILED");
        } else {
          setResourceStatus(`Resource administered for player ${playerId} in GW${gwNumber}. ${JSON.stringify(result.result)}`);
          administerPayload = null;
          resourceConfirmCheckbox.checked = false;
        }
      } catch (error) {
        setResourceStatus(`${error.message || "Failed to administer resource."} — Payload preserved for manual retry. Reload resource state to verify before retrying.`, true);
      } finally {
        resourceInProgress = false;
        administerResourceBtn.disabled = false;
      }
    });
  }

  if (recordCorrectionBtn) {
    let correctionPayload = null;
    recordCorrectionBtn.addEventListener("click", async () => {
      if (correctionInProgress) return;
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      const gwNumber = Number(gwSelect.value);
      if (!loadedResources) {
        setResourceStatus("Load resource state before recording a correction.", true);
        return;
      }
      const reason = correctionReasonInput.value.trim();
      if (!reason) {
        setResourceStatus("A mandatory reason is required for corrections.", true);
        return;
      }
      if (!correctionConfirmCheckbox || !correctionConfirmCheckbox.checked) {
        setResourceStatus("Please check the confirmation box before submitting.", true);
        return;
      }
      const playerId = Number(correctionPlayerSelect.value);
      if (!Number.isInteger(playerId) || playerId <= 0) {
        setResourceStatus("Invalid player selection.", true);
        return;
      }
      const resourceType = correctionTypeSelect.value;
      const bucket = correctionBucketSelect.value;
      const direction = correctionDirectionSelect.value;
      const quantity = Number(correctionQuantityInput.value);
      if (!Number.isInteger(quantity) || quantity <= 0) {
        setResourceStatus("Quantity must be a positive integer.", true);
        return;
      }
      const idempotencyKey = correctionPayload?.idempotency_key || `correction:${playerId}:${gwNumber}:${resourceType}:${direction}:${Date.now()}`;
      correctionPayload = {
        gw_number: gwNumber,
        player_id: playerId,
        resource_type: resourceType,
        inventory_bucket: bucket,
        direction: direction,
        quantity: quantity,
        reason: reason,
        idempotency_key: idempotencyKey
      };

      correctionInProgress = true;
      recordCorrectionBtn.disabled = true;
      setResourceStatus("Recording correction...");

      try {
        const response = await fetch("/api/admin/forest/record-resource-correction", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify(correctionPayload)
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "RECORD_CORRECTION_FAILED");
        } else {
          setResourceStatus(`Correction recorded for player ${playerId} in GW${gwNumber}. ${JSON.stringify(result.result)}`);
          correctionPayload = null;
          correctionConfirmCheckbox.checked = false;
          correctionReasonInput.value = "";
        }
      } catch (error) {
        setResourceStatus(`${error.message || "Failed to record correction."} — Payload preserved for manual retry. Reload resource state to verify before retrying.`, true);
      } finally {
        correctionInProgress = false;
        recordCorrectionBtn.disabled = false;
      }
    });
  }
  // ==========================================================================
  // CHAPTER III — RESOURCE TRANSACTION HISTORY
  // ==========================================================================
  const loadHistoryBtn = document.getElementById("forest-load-history-button");
  const historyStatusEl = document.getElementById("forest-history-status");
  const historyTableEl = document.getElementById("forest-history-table");
  const historyPaginationEl = document.getElementById("forest-history-pagination");
  const historyResourceTypeSelect = document.getElementById("forest-history-resource-type");
  const historyTxTypeSelect = document.getElementById("forest-history-tx-type");
  const historyPlayerSelect = document.getElementById("forest-history-player");

  let historyInProgress = false;
  let historyOffset = 0;
  let historyTotalCount = 0;
  const HISTORY_PAGE_SIZE = 50;

  function setHistoryStatus(message, isError = false) {
    if (!historyStatusEl) return;
    historyStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  function renderHistoryTable(rows) {
    if (!historyTableEl) return;
    if (!Array.isArray(rows) || rows.length === 0) {
      historyTableEl.innerHTML = "<p>No history records found.</p>";
      return;
    }
    historyTableEl.innerHTML = `
      <div class="table-scroll">
        <table>
          <thead>
            <tr><th>ID</th><th>Gameweek</th><th>Player</th><th>Resource</th><th>Type</th><th>Bucket</th><th>Direction</th><th>Qty</th><th>Source</th><th>Reason</th><th>Actor</th><th>Created</th></tr>
          </thead>
          <tbody>
            ${rows.map((r) => `
              <tr>
                <td>${escapeHTML(r.transaction_id)}</td>
                <td>${escapeHTML(r.gameweek_number)}</td>
                <td>${escapeHTML(r.player_name || "Unknown")} (ID: ${escapeHTML(r.player_id)})</td>
                <td>${escapeHTML(r.resource_type)}</td>
                <td>${escapeHTML(r.transaction_type)}</td>
                <td>${escapeHTML(r.inventory_bucket)}</td>
                <td>${escapeHTML(r.inventory_direction)}</td>
                <td>${escapeHTML(r.quantity)}</td>
                <td>${escapeHTML(r.source_type)}</td>
                <td>${escapeHTML(r.reason || "—")}</td>
                <td>${escapeHTML(r.actor_label || "—")}</td>
                <td>${escapeHTML(r.created_at)}</td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
    `;
  }

  function renderHistoryPagination() {
    if (!historyPaginationEl) return;
    const currentPage = Math.floor(historyOffset / HISTORY_PAGE_SIZE) + 1;
    const totalPages = Math.max(1, Math.ceil(historyTotalCount / HISTORY_PAGE_SIZE));
    const prevDisabled = historyOffset <= 0;
    const nextDisabled = historyOffset + HISTORY_PAGE_SIZE >= historyTotalCount;
    historyPaginationEl.innerHTML = `
      <div class="forest-pagination">
        <button id="forest-history-prev" type="button" ${prevDisabled ? "disabled" : ""}>PREVIOUS</button>
        <span>Page ${escapeHTML(currentPage)} of ${escapeHTML(totalPages)} (${escapeHTML(historyTotalCount)} total)</span>
        <button id="forest-history-next" type="button" ${nextDisabled ? "disabled" : ""}>NEXT</button>
      </div>
    `;
    const prevBtn = document.getElementById("forest-history-prev");
    const nextBtn = document.getElementById("forest-history-next");
    if (prevBtn) {
      prevBtn.addEventListener("click", () => {
        if (historyOffset >= HISTORY_PAGE_SIZE) {
          historyOffset -= HISTORY_PAGE_SIZE;
          loadHistory();
        }
      });
    }
    if (nextBtn) {
      nextBtn.addEventListener("click", () => {
        if (historyOffset + HISTORY_PAGE_SIZE < historyTotalCount) {
          historyOffset += HISTORY_PAGE_SIZE;
          loadHistory();
        }
      });
    }
  }

  async function loadHistory() {
    if (historyInProgress) return;
    const token = await getAccessTokenOrWarn();
    if (!token) return;
    const gwNumber = Number(gwSelect.value);

    historyInProgress = true;
    if (loadHistoryBtn) loadHistoryBtn.disabled = true;
    setHistoryStatus("Loading history...");

    try {
      const params = new URLSearchParams();
      params.set("gw_number", String(gwNumber));
      params.set("limit", String(HISTORY_PAGE_SIZE));
      params.set("offset", String(historyOffset));

      const resourceType = historyResourceTypeSelect?.value;
      if (resourceType) params.set("resource_type", resourceType);

      const txType = historyTxTypeSelect?.value;
      if (txType) params.set("transaction_type", txType);

      const playerId = historyPlayerSelect?.value;
      if (playerId) params.set("player_id", playerId);

      const response = await fetch(`/api/admin/forest/resource-history?${params.toString()}`, {
        method: "GET",
        headers: { Authorization: `Bearer ${token}` }
      });
      const result = await response.json();
      if (!response.ok || !result.success) {
        throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "LOAD_HISTORY_FAILED");
      }
      historyTotalCount = result.total_count || 0;
      renderHistoryTable(result.history);
      renderHistoryPagination();
      setHistoryStatus(`Loaded ${result.history.length} of ${historyTotalCount} records.`);
    } catch (error) {
      setHistoryStatus(error.message || "Failed to load history.", true);
      historyTableEl.innerHTML = "";
      historyPaginationEl.innerHTML = "";
    } finally {
      historyInProgress = false;
      if (loadHistoryBtn) loadHistoryBtn.disabled = false;
    }
  }

  if (loadHistoryBtn) {
    loadHistoryBtn.addEventListener("click", () => {
      historyOffset = 0;
      loadHistory();
    });
  }

  // Reset offset on filter change
  function resetHistoryOffset() {
    historyOffset = 0;
  }

  if (historyResourceTypeSelect) {
    historyResourceTypeSelect.addEventListener("change", resetHistoryOffset);
  }
  if (historyTxTypeSelect) {
    historyTxTypeSelect.addEventListener("change", resetHistoryOffset);
  }
  if (historyPlayerSelect) {
    historyPlayerSelect.addEventListener("change", resetHistoryOffset);
  }

  // Populate history player select from loaded resources
  const origPopulatePlayerSelects = populatePlayerSelects;
  // We'll hook into loadResources by overriding is not possible; instead, listen for resources load
  // The resources load already populates resourcePlayerSelect and correctionPlayerSelect.
  // We'll add history player population after loadResources sets loadedResources.
  // For simplicity, we'll populate history player select when history is loaded (no player names needed, just IDs).
  // Actually, we can populate from the resource states if available.
  // Let's add a small hook: after loadResources succeeds, populate historyPlayerSelect too.
  // We'll monkey-patch by adding an event listener on the load resources button's completion.
  // Since loadResources is inline, we'll instead populate historyPlayerSelect inside loadHistory? No.
  // Better: override populatePlayerSelects to also fill historyPlayerSelect.
  function populateHistoryPlayerSelect(players) {
    if (!historyPlayerSelect) return;
    const currentValue = historyPlayerSelect.value;
    const options = ['<option value="">ALL</option>'].concat(
      (players || []).map((p) => `<option value="${p.player_id}">${escapeHTML(p.player_name || "Unknown")} (ID: ${p.player_id})</option>`)
    ).join("");
    historyPlayerSelect.innerHTML = options;
    if (currentValue) historyPlayerSelect.value = currentValue;
  }

  // Wrap the existing populatePlayerSelects to also populate history player select
  const _origPopulate = populatePlayerSelects;
  populatePlayerSelects = function(players) {
    _origPopulate(players);
    populateHistoryPlayerSelect(players);
  };
  // ==========================================================================
  // CHAPTER III — CLOSE TREATMENT WINDOW & FINALIZE SNAPSHOT
  // ==========================================================================
  const closeTreatmentBtn = document.getElementById("forest-close-treatment-button");
  const closeTreatmentStatusEl = document.getElementById("forest-close-treatment-status");
  const closeTreatmentCheckbox = document.getElementById("forest-close-treatment-confirm-checkbox");
  const finalizeSnapshotBtn = document.getElementById("forest-finalize-snapshot-button");
  const finalizeSnapshotStatusEl = document.getElementById("forest-finalize-snapshot-status");
  const finalizeSnapshotCheckbox = document.getElementById("forest-finalize-snapshot-confirm-checkbox");

  let closeTreatmentInProgress = false;
  let finalizeSnapshotInProgress = false;

  function setCloseTreatmentStatus(message, isError = false) {
    if (!closeTreatmentStatusEl) return;
    closeTreatmentStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  function setFinalizeSnapshotStatus(message, isError = false) {
    if (!finalizeSnapshotStatusEl) return;
    finalizeSnapshotStatusEl.innerHTML = `<p class="${isError ? "workflow-warning" : "workflow-note"}">${escapeHTML(message)}</p>`;
  }

  if (closeTreatmentBtn) {
    closeTreatmentBtn.addEventListener("click", async () => {
      if (closeTreatmentInProgress) return;
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      if (!closeTreatmentCheckbox || !closeTreatmentCheckbox.checked) {
        setCloseTreatmentStatus("Please check the confirmation box before submitting.", true);
        return;
      }
      const gwNumber = Number(gwSelect.value);
      closeTreatmentInProgress = true;
      closeTreatmentBtn.disabled = true;
      setCloseTreatmentStatus("Closing treatment window...");
      try {
        const response = await fetch("/api/admin/forest/close-treatment-window", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify({ gw_number: gwNumber })
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "CLOSE_TREATMENT_FAILED");
        }
        setCloseTreatmentStatus(`Treatment window closed for GW${gwNumber}. ${JSON.stringify(result.result)}`);
        closeTreatmentCheckbox.checked = false;
      } catch (error) {
        setCloseTreatmentStatus(error.message || "Failed to close treatment window.", true);
      } finally {
        closeTreatmentInProgress = false;
        closeTreatmentBtn.disabled = false;
      }
    });
  }

  if (finalizeSnapshotBtn) {
    finalizeSnapshotBtn.addEventListener("click", async () => {
      if (finalizeSnapshotInProgress) return;
      const token = await getAccessTokenOrWarn();
      if (!token) return;
      if (!finalizeSnapshotCheckbox || !finalizeSnapshotCheckbox.checked) {
        setFinalizeSnapshotStatus("Please check the confirmation box before submitting.", true);
        return;
      }
      const gwNumber = Number(gwSelect.value);
      finalizeSnapshotInProgress = true;
      finalizeSnapshotBtn.disabled = true;
      setFinalizeSnapshotStatus("Finalizing gameweek snapshot...");
      try {
        const response = await fetch("/api/admin/forest/finalize-gameweek-snapshot", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json"
          },
          body: JSON.stringify({ gw_number: gwNumber })
        });
        const result = await response.json();
        if (!response.ok || !result.success) {
          if (result.error === "FOREST_SNAPSHOT_MARKED_BUT_INCOMPLETE") {
            setFinalizeSnapshotStatus("Snapshot was previously marked but is incomplete. Manual database intervention required. Contact system administrator.", true);
          } else {
            throw new Error(result.detail ? `${result.error}: ${typeof result.detail === "string" ? result.detail : JSON.stringify(result.detail)}` : result.error || "FINALIZE_SNAPSHOT_FAILED");
          }
        } else {
          setFinalizeSnapshotStatus(`Snapshot finalized for GW${gwNumber}. ${JSON.stringify(result.result)}`);
          finalizeSnapshotCheckbox.checked = false;
        }
      } catch (error) {
        setFinalizeSnapshotStatus(error.message || "Failed to finalize snapshot.", true);
      } finally {
        finalizeSnapshotInProgress = false;
        finalizeSnapshotBtn.disabled = false;
      }
    });
  }
})();
