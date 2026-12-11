"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const envPath = require.resolve("../api/_lib/env");
const names = [
    "APP_ENV",
    "TEST_SUPABASE_URL",
    "TEST_SUPABASE_PUBLISHABLE_KEY",
    "TEST_SUPABASE_SERVICE_ROLE_KEY",
    "SUPABASE_URL",
    "SUPABASE_PUBLISHABLE_KEY",
    "SUPABASE_SERVICE_ROLE_KEY"
];

function load(vars) {
    const previous = Object.fromEntries(names.map(name => [name, process.env[name]]));
    for (const name of names) delete process.env[name];
    for (const [name, value] of Object.entries(vars)) process.env[name] = value;
    try {
        delete require.cache[envPath];
        return require(envPath).readAppEnv();
    } finally {
        for (const name of names) {
            if (previous[name] === undefined) delete process.env[name];
            else process.env[name] = previous[name];
        }
        delete require.cache[envPath];
    }
}

test("TEST environment uses only TEST Supabase settings", () => {
    const config = load({
        APP_ENV: "test",
        TEST_SUPABASE_URL: "https://test-project.supabase.co",
        TEST_SUPABASE_PUBLISHABLE_KEY: "sb_publishable_test_only",
        TEST_SUPABASE_SERVICE_ROLE_KEY: "test-service-role",
        SUPABASE_URL: "https://production-project.supabase.co",
        SUPABASE_PUBLISHABLE_KEY: "sb_publishable_production_only",
        SUPABASE_SERVICE_ROLE_KEY: "production-service-role"
    });

    assert.equal(config.appEnv, "test");
    assert.equal(config.url, "https://test-project.supabase.co");
    assert.equal(config.publishableKey, "sb_publishable_test_only");
    assert.equal(config.serviceRoleKey, "test-service-role");
    assert.notEqual(config.url, "https://production-project.supabase.co");
});

test("PRODUCTION environment uses only production Supabase settings", () => {
    const config = load({
        APP_ENV: "production",
        TEST_SUPABASE_URL: "https://test-project.supabase.co",
        TEST_SUPABASE_PUBLISHABLE_KEY: "sb_publishable_test_only",
        TEST_SUPABASE_SERVICE_ROLE_KEY: "test-service-role",
        SUPABASE_URL: "https://production-project.supabase.co",
        SUPABASE_PUBLISHABLE_KEY: "sb_publishable_production_only",
        SUPABASE_SERVICE_ROLE_KEY: "production-service-role"
    });

    assert.equal(config.appEnv, "production");
    assert.equal(config.url, "https://production-project.supabase.co");
    assert.equal(config.publishableKey, "sb_publishable_production_only");
    assert.equal(config.serviceRoleKey, "production-service-role");
    assert.notEqual(config.url, "https://test-project.supabase.co");
});

test("missing APP_ENV fails closed", () => {
    assert.throws(
        () => load({ TEST_SUPABASE_URL: "https://test-project.supabase.co", TEST_SUPABASE_PUBLISHABLE_KEY: "sb_publishable_test_only" }),
        error => error.code === "APP_ENV_INVALID"
    );
});

test("TEST environment cannot fall back to production settings", () => {
    assert.throws(
        () => load({
            APP_ENV: "test",
            SUPABASE_URL: "https://production-project.supabase.co",
            SUPABASE_PUBLISHABLE_KEY: "sb_publishable_production_only"
        }),
        error => error.code === "ENV_CONFIG_INVALID"
    );
});

test("PRODUCTION environment cannot fall back to TEST settings", () => {
    assert.throws(
        () => load({
            APP_ENV: "production",
            TEST_SUPABASE_URL: "https://test-project.supabase.co",
            TEST_SUPABASE_PUBLISHABLE_KEY: "sb_publishable_test_only"
        }),
        error => error.code === "ENV_CONFIG_INVALID"
    );
});

test("JWT service role keys cannot be exposed as publishable keys", () => {
    assert.throws(
        () => load({
            APP_ENV: "production",
            SUPABASE_URL: "https://production-project.supabase.co",
            SUPABASE_PUBLISHABLE_KEY: "eyJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJ0ZXN0In0.dummy"
        }),
        error => error.code === "ENV_CONFIG_INVALID"
    );
});