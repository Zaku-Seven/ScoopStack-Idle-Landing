# Hosted Supabase setup

Production project used by the live site:

- URL: `https://iscltwhzfhnmkjgmcznh.supabase.co`
- Client key: publishable / anon (in `js/config.js`) — safe for the browser
- Never put `sb_secret_…` or `service_role` in the client

## One-time dashboard steps

### 1. Apply schema

1. Open [SQL Editor](https://supabase.com/dashboard/project/iscltwhzfhnmkjgmcznh/sql/new)
2. Paste the contents of `supabase/hosted-bootstrap.sql`
3. Run it (should complete without errors)

Or from a machine with the CLI logged in:

```bash
supabase link --project-ref iscltwhzfhnmkjgmcznh
supabase db push
```

### 2. Enable anonymous sign-in

Authentication → Providers → **Anonymous** → Enable  

The game signs players in anonymously for friend codes / boards / clans.

### 3. Confirm

Open https://zaku-seven.github.io/ScoopStack-Idle-Landing/play.html  
Social hub should load a live board (not “Supabase not configured”).

### 4. Name filter (age-friendly)

After the game ships the name-filter update, run the migration
`supabase/migrations/20260713050000_name_profanity_filter.sql` in the SQL Editor
(or `supabase db push`).

Then scrub any preexisting blocked parlor names once:

```sql
select public.scrub_unclean_parlor_names();
```

That renames blocked profiles to **Friendly Parlor**. Those players get a rename
prompt next time they open the game.

## Local Docker vs production

| File | Purpose |
|------|---------|
| `js/config.js` | Production (committed, used on GitHub Pages) |
| `js/config.local.js` | Local Docker only (`npm run write-config`, gitignored) |

`play.html` loads `config.local.js` only on localhost.
