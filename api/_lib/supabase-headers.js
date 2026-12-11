"use strict";

// Supabase API-key header rules.
// Modern Supabase keys (sb_secret_..., sb_publishable_...) are opaque
// strings and must be sent ONLY in the `apikey` header; sending an
// sb_secret_ key as an Authorization Bearer token is rejected by
// Supabase ("Invalid API key"). Legacy JWT service_role keys are
// accepted in both headers and keep the historical behavior. End-user
// JWTs are unaffected: admin flows still send the actual user's token
// as Bearer together with the publishable apikey (handled separately
// at those call sites, not via this helper).

function isModernSecretKey(key) {
  return typeof key === "string" && key.startsWith("sb_secret_");
}

function serviceRoleHeaders(key, extraHeaders) {
  const headers = {};
  if (key) {
    headers.apikey = key;
    if (!isModernSecretKey(key)) {
      headers.Authorization = `Bearer ${key}`;
    }
  }
  return Object.assign(headers, extraHeaders || {});
}

module.exports = { isModernSecretKey, serviceRoleHeaders };
