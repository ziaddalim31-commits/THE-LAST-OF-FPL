"use strict";

const {
  send,
  parseJsonBody,
  parsePositiveInt,
  requireForestAdmin,
  callForestRpc
} = require("../../_lib/forest-admin");

module.exports = async function handler(req, res) {
  const admin = await requireForestAdmin(req, res, { method: "POST" });
  if (!admin) return;

  try {
    const body = parseJsonBody(req);

    if (!Array.isArray(body.players)) {
      return send(res, 400, {
        error: "INVALID_PLAYERS",
        detail: "players must be an array."
      });
    }

    if (body.players.length !== 14) {
      return send(res, 400, {
        error: "INVALID_COHORT_SIZE",
        detail: "Exactly 14 players are required."
      });
    }

    let infectedCount = 0;
    let cleanCount = 0;
    const seenNames = new Set();
    const normalizedPlayers = [];

    for (const item of body.players) {
      const playerName = typeof item?.player_name === "string" ? item.player_name.trim() : "";
      if (!playerName) {
        return send(res, 400, {
          error: "INVALID_PLAYER_NAME",
          detail: "player_name must be a non-empty string."
        });
      }
      if (seenNames.has(playerName)) {
        return send(res, 400, {
          error: "DUPLICATE_PLAYER_NAME",
          detail: `Duplicate player name: ${playerName}`
        });
      }
      seenNames.add(playerName);

      if (typeof item?.entered_infected !== "boolean") {
        return send(res, 400, {
          error: "INVALID_ENTERED_INFECTED",
          detail: "entered_infected must be a boolean."
        });
      }
      if (item.entered_infected) infectedCount++;
      else cleanCount++;

      const hearts = item?.hearts;
      if (typeof hearts !== "number" || !Number.isInteger(hearts) || hearts < 0 || hearts > 3) {
        return send(res, 400, {
          error: "INVALID_HEARTS",
          detail: "hearts must be an integer between 0 and 3."
        });
      }

      const fplPoints = item?.initial_gw14_fpl_points;
      if (typeof fplPoints !== "number" || !Number.isInteger(fplPoints) || fplPoints < 0) {
        return send(res, 400, {
          error: "INVALID_FPL_POINTS",
          detail: "initial_gw14_fpl_points must be a non-negative integer."
        });
      }

      normalizedPlayers.push({
        player_name: playerName,
        entered_infected: item.entered_infected,
        hearts: hearts,
        initial_gw14_fpl_points: fplPoints
      });
    }

    if (infectedCount !== 9 || cleanCount !== 5) {
      return send(res, 400, {
        error: "INVALID_COHORT_COMPOSITION",
        detail: `Expected 9 infected and 5 clean, got ${infectedCount} infected and ${cleanCount} clean.`
      });
    }

    const rpc = await callForestRpc("forest_initialize_chapter_iii", {
      p_players: normalizedPlayers,
      p_actor_user_id: admin.id,
      p_actor_label: admin.label
    });

    if (!rpc.ok) {
      console.error("Forest initialize RPC failed:", rpc.data);
      return send(res, rpc.status >= 400 ? rpc.status : 502, {
        error: "FOREST_INITIALIZE_FAILED",
        detail: "Initialization failed. Check server logs for details."
      });
    }

    return send(res, 200, {
      success: true,
      result: rpc.data
    });
  } catch (error) {
    console.error("Forest initialize failed:", error);
    return send(res, 500, { error: "FOREST_INITIALIZE_ERROR" });
  }
};
