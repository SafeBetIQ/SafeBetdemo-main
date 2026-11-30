// M1B-P2B.2 / P2B.3 — runtime exact Pilot Supabase target guard.
//
// Runs under the repository's supported TypeScript test convention: a node:test (.mjs) file that
// imports the TypeScript contract module directly with an explicit `.ts` extension, executed by the
// CI regression command `npm test` (= `node --test`) on Node 24 native type stripping. This matches
// every other test in tests/*.mjs (e.g. `import ... from '../lib/financialRollup.ts'`).
//
// Coverage:
//   A. Pure validation (assertSupabaseTarget) — the full enumerated allow/deny matrix.
//   B. The environment-reading entrypoint actually used by the client modules (getSupabaseUrl),
//      which reads process.env — i.e. the real gate, not a parameterised stub.
//   C. The ACTUAL guarded initialization path: dynamically importing the real Supabase client
//      modules (lib/supabaseAdmin.ts, lib/supabase.ts), proving the guard runs at module load
//      BEFORE createClient() — a forbidden Pilot target rejects the import (no client, no
//      outbound connection); the exact Pilot target constructs a client.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { assertSupabaseTarget, getSupabaseUrl, PILOT_SUPABASE_URL } from '../lib/supabaseTarget.ts';

const PILOT = { NEXT_PUBLIC_ENV: 'pilot', NEXT_PUBLIC_SAFEBET_ENV: 'pilot' };

// Save/restore the process environment keys this suite mutates (so real-module tests are hermetic).
const ENV_KEYS = ['NEXT_PUBLIC_ENV', 'NEXT_PUBLIC_SAFEBET_ENV', 'NEXT_PUBLIC_SUPABASE_URL',
  'NEXT_PUBLIC_SUPABASE_ANON_KEY', 'SUPABASE_SERVICE_ROLE_KEY'];
function snapshotEnv() { const s = {}; for (const k of ENV_KEYS) s[k] = process.env[k]; return s; }
function restoreEnv(s) { for (const k of ENV_KEYS) { if (s[k] === undefined) delete process.env[k]; else process.env[k] = s[k]; } }
function setEnv(obj) { for (const k of ENV_KEYS) delete process.env[k]; for (const [k, v] of Object.entries(obj)) process.env[k] = v; }

// ---------------------------------------------------------------------------------------------
// A. Pure validation matrix (assertSupabaseTarget)
// ---------------------------------------------------------------------------------------------

test('A1. exact Pilot URL in Pilot => PASS (returns url)', () => {
  assert.equal(assertSupabaseTarget(PILOT_SUPABASE_URL, PILOT), PILOT_SUPABASE_URL);
});

test('A2. missing URL in Pilot => FAIL CLOSED', () => {
  assert.throws(() => assertSupabaseTarget(undefined, PILOT), /fail closed/);
  assert.throws(() => assertSupabaseTarget('', PILOT), /fail closed/);
  assert.throws(() => assertSupabaseTarget(null, PILOT), /fail closed/);
});

test('A3-6. Production / Demo / Guardian / unknown project in Pilot => FAIL CLOSED', () => {
  for (const u of [
    'https://ilibvipqbkugqkppzdmh.supabase.co',   // Production
    'https://uexdjngogzunjxkpxwll.supabase.co',   // Demo
    'https://druuskabkgyotslcgnys.supabase.co',   // Guardian
    'https://zzzzzzzzzzzzzzzzzzzz.supabase.co',    // unknown 4th project
  ]) assert.throws(() => assertSupabaseTarget(u, PILOT), /fail closed/, u);
});

test('A7-8. lookalike hostname / appended path / query / trailing slash / scheme / bare host => FAIL CLOSED', () => {
  for (const u of [
    'https://umejmtnzxbmezraercdj.supabase.co.evil.com',
    'https://umejmtnzxbmezraercdj.supabase.co.attacker.io',
    'https://umejmtnzxbmezraercdj.supabase.co/rest/v1',
    'https://umejmtnzxbmezraercdj.supabase.co?x=1',
    'https://umejmtnzxbmezraercdj.supabase.co/',
    'http://umejmtnzxbmezraercdj.supabase.co',
    'umejmtnzxbmezraercdj.supabase.co',
    ' https://umejmtnzxbmezraercdj.supabase.co',
    'https://umejmtnzxbmezraercdj.supabase.co ',
  ]) assert.throws(() => assertSupabaseTarget(u, PILOT), /fail closed/, u);
});

test('A9. conflicting Pilot environment indicators => FAIL CLOSED', () => {
  assert.throws(() => assertSupabaseTarget(PILOT_SUPABASE_URL, { NEXT_PUBLIC_ENV: 'pilot', NEXT_PUBLIC_SAFEBET_ENV: 'demo' }), /conflicting/);
  assert.throws(() => assertSupabaseTarget(PILOT_SUPABASE_URL, { NEXT_PUBLIC_ENV: 'production', NEXT_PUBLIC_SAFEBET_ENV: 'pilot' }), /conflicting/);
});

