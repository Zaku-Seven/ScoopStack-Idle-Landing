#!/usr/bin/env node
/**
 * E2E: Phase 0–4d against a real Supabase (local or remote).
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

  console.log('=== Scoop Stack Supabase E2E (Phase 0–4) ===\n');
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

  // Slice 4a — seasons
  const { data: season, error: seasonErr } = await bob.sb.rpc('get_active_season');
  assert(!seasonErr, seasonErr?.message);
  assert(season && season.id, 'active Scoop Cup season exists');
  assert(season.name === 'Scoop Cup', `season name ${season.name}`);

  // Credit season cones via sync_score weekly delta
  await bob.sb.rpc('sync_score', { p_cones: 1200, p_stars: 5, p_weekly_delta: 300 });
  await alice.sb.rpc('sync_score', { p_cones: 500, p_stars: 2, p_weekly_delta: 100 });
  await cara.sb.rpc('sync_score', { p_cones: 800, p_stars: 1, p_weekly_delta: 200 });

  const { data: seasonBoard, error: sbErr } = await bob.sb.rpc('get_season_leaderboard', {
    p_limit: 100,
    p_season_id: null,
  });
  assert(!sbErr, sbErr?.message);
  const seasonByName = Object.fromEntries((seasonBoard || []).map((r) => [r.parlor_name, r]));
  assert(seasonByName['Bob Scoops'], 'Bob on season board');
  assert(Number(seasonByName['Bob Scoops'].cones) >= 300, 'Bob season cones credited');
  assert(
    seasonByName['Bob Scoops'].rank < seasonByName['Cara Cone'].rank,
    'Bob season-ranks above Cara'
  );
  pass('Phase 4a: active season + season leaderboard');

  // Slice 4b — clans
  const { data: clan, error: clanErr } = await bob.sb.rpc('create_clan', {
    p_name: 'Minty Mafia',
    p_tag: 'MINT',
  });
  assert(!clanErr, `create_clan: ${clanErr?.message}`);
  assert(clan && clan.invite_code, 'clan has invite code');
  assert(clan.my_role === 'owner', 'creator is owner');
  assert(clan.member_count === 1, 'one member');

  const { data: joined, error: joinErr } = await alice.sb.rpc('join_clan', {
    p_invite_code: clan.invite_code,
  });
  assert(!joinErr, `join_clan: ${joinErr?.message}`);
  assert(joined && joined.member_count === 2, 'two members after join');
  assert(joined.my_role === 'member', 'alice is member');
  pass('Phase 4b: create + join clan');

  // Double join blocked
  const { error: doubleJoin } = await cara.sb.rpc('create_clan', {
    p_name: 'Other Clan',
    p_tag: 'OTH',
  });
  assert(!doubleJoin, doubleJoin?.message);
  const { error: bobSecondClan } = await bob.sb.rpc('join_clan', {
    p_invite_code: (await cara.sb.rpc('get_my_clan')).data.invite_code,
  });
  assert(bobSecondClan, 'bob cannot join second clan');
  pass('Phase 4b: one-clan-per-player enforced');

  // Slice 4c — clan board
  const { data: clanBoard, error: cbErr } = await bob.sb.rpc('get_clan_leaderboard', {
    p_limit: 100,
  });
  assert(!cbErr, cbErr?.message);
  assert(clanBoard.length === 2, `clan board size ${clanBoard.length}`);
  assert(clanBoard.some((r) => r.parlor_name === 'Bob Scoops'), 'bob on clan board');
  assert(clanBoard.some((r) => r.parlor_name === 'Alice Creamery'), 'alice on clan board');
  assert(!clanBoard.some((r) => r.parlor_name === 'Cara Cone'), 'cara not on bob clan board');
  pass('Phase 4c: clan season board');

  // Kick (owner only)
  const { error: aliceKickFail } = await alice.sb.rpc('kick_clan_member', {
    p_user_id: bob.user.id,
  });
  assert(aliceKickFail, 'member cannot kick');
  const { data: afterKick, error: kickErr } = await bob.sb.rpc('kick_clan_member', {
    p_user_id: alice.user.id,
  });
  assert(!kickErr, `kick: ${kickErr?.message}`);
  assert(afterKick && afterKick.member_count === 1, 'alice kicked');
  const { data: aliceClanAfterKick } = await alice.sb.rpc('get_my_clan');
  assert(!aliceClanAfterKick, 'alice no longer in clan');
  pass('Phase 4d: owner can kick member');

  // Leave (cara joins bob then leaves)
  const { data: caraJoin } = await cara.sb.rpc('get_my_clan');
  // cara may already own Other Clan from earlier — leave first if needed
  if (caraJoin) {
    await cara.sb.rpc('leave_clan');
  }
  const { data: bobClan } = await bob.sb.rpc('get_my_clan');
  const { error: caraJoinErr } = await cara.sb.rpc('join_clan', {
    p_invite_code: bobClan.invite_code,
  });
  assert(!caraJoinErr, caraJoinErr?.message);
  const { error: leaveErr } = await cara.sb.rpc('leave_clan');
  assert(!leaveErr, leaveErr?.message);
  const { data: afterLeave } = await cara.sb.rpc('get_my_clan');
  assert(!afterLeave, 'cara left clan');
  pass('Phase 4b: leave clan');

  // Season-end rewards: insert ended season + scores, then claim
  const { execSync } = await import('node:child_process');
  const slug = `cup-classic-${Date.now()}`;
  const endedRaw = execSync(
    `docker exec supabase_db_scoopstack psql -U postgres -Atc "insert into public.seasons (name, slug, starts_at, ends_at, is_active) values ('Cup Classic', '${slug}', now() - interval '7 days', now() - interval '1 hour', false) returning id;"`,
    { encoding: 'utf8' }
  );
  const endedId = (String(endedRaw).match(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i) || [])[0];
  assert(endedId, `ended season id from: ${endedRaw}`);
  execSync(
    `docker exec supabase_db_scoopstack psql -U postgres -c "insert into public.season_scores (season_id, user_id, cones) values ('${endedId}', '${bob.user.id}', 9000), ('${endedId}', '${alice.user.id}', 1000) on conflict do nothing;"`,
    { encoding: 'utf8' }
  );

  const { data: seasonPending, error: pendErr } = await bob.sb.rpc('get_pending_season_reward');
  assert(!pendErr, pendErr?.message);
  assert(seasonPending && seasonPending.season_id === endedId, 'bob has pending reward');
  assert(Number(seasonPending.rank) === 1, `bob rank ${seasonPending.rank}`);
  assert(Number(seasonPending.reward_stars) === 5, 'rank 1 gets 5 stars');

  const { data: claimed, error: claimErr } = await bob.sb.rpc('claim_season_reward', {
    p_season_id: endedId,
  });
  assert(!claimErr, claimErr?.message);
  assert(Number(claimed.reward_stars) === 5, 'claimed stars');
  const { error: claimAgain } = await bob.sb.rpc('claim_season_reward', {
    p_season_id: endedId,
  });
  assert(claimAgain, 'double claim blocked');
  const { data: pendingAfter } = await bob.sb.rpc('get_pending_season_reward');
  // may still be another ended season, but not this one
  if (pendingAfter) assert(pendingAfter.season_id !== endedId, 'classic cup no longer pending');
  pass('Phase 4d: season-end rewards claim');

  console.log('\nAll e2e checks passed.');
  console.log(JSON.stringify({ passed: results.length, results }, null, 2));
}

main().catch((err) => {
  console.error('\nE2E FAILED:', err.message || err);
  process.exit(1);
});
