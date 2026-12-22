#!/usr/bin/env node
/**
 * THE LAST OF FPL — Static Assembly Script (Option A: original SPA)
 * Copies the original single-page site (tracked at the repo root) into ./public
 * so Vercel can publish it as a static site while api/ stays at the root as
 * serverless functions.
 *
 * Run: node shared/assemble/assemble.js
 * Output: ./public/ (Vercel-ready static site)
 *
 * This intentionally does NOT build the incomplete pages/ multi-page scaffold.
 * Original site files are copied verbatim (never simplified or replaced).
 */

const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '..', '..');
const PUBLIC_DIR = path.join(ROOT, 'public');

// Original site files (relative to repo root) required by index.html.
const SPA_FILES = [
  'index.html',
  'forest-ranking.js',
  'forest-projected-fixtures.js',
  'style.css',
  'dashboard.css',
  'chapter2.css',
  'forest.css',
  'script.js',
];

// Original asset directories required by the site (copied recursively).
// `admin` is included so /admin/ serves the admin portal (index.html + css + js).
const SPA_DIRS = [
  'assets',
  'admin',
];

function copyRecursive(src, dest) {
  const stat = fs.statSync(src);
  if (stat.isDirectory()) {
    if (!fs.existsSync(dest)) fs.mkdirSync(dest, { recursive: true });
    fs.readdirSync(src).forEach(child => copyRecursive(path.join(src, child), path.join(dest, child)));
  } else {
    const destDir = path.dirname(dest);
    if (!fs.existsSync(destDir)) fs.mkdirSync(destDir, { recursive: true });
    fs.copyFileSync(src, dest);
  }
}

function fail(message) {
  console.error(`[error] ${message}`);
  process.exit(1);
}

function readAppConfig() {
  const appEnv = process.env.APP_ENV;
  if (appEnv !== 'test' && appEnv !== 'production') {
    fail('APP_ENV must be exactly "test" or "production"');
  }

  const isTest = appEnv === 'test';
  const url = isTest ? process.env.TEST_SUPABASE_URL : process.env.SUPABASE_URL;
  const publishableKey = isTest
    ? process.env.TEST_SUPABASE_PUBLISHABLE_KEY
    : process.env.SUPABASE_PUBLISHABLE_KEY;

  if (!url || !/^https:\/\//i.test(url)) {
    fail(`${isTest ? 'TEST_SUPABASE_URL' : 'SUPABASE_URL'} must be a non-empty https URL`);
  }
  if (!publishableKey) {
    fail(`${isTest ? 'TEST_SUPABASE_PUBLISHABLE_KEY' : 'SUPABASE_PUBLISHABLE_KEY'} is required`);
  }
  if (/^sb_secret_/i.test(publishableKey)) {
    fail('Publishable key must not be a secret key');
  }
  if (/^eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(publishableKey)) {
    fail('Publishable key must not be a JWT service role key');
  }

  return { appEnv, url, publishableKey };
}

function writeGeneratedConfig(config) {
  const payload = JSON.stringify(config).replace(/</g, '\\u003c');
  const contents = `window.TLF_SUPABASE_CONFIG = Object.freeze(${payload});\n`;
  fs.writeFileSync(path.join(PUBLIC_DIR, 'supabase-config.js'), contents);
  console.log('[write] supabase-config.js');
}

function main() {
  const config = readAppConfig();

  console.log('=== THE LAST OF FPL — Static Assembly (original SPA) ===');
  console.log(`Root:   ${ROOT}`);
  console.log(`Output: ${PUBLIC_DIR}`);

  if (fs.existsSync(PUBLIC_DIR)) {
    fs.rmSync(PUBLIC_DIR, { recursive: true, force: true });
  }
  fs.mkdirSync(PUBLIC_DIR, { recursive: true });

  let success = true;

  for (const rel of SPA_FILES) {
    const srcPath = path.join(ROOT, rel);
    if (!fs.existsSync(srcPath)) {
      console.error(`[error] Missing site file: ${rel}`);
      success = false;
      continue;
    }
    copyRecursive(srcPath, path.join(PUBLIC_DIR, rel));
    console.log(`[write] ${rel}`);
  }

  for (const rel of SPA_DIRS) {
    const srcPath = path.join(ROOT, rel);
    if (!fs.existsSync(srcPath)) {
      console.error(`[error] Missing asset directory: ${rel}`);
      success = false;
      continue;
    }
    copyRecursive(srcPath, path.join(PUBLIC_DIR, rel));
    console.log(`[write] ${rel}/`);
  }

  if (!success) {
    console.error('\n❌ Assembly completed with errors');
    process.exit(1);
  }

  writeGeneratedConfig(config);

  console.log('\n✅ Assembly complete');
  process.exit(0);
}

main();