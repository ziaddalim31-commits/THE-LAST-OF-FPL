"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

process.env.APP_ENV = "test";
process.env.TEST_SUPABASE_URL = "https://test.supabase.co";
process.env.TEST_SUPABASE_PUBLISHABLE_KEY = "sb_publishable_test";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test";
process.env.TEST_SUPABASE_SERVICE_ROLE_KEY = "sb_secret_test";

const { _test } = require("../api/forest-public");
const { computeChallengeStatus, shouldExposeChallengeResults } = _test;
const deadline = "2027-01-01T18:30:00.000Z";

test("an early-processed challenge is flagged for review, not completed", () => {
  assert.equal(computeChallengeStatus(
    { deadline_at: deadline, results_processed_at: "2027-01-01T10:00:00.000Z" },
    null, null, Date.parse("2027-01-01T19:00:00.000Z")
  ), "REVIEW_REQUIRED");
});

test("an audited correction can make an early-processed challenge complete after its deadline", () => {
  assert.equal(computeChallengeStatus(
    { deadline_at: deadline, results_processed_at: "2027-01-01T10:00:00.000Z" },
    null, null, Date.parse("2027-01-01T19:00:00.000Z"), true
  ), "COMPLETED");
});

test("a challenge with valid results cannot appear completed before its deadline", () => {
  assert.equal(computeChallengeStatus(
    { deadline_at: deadline, results_processed_at: "2027-01-01T18:45:00.000Z" },
    null, null, Date.parse("2027-01-01T18:00:00.000Z")
  ), "WAITING_FOR_DEADLINE");
});

test("valid results processed after the deadline appear completed", () => {
  assert.equal(computeChallengeStatus(
    { deadline_at: deadline, results_processed_at: "2027-01-01T18:45:00.000Z" },
    null, null, Date.parse("2027-01-01T19:00:00.000Z")
  ), "COMPLETED");
});

test("missing deadline metadata on a processed challenge requires review", () => {
  assert.equal(computeChallengeStatus(
    { results_processed_at: "2027-01-01T19:00:00.000Z" },
    null, null, Date.parse("2027-01-01T19:01:00.000Z")
  ), "REVIEW_REQUIRED");
});

test("unprocessed challenges with no usable deadline are not shown as active", () => {
  assert.equal(computeChallengeStatus(
    { opens_at: "2027-01-01T17:00:00.000Z" },
    null, null, Date.parse("2027-01-01T19:00:00.000Z")
  ), "DEADLINE_UNAVAILABLE");
});

test("unprocessed challenges retain scheduled and active states", () => {
  assert.equal(computeChallengeStatus(
    { opens_at: "2027-01-01T20:00:00.000Z", deadline_at: deadline },
    null, null, Date.parse("2027-01-01T19:00:00.000Z")
  ), "SCHEDULED");
  assert.equal(computeChallengeStatus(
    { opens_at: "2027-01-01T17:00:00.000Z", deadline_at: deadline },
    null, null, Date.parse("2027-01-01T19:00:00.000Z")
  ), "ACTIVE");
});

test("challenge results remain hidden until the status is validly COMPLETED", () => {
  const processed = { results_processed_at: "2027-01-01T18:45:00.000Z" };
  assert.equal(shouldExposeChallengeResults(processed, "REVIEW_REQUIRED"), false);
  assert.equal(shouldExposeChallengeResults(processed, "WAITING_FOR_DEADLINE"), false);
  assert.equal(shouldExposeChallengeResults(processed, "DEADLINE_UNAVAILABLE"), false);
  assert.equal(shouldExposeChallengeResults(processed, "COMPLETED"), true);
  assert.equal(shouldExposeChallengeResults(null, "COMPLETED"), false);
});
