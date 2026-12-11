"use strict";

const FPL_LINKS = require("../../data/fpl-links.json");

const POINTS = {
    12: { 1: 50, 2: 40, 3: 30, 4: 35 },
    13: { 1: 50, 2: 40, 3: 30, 4: 35 },
    14: { 1: 50, 2: 40, 3: 30, 4: 35 }
};

const UPDATED_AT = "2026-11-30T12:00:00.000Z";

function createLiveStub() {
    const handler = async function handler(req, res) {
        let gw = null;
        try {
            const url = new URL(req.url || "/api/live", "http://localhost");
            const raw = url.searchParams.get("gw");
            gw = raw === null ? null : Number(raw);
        } catch (error) {
            gw = null;
        }
        if (gw === null || !POINTS[gw]) {
            res.statusCode = 404;
            res.setHeader("Content-Type", "application/json; charset=utf-8");
            res.end(JSON.stringify({ ok: false, error: "gameweek_not_found", gw }));
            return;
        }

        const players = {};
        for (let id = 1; id <= 24; id += 1) {
            players[String(id)] = {
                fpl_entry_id: FPL_LINKS[String(id)],
                points: POINTS[gw][id] === undefined ? 0 : POINTS[gw][id],
                on_field: 0,
                vice_captain_points: null,
                bench_points: null,
                stale: false,
                error: null
            };
        }

        res.statusCode = 200;
        res.setHeader("Content-Type", "application/json; charset=utf-8");
        res.setHeader("Cache-Control", "no-store");
        res.end(JSON.stringify({
            ok: true,
            phase: "harness",
            gw,
            status: "FINAL",
            final: true,
            data_checked: true,
            provisional: false,
            stale: false,
            updated_at: UPDATED_AT,
            source: "deterministic-stub",
            players,
            warnings: []
        }));
    };

    handler.POINTS = POINTS;
    handler.UPDATED_AT = UPDATED_AT;
    return handler;
}

module.exports = { createLiveStub, POINTS, UPDATED_AT };