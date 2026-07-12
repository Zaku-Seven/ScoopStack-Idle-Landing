# AGENTS.md

## Cursor Cloud specific instructions

This repo is a **static, front-end-only site** — the "Scoop Stack" idle game (`play.html`)
plus its marketing landing page (`index.html`). There is **no backend, database, package
manager, build step, or automated tests**. Game state persists client-side in `localStorage`.

### Running (development)

Serve the repo root with any static HTTP server, e.g.:

```
python3 -m http.server 8000
```

Then open http://localhost:8000/index.html (landing) or http://localhost:8000/play.html (game).
`python3` is preinstalled; there is nothing to install. Serving over HTTP (rather than opening
`file://`) is preferred so relative paths behave correctly.

### Gotchas

- `play.html` references `manifest.webmanifest` and `icons/apple-touch-icon.png`, which do **not**
  exist in the repo. These 404s are expected and only affect PWA install/icon; the game itself
  runs fine (favicon/apple-touch-icon are inlined as base64 data URIs).
- Google Fonts (CDN) is the only external dependency and is optional — the site falls back to
  system fonts if the CDN is blocked.

### Lint / test / build

None are configured (no ESLint/Prettier, no test framework, no bundler). "Deployment" is just
serving the static files (GitHub Pages, per the `.nojekyll` marker).
