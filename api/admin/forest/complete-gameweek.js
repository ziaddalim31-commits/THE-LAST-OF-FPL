"use strict";

// P30 Phase 1: Chapter III gameweek completion as a guarded status
// transition ONLY. This endpoint flips gameweeks.status to COMPLETED
// after validating the Forest fixtures; it never writes match results,
// hearts, Survival Points, infection state, or resources. H2H results,
// challenge processing, treatment, and snapshot remain separate steps
// enforced by their own RPC prerequisites.
//
// Idempotency: an already-COMPLETED gameweek returns success without a
// write, and the transition itself is a conditional PATCH
// (id + current status) so concurrent repeats cannot double-apply.

const { requireAppEnv } = require("../../_lib/env");

const APP_ENV = requireAppEnv();
const SUPABASE_URL = APP_ENV.url;
const SUPABASE_SERVICE_ROLE_KEY = APP_ENV.serviceRoleKey;

const {
  send,
  parseJsonBody,
  requireForestAdmin,
  resolveForestGameweek
} = require("../../_lib/forest-admin");

const ELIGIBLE_STATUSES = ["PENDING", "IN_PROGRESS"];

async function serviceRequest(path, options = {}) {
  const response = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    method: options.method || "GET",
    headers: {
      apikey: SUPABASE_SERVICE_ROLE_KEY,
      Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
      "Content-Type": "application/json",
      ...(options.headers || {})
    },
    body: options.body ? JSON.stringify(options.body) : undefined
  });
  const data = await response.json().catch(() => null);
  return { ok: response.ok, status: response.status, data };
}

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "POST" });
  if (!admin) return;

  try {
    const body = parseJsonBody(req);
    const resolved = await resolveForestGameweek(body.gw_number);
    if (!resolved.ok) {
      return send(res, resolved.status, { error: resolved.error, detail: resolved.detail });
    }

    const { gwNumber, gameweekId, gameweek } = resolved;
    const currentStatus = String(gameweek.status || "").trim().toUpperCase();

    // Idempotent replay: already completed, nothing to write.
    if (currentStatus === "COMPLETED") {
      return send(res, 200, {
        success: true,
        gw_number: gwNumber,
        gameweek_id: gameweekId,
        result: { completed: true, idempotent: true, status: "COMPLETED" }
      });
    }

    if (!ELIGIBLE_STATUSES.includes(currentStatus)) {
      return send(res, 409, {
        error: "FOREST_INVALID_GAMEWEEK_STATUS",
        detail: `GW${gwNumber} is ${currentStatus || "UNKNOWN"} and cannot be completed.`
      });
    }

    // Validate fixtures before any transition: exactly 7 PENDING matches
    // covering the 14-player Forest cohort exactly once.
    const matchesRes = await serviceRequest(
      `matches?select=id,player_a_id,player_b_id,status&gameweek_id=eq.${gameweekId}&order=id.asc`
    );
    if (!matchesRes.ok || !Array.isArray(matchesRes.data)) {
      console.error("Forest complete-gameweek fixture load failed:", matchesRes.data);
      return send(res, 502, { error: "FOREST_COMPLETE_GAMEWEEK_FAILED" });
    }
    const matches = matchesRes.data;

    if (matches.length !== 7) {
      return send(res, 409, {
        error: "FOREST_FIXTURE_COUNT_INVALID",
        detail: `GW${gwNumber} has ${matches.length} fixture(s); exactly 7 are required before completion.`
      });
    }

    if (matches.some((m) => String(m.status || "").trim().toUpperCase() !== "PENDING")) {
      return send(res, 409, {
        error: "FOREST_FIXTURE_NOT_PENDING",
        detail: "All GW fixtures must be PENDING before completion (H2H may already be confirmed)."
      });
    }

    const fixturePlayerIds = [];
    let selfPair = false;
    matches.forEach((m) => {
      if (String(m.player_a_id) === String(m.player_b_id)) selfPair = true;
      fixturePlayerIds.push(String(m.player_a_id), String(m.player_b_id));
    });
    const uniqueFixturePlayers = new Set(fixturePlayerIds);
    if (selfPair || uniqueFixturePlayers.size !== 14) {
      return send(res, 409, {
        error: "FOREST_FIXTURE_COVERAGE_INVALID",
        detail: "GW fixtures must cover 14 unique players with no self-pairings."
      });
    }

    const statesRes = await serviceRequest(
      "chapter_player_state?select=player_id&chapter_key=eq.CHAPTER_III_FOREST"
    );
    if (!statesRes.ok || !Array.isArray(statesRes.data)) {
      console.error("Forest complete-gameweek state load failed:", statesRes.data);
      return send(res, 502, { error: "FOREST_COMPLETE_GAMEWEEK_FAILED" });
    }
    const cohortIds = new Set(statesRes.data.map((row) => String(row.player_id)));
    if (cohortIds.size !== 14) {
      return send(res, 409, {
        error: "FOREST_COHORT_INCOMPLETE",
        detail: `Forest cohort has ${cohortIds.size} player state(s); exactly 14 are required.`
      });
    }
    if (fixturePlayerIds.some((id) => !cohortIds.has(id))) {
      return send(res, 409, {
        error: "FOREST_FIXTURE_PLAYER_NOT_IN_COHORT",
        detail: "A GW fixture player has no Chapter III Forest state record."
      });
    }

    // Conditional transition: only the row still in the observed status
    // is updated, so a concurrent completion cannot be applied twice.
    const patchRes = await serviceRequest(
      `gameweeks?select=id,gw_number,status&id=eq.${gameweekId}&status=eq.${encodeURIComponent(currentStatus)}`,
      {
        method: "PATCH",
        headers: { Prefer: "return=representation" },
        body: { status: "COMPLETED" }
      }
    );
    if (!patchRes.ok || !Array.isArray(patchRes.data)) {
      console.error("Forest complete-gameweek transition failed:", patchRes.data);
      return send(res, 502, { error: "FOREST_COMPLETE_GAMEWEEK_FAILED" });
    }

    if (patchRes.data.length === 0) {
      // Lost the race: re-read and report idempotent completion if the
      // gameweek is now COMPLETED, otherwise surface the conflict.
      const recheck = await resolveForestGameweek(gwNumber);
      const nowStatus = recheck.ok ? String(recheck.gameweek.status || "").trim().toUpperCase() : "";
      if (nowStatus === "COMPLETED") {
        return send(res, 200, {
          success: true,
          gw_number: gwNumber,
          gameweek_id: gameweekId,
          result: { completed: true, idempotent: true, status: "COMPLETED" }
        });
      }
      return send(res, 409, {
        error: "FOREST_GAMEWEEK_STATUS_CHANGED",
        detail: `GW${gwNumber} moved out of ${currentStatus} during completion; reload before retrying.`
      });
    }

    return send(res, 200, {
      success: true,
      gw_number: gwNumber,
      gameweek_id: gameweekId,
      result: { completed: true, idempotent: false, status: "COMPLETED" }
    });
  } catch (error) {
    console.error("Forest complete-gameweek failed:", error);
    return send(res, 500, { error: "FOREST_COMPLETE_GAMEWEEK_ERROR" });
  }
};
