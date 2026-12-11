"use strict";

const { requireAppEnv } = require("./env");

function requireTestEnv() {
    return requireAppEnv();
}

module.exports = { requireTestEnv, requireAppEnv };