"use strict";

const APP_ENV_VALUES = new Set(["test", "production"]);

function fail(code, message) {
    const error = new Error(message || code);
    error.code = code;
    throw error;
}

function readAppEnv(env = process.env, options = {}) {
    const appEnv = String(env.APP_ENV || "").trim().toLowerCase();
    if (!APP_ENV_VALUES.has(appEnv)) {
        fail("APP_ENV_INVALID", "APP_ENV must be exactly test or production");
    }

    const isTest = appEnv === "test";
    const urlEnvName = isTest ? "TEST_SUPABASE_URL" : "SUPABASE_URL";
    const publishableKeyEnvName = isTest ? "TEST_SUPABASE_PUBLISHABLE_KEY" : "SUPABASE_PUBLISHABLE_KEY";
    const serviceRoleKeyEnvName = isTest ? "TEST_SUPABASE_SERVICE_ROLE_KEY" : "SUPABASE_SERVICE_ROLE_KEY";

    const url = env[urlEnvName];
    const publishableKey = env[publishableKeyEnvName];
    const serviceRoleKey = env[serviceRoleKeyEnvName];

    if (options.requireSupabase !== false) {
        if (!url) fail("ENV_CONFIG_INVALID", `${urlEnvName} is required for ${appEnv}`);
        if (!publishableKey) fail("ENV_CONFIG_INVALID", `${publishableKeyEnvName} is required for ${appEnv}`);
        if (!/^https:\/\//i.test(url)) fail("ENV_CONFIG_INVALID", `${urlEnvName} must be an https URL`);
        if (/^sb_secret_/i.test(publishableKey)) fail("ENV_CONFIG_INVALID", `${publishableKeyEnvName} must not be a secret key`);
        if (/^eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(publishableKey)) {
            fail("ENV_CONFIG_INVALID", `${publishableKeyEnvName} must not be a JWT service role key`);
        }
    }

    if (serviceRoleKey && /^sb_publishable_/i.test(serviceRoleKey)) {
        fail("ENV_CONFIG_INVALID", `${serviceRoleKeyEnvName} must not be a publishable key`);
    }

    return Object.freeze({
        appEnv,
        url: url || "",
        publishableKey: publishableKey || "",
        serviceRoleKey: serviceRoleKey || "",
        urlEnvName,
        publishableKeyEnvName,
        serviceRoleKeyEnvName
    });
}

function getAppEnv(env = process.env, options = {}) {
    return readAppEnv(env, options);
}

function requireAppEnv(env = process.env, options = {}) {
    return readAppEnv(env, options);
}

module.exports = { getAppEnv, requireAppEnv, readAppEnv };