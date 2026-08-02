# AGENTS.md

## Cursor Cloud specific instructions

Scoop Stack is a static idle game (`play.html`) + landing page (`index.html`), with an
optional **Supabase** backend for live leaderboards and friends.

### Running the game (always)

```
python3 -m http.server 8000
```

Open http://localhost:8000/play.html. Gameplay and offline earnings work fully offline via
`localStorage` even when Supabase is not configured.

### Supabase backend (Phases 0–4)

Local stack (requires Docker + Supabase CLI):

```
# CLI lives at ~/.local/share/supabase after install from GitHub release tarball
export PATH="$HOME/.local/share/supabase:$PATH"
supabase start
npm install
npm run write-config   # writes js/config.js from `supabase status`
npm run test:e2e       # real API e2e through Phase 4
```

- Migrations: `supabase/migrations/`
- Client: `js/scoop-backend.js` (loaded by `play.html`)
- Config: `js/config.js` holds the **hosted** Supabase URL + publishable key for
  GitHub Pages. Local Docker overrides via `js/config.local.js` (`npm run write-config`).
- Hosted project bootstrap: see `supabase/HOSTED.md` (run `hosted-bootstrap.sql`, enable
  Anonymous auth).
- Anonymous auth must stay enabled (see `supabase/config.toml`)
- Cloud save: Settings → **Backup to cloud** / **Restore from cloud**. On boot, a newer
  cloud `last_seen` restores before offline earnings are calculated (newest wins).
- Leaderboard / social: one top-bar **Social** (medal) hub with tabs
  **Board | Friends | Season | Clan** (keeps mobile header compact for ads)
- Scoop Clan: Social → Clan → create/join by invite code (max 20, one clan each)
- Clan **Kick** (owner only) is on member rows in Social → Clan
- Active season seed: **Scoop Cup** (credits via `sync_score` weekly delta → `season_scores`)
- Season-end rewards: after a season’s `ends_at`, players with `season_scores` get a claim
  modal (`get_pending_season_reward` / `claim_season_reward`). Rank tiers grant stars + coins
  applied to local `G` on claim. `get_active_season` stays read-only; call
  `finalize_ended_seasons` (or the claim/pending RPCs) to flip expired seasons inactive.
- Battery: the canvas loop **pauses while the tab is hidden** (also suspends WebAudio). Idle
  frames throttle (~8–12fps); animated backdrops are cached and refreshed slowly. Settings
  has an optional **Battery saver** toggle (lower FPS, simpler motion, capped DPR).

If Supabase is down/unconfigured, the leaderboard falls back to local ghost rivals and
Friends/Clan explain that a backend is required.

### Shop ad-wall

Every **100th** shop upgrade level is free after a rewarded ad (`G.stats.shopLevelsBought`,
`SHOP_AD_WALL_EVERY`). Paid bulk buys stop just before the free slot so it is never skipped.
`watchRewardedAd()` is a simulated placeholder — swap for a real ad SDK later.

### Name filter

Parlor and clan names go through `js/name-filter.js` (client) and matching SQL
(`is_clean_display_name`) on write. Existing blocked names: run
`select public.scrub_unclean_parlor_names();` once on hosted Supabase (see `HOSTED.md`).
Affected players are prompted to rename on next launch.

### Gotchas

- `play.html` references `manifest.webmanifest` and `icons/apple-touch-icon.png`, which do
  **not** exist in the repo (expected 404s; PWA only).
- Score sync is throttled and monotonic (`GREATEST`); do not write on every scoop tap.
- Friend discovery is by **friend code**, not name search.
- `weekly_cones` is seeded for future seasons/comps; Global board uses lifetime cones for now.

### Lint / test / build

- Lint/build: none for the static game.
- Backend e2e: `npm run test:e2e` against a running Supabase.
