# AdMob / app-ads.txt verification

## Why AdMob failed

App Store listing for **ScoopStack Ice Cream Idle** (`id6784506832`) currently has
**no Developer Website** (`sellerUrl` is empty). AdMob will not crawl `app-ads.txt`
until that URL is set.

## What this repo contains

- `app-ads.txt` at the site root (published via GitHub Pages after merge):
  `https://zaku-seven.github.io/ScoopStack-Idle-Landing/app-ads.txt`

## Critical crawl rule

AdMob looks for `app-ads.txt` at the **host root**, not under a path.

| Developer Website in App Store | URL AdMob crawls |
|---|---|
| `https://zaku-seven.github.io/ScoopStack-Idle-Landing` | `https://zaku-seven.github.io/app-ads.txt` ❌ (project path ignored) |
| `https://zaku-seven.github.io` | `https://zaku-seven.github.io/app-ads.txt` ✅ |
| `https://yourdomain.com` | `https://yourdomain.com/app-ads.txt` ✅ |

So either:

1. **Custom domain (best)** — point e.g. `scoopstack.app` at this Pages site, put
   `app-ads.txt` at that domain’s root, set App Store Developer Website to that domain, or
2. **User GitHub Pages** — publish `app-ads.txt` at
   `https://zaku-seven.github.io/app-ads.txt` (a `Zaku-Seven.github.io` repo), and set
   App Store Developer Website to `https://zaku-seven.github.io`.

## App Store Connect steps

1. App Store Connect → app → **App Information** (or Marketing) → set **Marketing URL** /
   Developer Website to the domain that hosts `/app-ads.txt` at the root.
2. Confirm the public App Store page shows **Developer Website** at the bottom.
3. In AdMob → Apps → app-ads.txt → crawl / verify (can take up to 24h).

## Why testers see “test” ads

That is separate from app-ads.txt. Common causes:

- App is using Google **sample / test ad unit IDs** (`ca-app-pub-3940256099942544/...`)
- Devices are registered as **test devices** in AdMob / GADRequestConfiguration
- Build is **Debug** with test mode enabled
- Account / app not fully approved yet → limited or test inventory

For real ads in production: use your real ad unit IDs, remove test device IDs from
release builds, and ship a Release configuration to TestFlight/App Store.
