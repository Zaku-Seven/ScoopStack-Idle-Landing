#!/usr/bin/env node
/**
 * E2E: Phase 0–2 against a real Supabase (local or remote).
 * Requires js/config.js (or SUPABASE_URL + SUPABASE_ANON_KEY env).
 */
import { createClient } from '@supabase/supabase-js';
import { readFileSync, existsSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

function loadConfig() {
  if (process.env.SUPABASE_URL && process.env.SUPABASE_ANON_KEY) {
    return { url: process.env.SUPABASE_URL, anonKey: process.env.SUPABASE_ANON_KEY };
  }
  const cfgPath = resolve(root, 'js/config.js');
  if (!existsSync(cfgPath)) throw new Error('js/config.js missing — run npm run write-config');
  const raw = readFileSync(cfgPath, 'utf8');
  const url = raw.match(/url:\s*['"]([^'"]+)['"]/)?.[1];
  const anonKey = raw.match(/anonKey:\s*['"]([^'"]+)['"]/)?.[1];
  if (!url || !anonKey || anonKey === 'REPLACE_WITH_ANON_KEY') {
    throw new Error('Supabase not configured in js/config.js');
  }
  return { url, anonKey };
}

function assert(cond, msg) {
  if (!cond) throw new Error(msg);
}

async function makePlayer(label, parlor, cones, stars) {
  const { url, anonKey } = loadConfig();
  const sb = createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });
  const { data: auth, error: authErr } = await sb.auth.signInAnonymously();
  assert(!authErr, `${label} auth: ${authErr?.message}`);
  assert(auth.user?.id, `${label} missing user`);

  // Wait briefly for trigger-created profile
  let profile = null;
  for (let i = 0; i < 10; i++) {
    const { data } = await sb.from('profiles').select('*').eq('id', auth.user.id).maybeSingle();
    if (data) {
      profile = data;
      break;
    }
    await new Promise((r) => setTimeout(r, 150));
  }
  assert(profile, `${label} profile not created by trigger`);

  const { data: updated, error: upErr } = await sb
    .from('profiles')
    .update({ parlor_name: parlor })
    .eq('id', auth.user.id)
    .select()
    .single();
  assert(!upErr, `${label} profile update: ${upErr?.message}`);
  profile = updated;

  const { data: score, error: scErr } = await sb.rpc('sync_score', {
    p_cones: cones,
    p_stars: stars,
    p_weekly_delta: cones,
  });
  assert(!scErr, `${label} sync_score: ${scErr?.message}`);
  assert(Number(score.cones_served) === cones, `${label} cones mismatch`);

  return { sb, user: auth.user, profile, score };
}

async function main() {
  const results = [];
  const pass = (name) => {
    results.push({ name, ok: true });
    console.log(`✓ ${name}`);
  };

  console.log('=== Scoop Stack Supabase E2E (Phase 0–2) ===\n');
  const cfg = loadConfig();
  console.log('Target:', cfg.url);

  // Slice 0 — auth + profiles
  const alice = await makePlayer('alice', 'Alice Creamery', 500, 2);
  assert(alice.profile.friend_code && alice.profile.friend_code.length === 8, 'friend code length');
  assert(alice.profile.parlor_name === 'Alice Creamery', 'parlor name');
  pass('Phase 0: anonymous auth + profile + friend_code');

  // Slice 1 — leaderboard ordering
  const bob = await makePlayer('bob', 'Bob Scoops', 1200, 5);
  const cara = await makePlayer('cara', 'Cara Cone', 800, 1);

  const { data: board, error: boardErr } = await bob.sb.rpc('get_leaderboard', {
    p_limit: 100,
    p_metric: 'lifetime',
  });
  assert(!boardErr, `leaderboard: ${boardErr?.message}`);
  assert(board.length >= 3, 'expected ≥3 on board');
  assert(board[0].parlor_name === 'Bob Scoops', `top should be Bob, got ${board[0].parlor_name}`);
  assert(board[1].parlor_name === 'Cara Cone', `second should be Cara, got ${board[1].parlor_name}`);
  assert(board[2].parlor_name === 'Alice Creamery', `third should be Alice, got ${board[2].parlor_name}`);
  assert(board[0].is_me === true, 'Bob should see is_me on own row');
  pass('Phase 1: top leaderboard order + is_me');

  // Monotonic upsert
  const { data: mono, error: monoErr } = await alice.sb.rpc('sync_score', {
    p_cones: 100,
    p_stars: 0,
    p_weekly_delta: 0,
  });
  assert(!monoErr, monoErr?.message);
  assert(Number(mono.cones_served) === 500, 'cones must not decrease');
  pass('Phase 1: monotonic score upsert (GREATEST)');

  // Slice 2 — friends
  const { error: reqErr } = await alice.sb.rpc('send_friend_request', {
    p_friend_code: bob.profile.friend_code,
  });
  assert(!reqErr, `friend request: ${reqErr?.message}`);

  const { data: bobFriends1, error: bf1Err } = await bob.sb.rpc('list_friends');
  assert(!bf1Err, bf1Err?.message);
  const pending = bobFriends1.find(
    (f) => f.status === 'pending' && f.direction === 'incoming' && f.friend_id === alice.user.id
  );
  assert(pending, 'Bob should see Alice pending request');

  const { error: accErr } = await bob.sb.rpc('respond_friend_request', {
    p_id: pending.friendship_id,
    p_accept: true,
  });
  assert(!accErr, `accept: ${accErr?.message}`);

  const { data: friendsBoard, error: fbErr } = await alice.sb.rpc('get_friends_leaderboard', {
    p_limit: 100,
  });
  assert(!fbErr, fbErr?.message);
  assert(friendsBoard.length === 2, `friends board size ${friendsBoard.length}`);
  assert(friendsBoard[0].parlor_name === 'Bob Scoops', 'friends board top is Bob');
  assert(friendsBoard.some((r) => r.parlor_name === 'Alice Creamery'), 'Alice on friends board');
  assert(!friendsBoard.some((r) => r.parlor_name === 'Cara Cone'), 'Cara not on Alice friends board');
  pass('Phase 2: friend request → accept → friends leaderboard');

  // Reverse pending auto-accept
  const { error: caraReqErr } = await cara.sb.rpc('send_friend_request', {
    p_friend_code: alice.profile.friend_code,
  });
  assert(!caraReqErr, caraReqErr?.message);
  const { data: auto, error: autoErr } = await alice.sb.rpc('send_friend_request', {
    p_friend_code: cara.profile.friend_code,
  });
  assert(!autoErr, autoErr?.message);
  assert(auto.status === 'accepted', 'reverse request should auto-accept');
  pass('Phase 2: reverse pending auto-accept');

  console.log('\nAll e2e checks passed.');
  console.log(JSON.stringify({ passed: results.length, results }, null, 2));
}

main().catch((err) => {
  console.error('\nE2E FAILED:', err.message || err);
  process.exit(1);
});
