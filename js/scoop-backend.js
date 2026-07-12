/**
 * Scoop Stack — Supabase backend client (Phase 0–2)
 * Depends on: window.supabase (CDN), window.SCOOP_SUPABASE config
 */
(function (global) {
  'use strict';

  const state = {
    client: null,
    user: null,
    profile: null,
    ready: false,
    lastSyncedCones: null,
    lastWeeklyDelta: 0,
    syncTimer: null,
  };

  function cfg() {
    return global.SCOOP_SUPABASE || {};
  }

  function isConfigured() {
    const c = cfg();
    return !!(c.url && c.anonKey && c.anonKey !== 'REPLACE_WITH_ANON_KEY');
  }

  function getClient() {
    if (state.client) return state.client;
    if (!isConfigured()) return null;
    if (!global.supabase || !global.supabase.createClient) {
      console.warn('[ScoopBackend] supabase-js not loaded');
      return null;
    }
    state.client = global.supabase.createClient(cfg().url, cfg().anonKey, {
      auth: {
        persistSession: true,
        autoRefreshToken: true,
        detectSessionInUrl: true,
      },
    });
    return state.client;
  }

  async function ensureSession() {
    const sb = getClient();
    if (!sb) return null;
    const { data: sess } = await sb.auth.getSession();
    if (sess.session) {
      state.user = sess.session.user;
      return state.user;
    }
    const { data, error } = await sb.auth.signInAnonymously();
    if (error) throw error;
    state.user = data.user;
    return state.user;
  }

  async function refreshProfile() {
    const sb = getClient();
    if (!sb || !state.user) return null;
    const { data, error } = await sb
      .from('profiles')
      .select('*')
      .eq('id', state.user.id)
      .maybeSingle();
    if (error) throw error;
    state.profile = data;
    return data;
  }

  async function upsertProfile(parlorName) {
    const sb = getClient();
    await ensureSession();
    const name = String(parlorName || 'New Parlor').trim().slice(0, 22) || 'New Parlor';
    // Trigger may have created a row; update parlor name
    let profile = await refreshProfile();
    if (!profile) {
      const code = 'TMP' + Math.random().toString(36).slice(2, 8).toUpperCase();
      const { data, error } = await sb
        .from('profiles')
        .insert({ id: state.user.id, parlor_name: name, friend_code: code })
        .select()
        .single();
      if (error) throw error;
      profile = data;
    } else if (profile.parlor_name !== name) {
      const { data, error } = await sb
        .from('profiles')
        .update({ parlor_name: name })
        .eq('id', state.user.id)
        .select()
        .single();
      if (error) throw error;
      profile = data;
    }
    state.profile = profile;
    return profile;
  }

  async function syncScore({ cones, stars, weeklyDelta }) {
    const sb = getClient();
    if (!sb) return null;
    await ensureSession();
    const c = Math.max(0, Math.floor(Number(cones) || 0));
    const s = Math.max(0, Math.floor(Number(stars) || 0));
    const w = Math.max(0, Math.floor(Number(weeklyDelta) || 0));
    const { data, error } = await sb.rpc('sync_score', {
      p_cones: c,
      p_stars: s,
      p_weekly_delta: w,
    });
    if (error) throw error;
    state.lastSyncedCones = c;
    state.lastWeeklyDelta = 0;
    return data;
  }

  function queueScoreSync(getStats, opts) {
    const options = opts || {};
    const delay = options.delayMs == null ? 1500 : options.delayMs;
    if (state.syncTimer) clearTimeout(state.syncTimer);
    state.syncTimer = setTimeout(async () => {
      try {
        if (!isConfigured()) return;
        const stats = typeof getStats === 'function' ? getStats() : getStats;
        if (!stats) return;
        const cones = Math.floor(Number(stats.cones) || 0);
        if (state.lastSyncedCones != null && cones <= state.lastSyncedCones && !options.force) {
          return;
        }
        const delta =
          state.lastSyncedCones == null
            ? cones
            : Math.max(0, cones - state.lastSyncedCones);
        await syncScore({
          cones,
          stars: stats.stars || 0,
          weeklyDelta: options.force ? Math.max(delta, 0) : delta,
        });
      } catch (e) {
        console.warn('[ScoopBackend] score sync failed', e);
      }
    }, delay);
  }

  async function fetchLeaderboard(limit, metric) {
    const sb = getClient();
    if (!sb) return [];
    await ensureSession();
    const { data, error } = await sb.rpc('get_leaderboard', {
      p_limit: limit || 100,
      p_metric: metric || 'lifetime',
    });
    if (error) throw error;
    return data || [];
  }

  async function fetchFriendsLeaderboard(limit) {
    const sb = getClient();
    if (!sb) return [];
    await ensureSession();
    const { data, error } = await sb.rpc('get_friends_leaderboard', {
      p_limit: limit || 100,
    });
    if (error) throw error;
    return data || [];
  }

  async function sendFriendRequest(friendCode) {
    const sb = getClient();
    await ensureSession();
    const { data, error } = await sb.rpc('send_friend_request', {
      p_friend_code: String(friendCode || '').trim().toUpperCase(),
    });
    if (error) throw error;
    return data;
  }

  async function respondFriendRequest(id, accept) {
    const sb = getClient();
    await ensureSession();
    const { data, error } = await sb.rpc('respond_friend_request', {
      p_id: id,
      p_accept: !!accept,
    });
    if (error) throw error;
    return data;
  }

  async function listFriends() {
    const sb = getClient();
    await ensureSession();
    const { data, error } = await sb.rpc('list_friends');
    if (error) throw error;
    return data || [];
  }

  async function init(parlorName) {
    if (!isConfigured()) {
      state.ready = false;
      return { ok: false, reason: 'not_configured' };
    }
    await ensureSession();
    if (parlorName) await upsertProfile(parlorName);
    else await refreshProfile();
    state.ready = true;
    return { ok: true, user: state.user, profile: state.profile };
  }

  global.ScoopBackend = {
    isConfigured,
    getClient,
    ensureSession,
    init,
    upsertProfile,
    refreshProfile,
    syncScore,
    queueScoreSync,
    fetchLeaderboard,
    fetchFriendsLeaderboard,
    sendFriendRequest,
    respondFriendRequest,
    listFriends,
    get state() {
      return state;
    },
  };
})(typeof window !== 'undefined' ? window : globalThis);
