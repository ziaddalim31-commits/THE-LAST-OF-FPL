"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { createNetlifyHandler } = require("../netlify/functions/api");

test("Netlify adapter preserves API path, query, headers, method and JSON body", async () => {
  let captured;
  const handler = createNetlifyHandler(() => async (req, res) => {
    captured = req;
    res.setHeader("x-test", "ok");
    res.status(201).json({ accepted: true });
  });

  const result = await handler({
    path: "/.netlify/functions/api/admin/forest/automation",
    httpMethod: "POST",
    headers: { "content-type": "application/json", authorization: "Bearer test-token" },
    queryStringParameters: { gw: "20", force: "false" },
    body: JSON.stringify({ dry_run: true }),
    isBase64Encoded: false
  });

  assert.equal(captured.method, "POST");
  assert.equal(captured.url, "/api/admin/forest/automation?gw=20&force=false");
  assert.equal(captured.query.gw, "20");
  assert.deepEqual(captured.body, { dry_run: true });
  assert.equal(captured.headers.authorization, "Bearer test-token");
  assert.equal(result.statusCode, 201);
  assert.equal(result.headers["x-test"], "ok");
  assert.deepEqual(JSON.parse(result.body), { accepted: true });
});

test("Netlify adapter supports direct /api paths and repeated query values", async () => {
  let captured;
  const handler = createNetlifyHandler(() => async (req, res) => {
    captured = req;
    res.status(200).json({ ok: true });
  });

  await handler({
    path: "/api/live",
    httpMethod: "GET",
    multiValueQueryStringParameters: { gw: ["19", "20"] }
  });

  assert.equal(captured.url, "/api/live?gw=19&gw=20");
  assert.deepEqual(captured.query.gw, ["19", "20"]);
});

test("Netlify adapter returns a stable 404 for unknown API paths", async () => {
  const handler = createNetlifyHandler(() => null);
  const result = await handler({ path: "/.netlify/functions/api/not-real", httpMethod: "GET" });
  assert.equal(result.statusCode, 404);
  assert.deepEqual(JSON.parse(result.body), { error: "API_ENDPOINT_NOT_FOUND" });
});
