"use strict";

// Supabase modern secret-key header behavior.
// - sb_secret_... keys: `apikey` header ONLY (never Authorization Bearer;
//   Supabase rejects sb_secret_ Bearer tokens with "Invalid API key").
// - Legacy JWT service_role keys: historical both-headers behavior kept.
// - End-user JWT flow (publishable apikey + user Bearer) is not part of
//   this helper and remains unchanged at its call sites.

const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");

const { isModernSecretKey, serviceRoleHeaders } = require("../api/_lib/supabase-headers");

const MODERN = "sb_secret_test_dummy_key";
const LEGACY_JWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.dummy.signature";

test("isModernSecretKey detects only sb_secret_ keys", () => {
  assert.equal(isModernSecretKey(MODERN), true);
  assert.equal(isModernSecretKey("sb_publishable_test_dummy_key"), false);
  assert.equal(isModernSecretKey(LEGACY_JWT), false);
  assert.equal(isModernSecretKey(""), false);
  assert.equal(isModernSecretKey(null), false);
  assert.equal(isModernSecretKey(undefined), false);
  assert.equal(isModernSecretKey(42), false);
});

test("sb_secret_ key is sent as apikey only, never as Bearer", () => {
  const headers = serviceRoleHeaders(MODERN, { "Content-Type": "application/json" });
  assert.equal(headers.apikey, MODERN);
  assert.equal(headers.Authorization, undefined);
  assert.equal("Authorization" in headers, false);
  assert.equal(headers["Content-Type"], "application/json");
});

test("legacy JWT service_role key keeps both apikey and Bearer headers", () => {
  const headers = serviceRoleHeaders(LEGACY_JWT, { "Content-Type": "application/json" });
  assert.equal(headers.apikey, LEGACY_JWT);
  assert.equal(headers.Authorization, `Bearer ${LEGACY_JWT}`);
  assert.equal(headers["Content-Type"], "application/json");
});

test("extra headers merge after defaults and may override", () => {
  const headers = serviceRoleHeaders(LEGACY_JWT, {
    "Content-Type": "application/json",
    Prefer: "return=representation",
    Authorization: "Bearer override-token"
  });
  assert.equal(headers.apikey, LEGACY_JWT);
  assert.equal(headers.Authorization, "Bearer override-token");
  assert.equal(headers.Prefer, "return=representation");

  const modern = serviceRoleHeaders(MODERN, { Prefer: "return=representation" });
  assert.equal(modern.apikey, MODERN);
  assert.equal(modern.Authorization, undefined);
  assert.equal(modern.Prefer, "return=representation");
});

test("missing key yields no apikey/Authorization (extras only)", () => {
  assert.deepEqual(serviceRoleHeaders("", { "Content-Type": "application/json" }), {
    "Content-Type": "application/json"
  });
  assert.deepEqual(serviceRoleHeaders(null), {});
  assert.deepEqual(serviceRoleHeaders(undefined), {});
});

function makeRes() {
  return {
    statusCode: 200,
    headers: {},
    body: null,
    setHeader(k, v) { this.headers[k] = v; },
    status(code) { this.statusCode = code; return this; },
    json(payload) { this.body = payload; return this; }
  };
}

function loadForestPublic({ serviceKey, calls }) {
  const saved = {};
  for (const key of ["APP_ENV", "TEST_SUPABASE_URL", "TEST_SUPABASE_PUBLISHABLE_KEY", "TEST_SUPABASE_SERVICE_ROLE_KEY"]) {
    saved[key] = process.env[key];
  }
  const savedFetch = global.fetch;
  process.env.APP_ENV = "test";
  process.env.TEST_SUPABASE_URL = "https://example.supabase.co";
  process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test_dummy_key";
  process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = serviceKey;

  global.fetch = async (url, options = {}) => {
    calls.push({ url, headers: options.headers || {} });
    return { ok: true, status: 200, json: async () => [] };
  };

  const envPath = path.join(__dirname, "..", "api", "_lib", "env.js");
  const headersPath = path.join(__dirname, "..", "api", "_lib", "supabase-headers.js");
  const handlerPath = path.join(__dirname, "..", "api", "forest-public.js");
  for (const p of [handlerPath, envPath, headersPath]) delete require.cache[require.resolve(p)];

  const handler = require(handlerPath);
  const restore = () => {
    global.fetch = savedFetch;
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    for (const p of [handlerPath, envPath, headersPath]) delete require.cache[require.resolve(p)];
  };
  return { handler, restore };
}

test("forest-public sends sb_secret_ as apikey only (no Bearer)", async () => {
  const calls = [];
  const { handler, restore } = loadForestPublic({ serviceKey: MODERN, calls });
  try {
    const res = makeRes();
    await handler({ method: "GET", headers: {}, query: {} }, res);
    assert.equal(res.statusCode, 200);
    assert.ok(calls.length > 0, "expected at least one Supabase request");
    for (const call of calls) {
      assert.equal(call.headers.apikey, MODERN, call.url);
      assert.equal(call.headers.Authorization, undefined, call.url);
    }
  } finally {
    restore();
  }
});

test("forest-public keeps Bearer for legacy JWT service_role keys", async () => {
  const calls = [];
  const { handler, restore } = loadForestPublic({ serviceKey: LEGACY_JWT, calls });
  try {
    const res = makeRes();
    await handler({ method: "GET", headers: {}, query: {} }, res);
    assert.equal(res.statusCode, 200);
    assert.ok(calls.length > 0, "expected at least one Supabase request");
    for (const call of calls) {
      assert.equal(call.headers.apikey, LEGACY_JWT, call.url);
      assert.equal(call.headers.Authorization, `Bearer ${LEGACY_JWT}`, call.url);
    }
  } finally {
    restore();
  }
});