test('A10. non-Pilot behaviour unchanged (presence required, no allowlist)', () => {
  const nonPilot = { NEXT_PUBLIC_ENV: 'demo', NEXT_PUBLIC_SAFEBET_ENV: 'demo' };
  assert.equal(assertSupabaseTarget('https://uexdjngogzunjxkpxwll.supabase.co', nonPilot), 'https://uexdjngogzunjxkpxwll.supabase.co');
  assert.equal(assertSupabaseTarget('https://anything.example.com', {}), 'https://anything.example.com');
  assert.throws(() => assertSupabaseTarget(undefined, nonPilot), /not configured/);
});

// ---------------------------------------------------------------------------------------------
// B. The real environment-reading entrypoint used by the client modules (getSupabaseUrl)
//    — reads process.env at call time (the actual gate), not a parameterised stub.
// ---------------------------------------------------------------------------------------------

test('B1. getSupabaseUrl(): Pilot env + exact URL => returns url', () => {
  const snap = snapshotEnv();
  try {
    setEnv({ NEXT_PUBLIC_ENV: 'pilot', NEXT_PUBLIC_SAFEBET_ENV: 'pilot', NEXT_PUBLIC_SUPABASE_URL: PILOT_SUPABASE_URL });
    assert.equal(getSupabaseUrl(), PILOT_SUPABASE_URL);
  } finally { restoreEnv(snap); }
});

test('B2. getSupabaseUrl(): Pilot env + forbidden/other/missing URL => FAIL CLOSED (no silent fallback)', () => {
  const snap = snapshotEnv();
  try {
    for (const u of ['https://uexdjngogzunjxkpxwll.supabase.co', 'https://zzzzzzzzzzzzzzzzzzzz.supabase.co', 'https://umejmtnzxbmezraercdj.supabase.co/']) {
      setEnv({ NEXT_PUBLIC_ENV: 'pilot', NEXT_PUBLIC_SUPABASE_URL: u });
      assert.throws(() => getSupabaseUrl(), /fail closed/, u);
    }
    // Missing Pilot URL cannot silently fall back to a non-Pilot configuration.
    setEnv({ NEXT_PUBLIC_ENV: 'pilot' });
    assert.throws(() => getSupabaseUrl(), /fail closed/);
  } finally { restoreEnv(snap); }
});

test('B3. getSupabaseUrl(): conflicting indicators in env => FAIL CLOSED', () => {
  const snap = snapshotEnv();
  try {
    setEnv({ NEXT_PUBLIC_ENV: 'pilot', NEXT_PUBLIC_SAFEBET_ENV: 'demo', NEXT_PUBLIC_SUPABASE_URL: PILOT_SUPABASE_URL });
    assert.throws(() => getSupabaseUrl(), /conflicting/);
  } finally { restoreEnv(snap); }
});

// ---------------------------------------------------------------------------------------------
// C. The ACTUAL guarded module-initialization path (real Supabase client modules).
//    Each real module is imported exactly once (ESM evaluates once); a throw during evaluation
//    proves the guard ran at module load, BEFORE createClient() / any outbound connection.
// ---------------------------------------------------------------------------------------------

test('C1. lib/supabaseAdmin.ts under Pilot + FORBIDDEN target => module load FAILS CLOSED before client construction', async () => {
  const snap = snapshotEnv();
  try {
    setEnv({
      NEXT_PUBLIC_ENV: 'pilot',
      NEXT_PUBLIC_SUPABASE_URL: 'https://uexdjngogzunjxkpxwll.supabase.co', // Demo — forbidden in Pilot
      SUPABASE_SERVICE_ROLE_KEY: 'unused', // guard throws before the client reads it
    });
    await assert.rejects(() => import('../lib/supabaseAdmin.ts'), /fail closed/);
  } finally { restoreEnv(snap); }
});

test('C2. lib/supabase.ts under Pilot + EXACT target => module loads and constructs the client', async () => {
  const snap = snapshotEnv();
  try {
    setEnv({
      NEXT_PUBLIC_ENV: 'pilot',
      NEXT_PUBLIC_SAFEBET_ENV: 'pilot',
      NEXT_PUBLIC_SUPABASE_URL: PILOT_SUPABASE_URL,
      NEXT_PUBLIC_SUPABASE_ANON_KEY: 'unused', // non-secret placeholder (public anon slot)
    });
    const mod = await import('../lib/supabase.ts');
    assert.ok(mod.supabase, 'supabase client should be constructed for the exact Pilot target');
    assert.equal(typeof mod.isRegulator, 'function');
  } finally { restoreEnv(snap); }
});
