"use strict";

/**
 * Netlify adapter for the existing Vercel-style API handlers.
 * Keeps the current /api/* URLs and passes requests to the same handlers,
 * so business logic and Supabase access remain unchanged.
 */

function routedPath(event) {
  const functionPrefix = "/.netlify/functions/api";
  let pathname = String(event && event.path || "/");

  if (pathname.startsWith(functionPrefix)) {
    pathname = pathname.slice(functionPrefix.length) || "/";
  } else if (pathname === "/api" || pathname.startsWith("/api/")) {
    pathname = pathname.slice(4) || "/";
  }

  if (!pathname.startsWith("/")) pathname = "/" + pathname;
  return pathname;
}

function buildQuery(event) {
  const params = new URLSearchParams();
  const multi = event && event.multiValueQueryStringParameters;
  const single = event && event.queryStringParameters;

  if (multi && typeof multi === "object") {
    for (const [key, values] of Object.entries(multi)) {
      for (const value of Array.isArray(values) ? values : [values]) {
        if (value !== null && value !== undefined) params.append(key, String(value));
      }
    }
  } else if (single && typeof single === "object") {
    for (const [key, value] of Object.entries(single)) {
      if (value !== null && value !== undefined) params.append(key, String(value));
    }
  }

  return params;
}

function parseBody(event) {
  if (!event || event.body === null || event.body === undefined || event.body === "") {
    return undefined;
  }

  let raw = event.body;
  if (event.isBase64Encoded) {
    raw = Buffer.from(raw, "base64").toString("utf8");
  }

  const headers = event.headers || {};
  const contentType = String(headers["content-type"] || headers["Content-Type"] || "");
  if (contentType.toLowerCase().includes("application/json")) {
    try {
      return JSON.parse(raw);
    } catch (_) {
      return raw;
    }
  }
  return raw;
}

function createResponse() {
  const response = {
    statusCode: 200,
    headers: {},
    body: "",
    setHeader(name, value) {
      this.headers[String(name).toLowerCase()] = String(value);
      return this;
    },
    getHeader(name) {
      return this.headers[String(name).toLowerCase()];
    },
    status(code) {
      this.statusCode = Number(code) || 200;
      return this;
    },
    json(value) {
      this.setHeader("content-type", "application/json; charset=utf-8");
      this.body = JSON.stringify(value);
      return this;
    },
    send(value) {
      if (value !== null && typeof value === "object" && !Buffer.isBuffer(value)) {
        return this.json(value);
      }
      this.body = value === undefined || value === null ? "" : String(value);
      return this;
    },
    end(value) {
      if (value !== undefined) this.body = String(value);
      return this;
    }
  };
  return response;
}

function createNetlifyHandler(resolveHandler) {
  return async function handler(event) {
    const pathname = routedPath(event);
    const handlerForPath = resolveHandler(pathname);

    if (typeof handlerForPath !== "function") {
      return {
        statusCode: 404,
        headers: { "content-type": "application/json; charset=utf-8" },
        body: JSON.stringify({ error: "API_ENDPOINT_NOT_FOUND" })
      };
    }

    const query = buildQuery(event);
    const queryString = query.toString();
    const req = {
      method: String(event && event.httpMethod || "GET").toUpperCase(),
      url: "/api" + pathname + (queryString ? "?" + queryString : ""),
      headers: event && event.headers || {},
      query: {}
    };

    for (const [key, value] of query.entries()) {
      if (Object.prototype.hasOwnProperty.call(req.query, key)) {
        req.query[key] = Array.isArray(req.query[key]) ? req.query[key].concat(value) : [req.query[key], value];
      } else {
        req.query[key] = value;
      }
    }
    req.body = parseBody(event);

    const res = createResponse();
    try {
      await handlerForPath(req, res);
      return {
        statusCode: res.statusCode,
        headers: res.headers,
        body: res.body === undefined || res.body === null ? "" : String(res.body),
        isBase64Encoded: false
      };
    } catch (error) {
      console.error("Netlify API adapter failed:", error && error.message ? error.message : "unknown_error");
      return {
        statusCode: 500,
        headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
        body: JSON.stringify({ error: "INTERNAL_SERVER_ERROR" })
      };
    }
  };
}

function resolveApiHandler(pathname) {
  const routes = {
    "/admin": () => require("../../api/admin.js"),
    "/admin/confirm-results": () => require("../../api/admin/confirm-results.js"),
    "/admin/fixtures-preview": () => require("../../api/admin/fixtures-preview.js"),
    "/admin/fixtures-save": () => require("../../api/admin/fixtures-save.js"),
    "/admin/history": () => require("../../api/admin/history.js"),
    "/admin/preview": () => require("../../api/admin/preview.js"),
    "/forest-matches": () => require("../../api/forest-matches.js"),
    "/forest-public": () => require("../../api/forest-public.js"),
    "/gameweeks": () => require("../../api/gameweeks.js"),
    "/live": () => require("../../api/live.js"),
    "/team": () => require("../../api/team.js")
  };

  if (pathname.startsWith("/admin/forest/")) {
    return require("../../api/admin/forest/[...action].js");
  }

  const load = routes[pathname];
  return load ? load() : null;
}

exports.handler = createNetlifyHandler(resolveApiHandler);
exports.createNetlifyHandler = createNetlifyHandler;
