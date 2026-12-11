"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

// Load with dummy test-only configuration. fetch is stubbed so this test never
// sends a request to Supabase or any other network endpoint.
const names = ["APP_ENV", "TEST_SUPABASE_URL", "TEST_SUPABASE_PUBLISHABLE_KEY"];
const previous = Object.fromEntries(names.map(name => [name, process.env[name]]));
process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://unit-test.invalid";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "unit-test-publishable-key";
const fixturesSaveHandler = require("../api/admin/fixtures-save");
for (const name of names) {
    if (previous[name] === undefined) delete process.env[name];
    else process.env[name] = previous[name];
}

test("standalone fixture-save endpoint remains disabled with HTTP 410", async () => {
    const originalFetch = global.fetch;
    const calls = [];
    global.fetch = async (url, options = {}) => {
        calls.push({ url: String(url), method: options.method || "GET" });
        if (String(url).endsWith("/auth/v1/user")) return { ok: true };
        if (String(url).endsWith("/rpc/is_site_admin")) {
            return { ok: true, json: async () => true };
        }
        throw new Error("UNEXPECTED_NETWORK_REQUEST");
    };

    const response = {
        statusCode: null,
        body: null,
        status(code) { this.statusCode = code; return this; },
        json(body) { this.body = body; return this; },
        setHeader() {}
    };
    try {
        await fixturesSaveHandler({
            method: "POST",
            headers: { authorization: "Bearer unit-test-token" }
        }, response);
        assert.equal(response.statusCode, 410);
        assert.equal(response.body.error, "ATOMIC_WORKFLOW_REQUIRED");
        assert.equal(calls.length, 2);
        assert.ok(calls.every(call => call.url.startsWith("https://unit-test.invalid/")));
    } finally {
        global.fetch = originalFetch;
    }
});
