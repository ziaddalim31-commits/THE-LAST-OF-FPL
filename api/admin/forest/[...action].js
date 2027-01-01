"use strict";

// Consolidated Chapter III Forest admin router.
//
// Vercel Hobby allows at most 12 Serverless Functions per deployment, so
// the 18 individual /api/admin/forest/* endpoints live here as ONE
// catch-all function. Each action name maps to its unchanged handler in
// api/_lib/forest/ (underscore dirs are helpers, not functions). URLs,
// HTTP methods, validation, responses, and the requireForestAdmin
// authorization flow (ENABLE_FOREST_ADMIN flag + Bearer JWT verified via
// Supabase Auth + is_site_admin RPC) are preserved inside each handler.

const ROUTES = {
  "automation": require("../../_lib/forest/automation"),
  "administer-resource": require("../../_lib/forest/administer-resource"),
  "challenges": require("../../_lib/forest/challenges"),
  "close-treatment-window": require("../../_lib/forest/close-treatment-window"),
  "complete-gameweek": require("../../_lib/forest/complete-gameweek"),
  "confirm-h2h": require("../../_lib/forest/confirm-h2h"),
  "create-challenge-assignment": require("../../_lib/forest/create-challenge-assignment"),
  "finalize-gameweek-snapshot": require("../../_lib/forest/finalize-gameweek-snapshot"),
  "fixtures": require("../../_lib/forest/fixtures"),
  "generate-fixtures": require("../../_lib/forest/generate-fixtures"),
  "initialize": require("../../_lib/forest/initialize"),
  "preview-ranking": require("../../_lib/forest/preview-ranking"),
  "process-challenge-results": require("../../_lib/forest/process-challenge-results"),
  "repair-gw18-bench-challenge": require("../../_lib/forest/repair-gw18-bench-challenge"),
  "repair-historical-challenge-bonus": require("../../_lib/forest/repair-historical-challenge-bonus"),
  "record-resource-correction": require("../../_lib/forest/record-resource-correction"),
  "record-tiebreak-stats": require("../../_lib/forest/record-tiebreak-stats"),
  "resolve-tie": require("../../_lib/forest/resolve-tie"),
  "resource-history": require("../../_lib/forest/resource-history"),
  "resources": require("../../_lib/forest/resources"),
  "state": require("../../_lib/forest/state")
};

function resolveAction(req) {
  try {
    const pathname = new URL(req.url || "", "http://localhost").pathname;
    const match = pathname.match(/^\/api\/admin\/forest\/([^/]+)\/?$/);
    if (match) return decodeURIComponent(match[1]);
  } catch (error) {
    // Fall through to the query-based route param below.
  }
  const queryAction = req.query ? req.query.action : undefined;
  if (Array.isArray(queryAction) && queryAction.length === 1) return queryAction[0];
  if (typeof queryAction === "string") return queryAction;
  return null;
}

function createForestRouter(routes) {
  return async function forestAdminRouter(req, res) {
    const action = resolveAction(req);
    const handler = action ? routes[action] : null;
    if (typeof handler !== "function") {
      return res.status(404).json({ error: "FOREST_ENDPOINT_NOT_FOUND" });
    }
    return handler(req, res);
  };
}

module.exports = createForestRouter(ROUTES);
module.exports.createForestRouter = createForestRouter;
module.exports.ROUTES = ROUTES;
