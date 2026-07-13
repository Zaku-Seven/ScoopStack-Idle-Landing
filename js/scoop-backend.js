/**
 * Scoop Stack — Supabase backend client (Phase 0–4)
 * Depends on: window.supabase (CDN), window.SCOOP_SUPABASE config
 */
(function (global) {
  'use strict';

  const SAVE_SCHEMA_VER = 1;

  const state = {
    client: null,
    user: null,
    profile: null,
    ready: false,
    lastSyncedCones: null,
    lastWeeklyDelta: 0,
    syncTimer: null,
    saveTimer: null,
    cloudSave: null,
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
    let name = String(parlorName || 'New Parlor').trim().slice(0, 22) || 'New Parlor';
    if (global.ScoopNameFilter) {
      const check = ScoopNameFilter.validate(name, { max: 22, label: 'parlor name' });
      if (!check.ok) {
        const err = new Error(check.message || 'Please pick a friendlier parlor name.');
        err.code = 'unclean_name';
        throw err;
      }
      name = check.name;
    }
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

  async function getActiveSeason() {
    const sb = getClient();
    if (!sb) return null;
    await ensureSession();
    const { data, error } = await sb.rpc('get_active_season');
    if (error) throw error;
    if (!data || !data.id) return null;
    return data;
  }

  async function fetchSeasonLeaderboard(limit) {
    const sb = getClient();
    if (!sb) return [];
    await ensureSession();
    const { data, error } = await sb.rpc('get_season_leaderboard', {
      p_limit: limit || 100,
      p_season_id: null,
    });
    if (error) throw error;
    return data || [];
  }

  async function fetchClanLeaderboard(limit) {
    const sb = getClient();
    if (!sb) return [];
    await ensureSession();
    const { data, error } = await sb.rpc('get_clan_leaderboard', {
      p_limit: limit || 100,
    });
    if (error) throw error;
    return data || [];
  }

  async function getMyClan() {
    const sb = getClient();
    if (!sb) return null;
    await ensureSession();
    const { data, error } = await sb.rpc('get_my_clan');
    if (error) throw error;
    return data || null;
  }

  async function createClan(name, tag) {
    const sb = getClient();
    await ensureSession();
    let cleanName = String(name || '').trim();
    if (global.ScoopNameFilter) {
      const check = ScoopNameFilter.validate(cleanName, { max: 18, label: 'clan name' });
      if (!check.ok) {
        const err = new Error(check.message || 'Please pick a friendlier clan name.');
        err.code = 'unclean_name';
        throw err;
      }
      cleanName = check.name;
      if (tag && !ScoopNameFilter.isClean(tag)) {
        const err = new Error('Please pick a friendlier clan tag.');
        err.code = 'unclean_name';
        throw err;
      }
    }
    const { data, error } = await sb.rpc('create_clan', {
      p_name: cleanName,
      p_tag: tag ? String(tag).trim().toUpperCase() : null,
    });
    if (error) throw error;
    return data;
  }

  async function joinClan(code) {
    const sb = getClient();
    await ensureSession();
    const { data, error } = await sb.rpc('join_clan', {
      p_invite_code: String(code || '').trim().toUpperCase(),
    });
    if (error) throw error;
    return data;
  }

  async function leaveClan() {
    const sb = getClient();
    await ensureSession();
    const { data, error } = await sb.rpc('leave_clan');
    if (error) throw error;
    return data;
  }

  async function kickClanMember(userId) {
    const sb = getClient();
    await ensureSession();
    const { data, error } = await sb.rpc('kick_clan_member', {
      p_user_id: userId,
    });
    if (error) throw error;
    return data;
  }

  async function getPendingSeasonReward() {
    const sb = getClient();
    if (!sb) return null;
    await ensureSession();
    const { data, error } = await sb.rpc('get_pending_season_reward');
    if (error) throw error;
    return data || null;
  }

  async function claimSeasonReward(seasonId) {
    const sb = getClient();
    await ensureSession();
    const { data, error } = await sb.rpc('claim_season_reward', {
      p_season_id: seasonId,
    });
    if (error) throw error;
    return data;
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

  async function pushSave(saveBlob, lastSeenMs, opts) {
    const sb = getClient();
    if (!sb) return null;
    await ensureSession();
    const options = opts || {};
    const blob = saveBlob && typeof saveBlob === 'object' ? saveBlob : null;
    if (!blob) throw new Error('invalid save blob');
    const iso = new Date(lastSeenMs || Date.now()).toISOString();
    const { data, error } = await sb.rpc('push_save', {
      p_blob: blob,
      p_last_seen: iso,
      p_schema_ver: options.schemaVer || SAVE_SCHEMA_VER,
      p_force: !!options.force,
    });
    if (error) throw error;
    state.cloudSave = data;
    return data;
  }

  async function pullSave() {
    const sb = getClient();
    if (!sb) return null;
    await ensureSession();
    const { data, error } = await sb.rpc('pull_save');
    if (error) throw error;
    // PostgREST may return null or empty object when no row
    if (!data || !data.user_id) {
      state.cloudSave = null;
      return null;
    }
    state.cloudSave = data;
    return data;
  }

  function queueSavePush(getSave, opts) {
    const options = opts || {};
    const delay = options.delayMs == null ? 4000 : options.delayMs;
    if (state.saveTimer) clearTimeout(state.saveTimer);
    state.saveTimer = setTimeout(async () => {
      try {
        if (!isConfigured()) return;
        const payload = typeof getSave === 'function' ? getSave() : getSave;
        if (!payload || !payload.blob) return;
        await pushSave(payload.blob, payload.lastSeen, {
          force: !!options.force,
          schemaVer: payload.schemaVer || SAVE_SCHEMA_VER,
        });
      } catch (e) {
        console.warn('[ScoopBackend] save push failed', e);
      }
    }, delay);
  }

  /**
   * Decide whether cloud or local should win.
   * Returns { action: 'keep_local'|'restore_cloud'|'push_local', cloud }
   */
  function compareSaves(localLastSeenMs, cloudRow) {
    if (!cloudRow || !cloudRow.save_blob) {
      return { action: 'push_local', cloud: null };
    }
    const cloudMs = new Date(cloudRow.last_seen).getTime();
    const localMs = Number(localLastSeenMs) || 0;
    if (!localMs || cloudMs > localMs + 1500) {
      return { action: 'restore_cloud', cloud: cloudRow };
    }
    if (localMs > cloudMs + 1500) {
      return { action: 'push_local', cloud: cloudRow };
    }
    return { action: 'keep_local', cloud: cloudRow };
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
    SAVE_SCHEMA_VER,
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
    getActiveSeason,
    fetchSeasonLeaderboard,
    fetchClanLeaderboard,
    getMyClan,
    createClan,
    joinClan,
    leaveClan,
    kickClanMember,
    getPendingSeasonReward,
    claimSeasonReward,
    sendFriendRequest,
    respondFriendRequest,
    listFriends,
    pushSave,
    pullSave,
    queueSavePush,
    compareSaves,
    get state() {
      return state;
    },
  };
})(typeof window !== 'undefined' ? window : globalThis);
