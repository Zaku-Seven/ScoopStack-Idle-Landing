#!/usr/bin/env node
/**
 * E2E: Phase 0–3 against a real Supabase (local or remote).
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

  console.log('=== Scoop Stack Supabase E2E (Phase 0–3) ===\n');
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
  const byName = Object.fromEntries(board.map((r) => [r.parlor_name, r]));
  assert(byName['Bob Scoops'], 'Bob on board');
  assert(byName['Cara Cone'], 'Cara on board');
  assert(byName['Alice Creamery'], 'Alice on board');
  assert(byName['Bob Scoops'].rank < byName['Cara Cone'].rank, 'Bob ranks above Cara');
  assert(byName['Cara Cone'].rank < byName['Alice Creamery'].rank, 'Cara ranks above Alice');
  assert(byName['Bob Scoops'].is_me === true, 'Bob should see is_me on own row');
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

  // Slice 3 — cloud save
  const older = new Date(Date.now() - 60 * 60 * 1000).toISOString();
  const newer = new Date().toISOString();
  const blobA = {
    parlor: 'Alice Creamery',
    coins: 42,
    stars: 2,
    lastSeen: Date.parse(older),
    stats: { cones: 500 },
    onboarded: true,
  };
  const { data: pushed, error: pushErr } = await alice.sb.rpc('push_save', {
    p_blob: blobA,
    p_last_seen: older,
    p_schema_ver: 1,
    p_force: false,
  });
  assert(!pushErr, `push_save: ${pushErr?.message}`);
  assert(pushed && pushed.user_id === alice.user.id, 'push returns row');
  assert(Number(pushed.save_blob.coins) === 42, 'blob coins stored');

  const { data: pulled, error: pullErr } = await alice.sb.rpc('pull_save');
  assert(!pullErr, `pull_save: ${pullErr?.message}`);
  assert(pulled && pulled.save_blob.parlor === 'Alice Creamery', 'pull returns parlor');
  pass('Phase 3: push_save + pull_save');

  // Older write without force must NOT clobber newer save
  const blobStale = { ...blobA, coins: 1, parlor: 'Stale' };
  const { data: stalePush, error: staleErr } = await alice.sb.rpc('push_save', {
    p_blob: blobStale,
    p_last_seen: new Date(Date.now() - 120 * 60 * 1000).toISOString(),
    p_schema_ver: 1,
    p_force: false,
  });
  assert(!staleErr, staleErr?.message);
  assert(Number(stalePush.save_blob.coins) === 42, 'stale push rejected without force');
  pass('Phase 3: newest-wins rejects older last_seen');

  // Newer write wins
  const blobB = { ...blobA, coins: 99, parlor: 'Alice Mobile', lastSeen: Date.parse(newer) };
  const { data: newerPush, error: newerErr } = await alice.sb.rpc('push_save', {
    p_blob: blobB,
    p_last_seen: newer,
    p_schema_ver: 1,
    p_force: false,
  });
  assert(!newerErr, newerErr?.message);
  assert(Number(newerPush.save_blob.coins) === 99, 'newer push overwrites');
  assert(newerPush.save_blob.parlor === 'Alice Mobile', 'newer parlor name');
  pass('Phase 3: newer last_seen overwrites');

  // Force overwrite
  const blobForce = { ...blobA, coins: 7, parlor: 'Forced' };
  const { data: forced, error: forceErr } = await alice.sb.rpc('push_save', {
    p_blob: blobForce,
    p_last_seen: older,
    p_schema_ver: 1,
    p_force: true,
  });
  assert(!forceErr, forceErr?.message);
  assert(Number(forced.save_blob.coins) === 7, 'force overwrites');
  pass('Phase 3: p_force backup overwrites');

  // Isolation: Bob cannot read Alice save via pull (own pull empty or own only)
  const { data: bobPull, error: bobPullErr } = await bob.sb.rpc('pull_save');
  assert(!bobPullErr, bobPullErr?.message);
  assert(!bobPull || !bobPull.user_id || bobPull.user_id === bob.user.id, 'bob only sees own save');
  if (bobPull && bobPull.user_id) {
    assert(bobPull.user_id !== alice.user.id, 'bob must not see alice save');
  }
  pass('Phase 3: saves are per-user isolated');

  console.log('\nAll e2e checks passed.');
  console.log(JSON.stringify({ passed: results.length, results }, null, 2));
}

main().catch((err) => {
  console.error('\nE2E FAILED:', err.message || err);
  process.exit(1);
});
