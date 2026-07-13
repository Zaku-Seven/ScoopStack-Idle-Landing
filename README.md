# Scoop Stack

Idle ice cream game (`play.html`) + landing page (`index.html`).

Live site: https://zaku-seven.github.io/ScoopStack-Idle-Landing/

## Play locally

```bash
python3 -m http.server 8000
# open http://localhost:8000/play.html
```

## Supabase backend (leaderboard + friends)

```bash
# Docker required. Install Supabase CLI, then:
supabase start
npm install
npm run write-config
npm run test:e2e
```

See `AGENTS.md` for Cloud Agent notes and `supabase/migrations/` for schema.

Hosted Supabase (live site): see **[supabase/HOSTED.md](./supabase/HOSTED.md)**.
Apply `supabase/hosted-bootstrap.sql` once and enable Anonymous sign-in.

## AdMob / app-ads.txt

See **[ADS.md](./ADS.md)**. The App Store listing must include a Developer Website whose
**host root** serves `/app-ads.txt` (GitHub project Pages paths are not enough).

