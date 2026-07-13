-- Scoop Stack — apply all migrations to hosted Supabase
-- Paste into: Dashboard → SQL Editor → New query → Run
-- Then: Authentication → Providers → Anonymous → Enable


-- ========== 20260712180000_phase0_profiles.sql ==========

-- Phase 0: profiles + friend codes
create extension if not exists pgcrypto;

create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  parlor_name text not null
    check (char_length(trim(parlor_name)) between 1 and 22),
  friend_code text not null unique,
  display_name text,
  avatar_id text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index profiles_friend_code_idx on public.profiles (friend_code);
create index profiles_parlor_name_idx on public.profiles (lower(parlor_name));

create or replace function public.generate_friend_code()
returns text
language plpgsql
as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  code text;
  i int;
begin
  loop
    code := '';
    for i in 1..8 loop
      code := code || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
    end loop;
    exit when not exists (select 1 from public.profiles p where p.friend_code = code);
  end loop;
  return code;
end;
$$;

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger profiles_set_updated_at
before update on public.profiles
for each row execute function public.set_updated_at();

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, parlor_name, friend_code)
  values (
    new.id,
    coalesce(nullif(trim(new.raw_user_meta_data ->> 'parlor_name'), ''), 'New Parlor'),
    public.generate_friend_code()
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

alter table public.profiles enable row level security;

create policy "profiles_select_all"
  on public.profiles for select
  to authenticated, anon
  using (true);

create policy "profiles_insert_own"
  on public.profiles for insert
  to authenticated
  with check (auth.uid() = id);

create policy "profiles_update_own"
  on public.profiles for update
  to authenticated
  using (auth.uid() = id)
  with check (auth.uid() = id);

grant select on public.profiles to anon, authenticated;
grant insert, update on public.profiles to authenticated;


-- ========== 20260712180100_phase1_scores_leaderboard.sql ==========

-- Phase 1: scores + top 100 leaderboard + seasonal counter foundation
create table public.scores (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  cones_served bigint not null default 0 check (cones_served >= 0),
  weekly_cones bigint not null default 0 check (weekly_cones >= 0),
  stars int not null default 0 check (stars >= 0),
  week_start date not null default (date_trunc('week', now() at time zone 'utc'))::date,
  updated_at timestamptz not null default now()
);

create index scores_cones_desc_idx on public.scores (cones_served desc);
create index scores_weekly_cones_desc_idx on public.scores (weekly_cones desc);

create trigger scores_set_updated_at
before update on public.scores
for each row execute function public.set_updated_at();

alter table public.scores enable row level security;

create policy "scores_select_all"
  on public.scores for select
  to authenticated, anon
  using (true);

create policy "scores_insert_own"
  on public.scores for insert
  to authenticated
  with check (auth.uid() = user_id);

create policy "scores_update_own"
  on public.scores for update
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

grant select on public.scores to anon, authenticated;
grant insert, update on public.scores to authenticated;

-- Monotonic upsert: lifetime cones only grow; weekly resets on UTC week boundary
create or replace function public.sync_score(
  p_cones bigint,
  p_stars int default 0,
  p_weekly_delta bigint default 0
)
returns public.scores
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  this_week date := (date_trunc('week', now() at time zone 'utc'))::date;
  row public.scores;
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;
  if p_cones is null or p_cones < 0 then
    raise exception 'invalid cones';
  end if;
  if p_stars is null or p_stars < 0 then
    raise exception 'invalid stars';
  end if;
  if p_weekly_delta is null or p_weekly_delta < 0 then
    raise exception 'invalid weekly delta';
  end if;

  insert into public.scores as s (user_id, cones_served, weekly_cones, stars, week_start)
  values (uid, p_cones, p_weekly_delta, p_stars, this_week)
  on conflict (user_id) do update
  set
    cones_served = greatest(s.cones_served, excluded.cones_served),
    stars = greatest(s.stars, excluded.stars),
    weekly_cones = case
      when s.week_start < this_week then excluded.weekly_cones
      else s.weekly_cones + excluded.weekly_cones
    end,
    week_start = this_week,
    updated_at = now()
  returning * into row;

  return row;
end;
$$;

revoke all on function public.sync_score(bigint, int, bigint) from public;
grant execute on function public.sync_score(bigint, int, bigint) to authenticated;

create or replace function public.get_leaderboard(
  p_limit int default 100,
  p_metric text default 'lifetime'
)
returns table (
  rank bigint,
  user_id uuid,
  parlor_name text,
  friend_code text,
  cones bigint,
  stars int,
  is_me boolean
)
language sql
stable
security definer
set search_path = public
as $$
  with ranked as (
    select
      s.user_id,
      p.parlor_name,
      p.friend_code,
      case when p_metric = 'weekly' then s.weekly_cones else s.cones_served end as cones,
      s.stars,
      rank() over (
        order by
          case when p_metric = 'weekly' then s.weekly_cones else s.cones_served end desc,
          s.updated_at asc
      ) as rank
    from public.scores s
    join public.profiles p on p.id = s.user_id
    where case when p_metric = 'weekly' then s.weekly_cones else s.cones_served end > 0
  )
  select
    r.rank,
    r.user_id,
    r.parlor_name,
    r.friend_code,
    r.cones,
    r.stars,
    (r.user_id = auth.uid()) as is_me
  from ranked r
  where r.rank <= greatest(1, least(coalesce(p_limit, 100), 100))
  order by r.rank;
$$;

revoke all on function public.get_leaderboard(int, text) from public;
grant execute on function public.get_leaderboard(int, text) to anon, authenticated;


-- ========== 20260712180200_phase2_friendships.sql ==========

-- Phase 2: friendships + friends leaderboard
create table public.friendships (
  id uuid primary key default gen_random_uuid(),
  requester_id uuid not null references public.profiles (id) on delete cascade,
  addressee_id uuid not null references public.profiles (id) on delete cascade,
  status text not null check (status in ('pending', 'accepted', 'blocked', 'declined')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (requester_id <> addressee_id),
  unique (requester_id, addressee_id)
);

create index friendships_requester_idx on public.friendships (requester_id, status);
create index friendships_addressee_idx on public.friendships (addressee_id, status);

create trigger friendships_set_updated_at
before update on public.friendships
for each row execute function public.set_updated_at();

alter table public.friendships enable row level security;

create policy "friendships_select_involved"
  on public.friendships for select
  to authenticated
  using (auth.uid() = requester_id or auth.uid() = addressee_id);

create policy "friendships_insert_as_requester"
  on public.friendships for insert
  to authenticated
  with check (auth.uid() = requester_id and status = 'pending');

create policy "friendships_update_involved"
  on public.friendships for update
  to authenticated
  using (auth.uid() = requester_id or auth.uid() = addressee_id)
  with check (auth.uid() = requester_id or auth.uid() = addressee_id);

create policy "friendships_delete_involved"
  on public.friendships for delete
  to authenticated
  using (auth.uid() = requester_id or auth.uid() = addressee_id);

grant select, insert, update, delete on public.friendships to authenticated;

create or replace function public.send_friend_request(p_friend_code text)
returns public.friendships
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  target uuid;
  existing public.friendships;
  row public.friendships;
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;

  select id into target
  from public.profiles
  where friend_code = upper(trim(p_friend_code));

  if target is null then
    raise exception 'friend code not found';
  end if;
  if target = uid then
    raise exception 'cannot friend yourself';
  end if;

  -- reverse pending: auto-accept
  select * into existing
  from public.friendships
  where requester_id = target and addressee_id = uid and status = 'pending';

  if found then
    update public.friendships
    set status = 'accepted', updated_at = now()
    where id = existing.id
    returning * into row;
    return row;
  end if;

  select * into existing
  from public.friendships
  where (requester_id = uid and addressee_id = target)
     or (requester_id = target and addressee_id = uid);

  if found then
    if existing.status = 'accepted' then
      raise exception 'already friends';
    elsif existing.status = 'pending' then
      return existing;
    elsif existing.status = 'blocked' then
      raise exception 'cannot send request';
    end if;
  end if;

  insert into public.friendships (requester_id, addressee_id, status)
  values (uid, target, 'pending')
  returning * into row;

  return row;
end;
$$;

revoke all on function public.send_friend_request(text) from public;
grant execute on function public.send_friend_request(text) to authenticated;

create or replace function public.respond_friend_request(p_id uuid, p_accept boolean)
returns public.friendships
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  row public.friendships;
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;

  update public.friendships
  set
    status = case when p_accept then 'accepted' else 'declined' end,
    updated_at = now()
  where id = p_id
    and addressee_id = uid
    and status = 'pending'
  returning * into row;

  if row.id is null then
    raise exception 'request not found';
  end if;

  return row;
end;
$$;

revoke all on function public.respond_friend_request(uuid, boolean) from public;
grant execute on function public.respond_friend_request(uuid, boolean) to authenticated;

create or replace function public.list_friends()
returns table (
  friendship_id uuid,
  friend_id uuid,
  parlor_name text,
  friend_code text,
  cones_served bigint,
  stars int,
  status text,
  direction text
)
language sql
stable
security definer
set search_path = public
as $$
  select
    f.id as friendship_id,
    case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end as friend_id,
    p.parlor_name,
    p.friend_code,
    coalesce(s.cones_served, 0) as cones_served,
    coalesce(s.stars, 0) as stars,
    f.status,
    case when f.requester_id = auth.uid() then 'outgoing' else 'incoming' end as direction
  from public.friendships f
  join public.profiles p
    on p.id = case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end
  left join public.scores s on s.user_id = p.id
  where auth.uid() is not null
    and (f.requester_id = auth.uid() or f.addressee_id = auth.uid())
    and f.status in ('pending', 'accepted')
  order by
    case f.status when 'pending' then 0 else 1 end,
    s.cones_served desc nulls last;
$$;

revoke all on function public.list_friends() from public;
grant execute on function public.list_friends() to authenticated;

create or replace function public.get_friends_leaderboard(p_limit int default 100)
returns table (
  rank bigint,
  user_id uuid,
  parlor_name text,
  friend_code text,
  cones bigint,
  stars int,
  is_me boolean
)
language sql
stable
security definer
set search_path = public
as $$
  with my_friends as (
    select case
      when f.requester_id = auth.uid() then f.addressee_id
      else f.requester_id
    end as friend_id
    from public.friendships f
    where f.status = 'accepted'
      and (f.requester_id = auth.uid() or f.addressee_id = auth.uid())
  ),
  pool as (
    select auth.uid() as uid
    where auth.uid() is not null
    union
    select friend_id from my_friends
  ),
  ranked as (
    select
      s.user_id,
      p.parlor_name,
      p.friend_code,
      s.cones_served as cones,
      s.stars,
      rank() over (order by s.cones_served desc, s.updated_at asc) as rank
    from public.scores s
    join public.profiles p on p.id = s.user_id
    join pool on pool.uid = s.user_id
  )
  select
    r.rank,
    r.user_id,
    r.parlor_name,
    r.friend_code,
    r.cones,
    r.stars,
    (r.user_id = auth.uid()) as is_me
  from ranked r
  where r.rank <= greatest(1, least(coalesce(p_limit, 100), 100))
  order by r.rank;
$$;

revoke all on function public.get_friends_leaderboard(int) from public;
grant execute on function public.get_friends_leaderboard(int) to authenticated;


-- ========== 20260712190000_phase3_cloud_save.sql ==========

-- Phase 3: cloud save + last_seen for cross-device / offline reconciliation
create table public.player_saves (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  save_blob jsonb not null,
  last_seen timestamptz not null default now(),
  schema_ver int not null default 1 check (schema_ver >= 1),
  updated_at timestamptz not null default now(),
  check (jsonb_typeof(save_blob) = 'object')
);

create trigger player_saves_set_updated_at
before update on public.player_saves
for each row execute function public.set_updated_at();

alter table public.player_saves enable row level security;

create policy "player_saves_select_own"
  on public.player_saves for select
  to authenticated
  using (auth.uid() = user_id);

create policy "player_saves_insert_own"
  on public.player_saves for insert
  to authenticated
  with check (auth.uid() = user_id);

create policy "player_saves_update_own"
  on public.player_saves for update
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "player_saves_delete_own"
  on public.player_saves for delete
  to authenticated
  using (auth.uid() = user_id);

grant select, insert, update, delete on public.player_saves to authenticated;

-- Push save. By default only overwrites if incoming last_seen is >= stored (newest wins).
-- p_force=true always overwrites (explicit "Backup to cloud").
create or replace function public.push_save(
  p_blob jsonb,
  p_last_seen timestamptz default now(),
  p_schema_ver int default 1,
  p_force boolean default false
)
returns public.player_saves
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  row public.player_saves;
  incoming timestamptz := coalesce(p_last_seen, now());
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;
  if p_blob is null or jsonb_typeof(p_blob) <> 'object' then
    raise exception 'invalid save blob';
  end if;
  if p_schema_ver is null or p_schema_ver < 1 then
    raise exception 'invalid schema_ver';
  end if;
  -- soft size guard (~512KB encoded)
  if length(p_blob::text) > 524288 then
    raise exception 'save too large';
  end if;

  insert into public.player_saves as s (user_id, save_blob, last_seen, schema_ver)
  values (uid, p_blob, incoming, p_schema_ver)
  on conflict (user_id) do update
  set
    save_blob = case
      when p_force or excluded.last_seen >= s.last_seen then excluded.save_blob
      else s.save_blob
    end,
    last_seen = case
      when p_force or excluded.last_seen >= s.last_seen then excluded.last_seen
      else s.last_seen
    end,
    schema_ver = case
      when p_force or excluded.last_seen >= s.last_seen then excluded.schema_ver
      else s.schema_ver
    end,
    updated_at = case
      when p_force or excluded.last_seen >= s.last_seen then now()
      else s.updated_at
    end
  returning * into row;

  return row;
end;
$$;

revoke all on function public.push_save(jsonb, timestamptz, int, boolean) from public;
grant execute on function public.push_save(jsonb, timestamptz, int, boolean) to authenticated;

create or replace function public.pull_save()
returns public.player_saves
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  row public.player_saves;
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;

  select * into row
  from public.player_saves
  where user_id = uid;

  return row; -- null fields if missing
end;
$$;

revoke all on function public.pull_save() from public;
grant execute on function public.pull_save() to authenticated;


-- ========== 20260712210000_phase4a_seasons.sql ==========

-- Phase 4a: seasons + season leaderboard
create table public.seasons (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  slug text not null unique,
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  is_active boolean not null default false,
  check (ends_at > starts_at)
);

create unique index seasons_one_active_idx
  on public.seasons (is_active)
  where is_active = true;

create table public.season_scores (
  season_id uuid not null references public.seasons (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  cones bigint not null default 0 check (cones >= 0),
  updated_at timestamptz not null default now(),
  primary key (season_id, user_id)
);

create index season_scores_cones_desc_idx
  on public.season_scores (season_id, cones desc);

create trigger season_scores_set_updated_at
before update on public.season_scores
for each row execute function public.set_updated_at();

alter table public.seasons enable row level security;
alter table public.season_scores enable row level security;

create policy "seasons_select_all"
  on public.seasons for select
  to authenticated, anon
  using (true);

create policy "season_scores_select_all"
  on public.season_scores for select
  to authenticated, anon
  using (true);

-- writes only via security definer RPCs
grant select on public.seasons to anon, authenticated;
grant select on public.season_scores to anon, authenticated;

create or replace function public.get_active_season()
returns public.seasons
language sql
stable
security definer
set search_path = public
as $$
  select s.*
  from public.seasons s
  where s.is_active
    and now() >= s.starts_at
    and now() < s.ends_at
  order by s.starts_at desc
  limit 1;
$$;

revoke all on function public.get_active_season() from public;
grant execute on function public.get_active_season() to anon, authenticated;

-- Extend sync_score to also credit the active season with weekly_delta (cones gained)
create or replace function public.sync_score(
  p_cones bigint,
  p_stars int default 0,
  p_weekly_delta bigint default 0
)
returns public.scores
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  this_week date := (date_trunc('week', now() at time zone 'utc'))::date;
  row public.scores;
  active_season uuid;
  delta bigint := coalesce(p_weekly_delta, 0);
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;
  if p_cones is null or p_cones < 0 then
    raise exception 'invalid cones';
  end if;
  if p_stars is null or p_stars < 0 then
    raise exception 'invalid stars';
  end if;
  if delta < 0 then
    raise exception 'invalid weekly delta';
  end if;

  insert into public.scores as s (user_id, cones_served, weekly_cones, stars, week_start)
  values (uid, p_cones, delta, p_stars, this_week)
  on conflict (user_id) do update
  set
    cones_served = greatest(s.cones_served, excluded.cones_served),
    stars = greatest(s.stars, excluded.stars),
    weekly_cones = case
      when s.week_start < this_week then excluded.weekly_cones
      else s.weekly_cones + excluded.weekly_cones
    end,
    week_start = this_week,
    updated_at = now()
  returning * into row;

  select s.id into active_season
  from public.seasons s
  where s.is_active
    and now() >= s.starts_at
    and now() < s.ends_at
  limit 1;

  if active_season is not null and delta > 0 then
    insert into public.season_scores as ss (season_id, user_id, cones)
    values (active_season, uid, delta)
    on conflict (season_id, user_id) do update
    set
      cones = ss.cones + excluded.cones,
      updated_at = now();
  end if;

  return row;
end;
$$;

create or replace function public.get_season_leaderboard(
  p_limit int default 100,
  p_season_id uuid default null
)
returns table (
  rank bigint,
  user_id uuid,
  parlor_name text,
  friend_code text,
  cones bigint,
  stars int,
  is_me boolean,
  season_id uuid,
  season_name text,
  ends_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  sid uuid;
  sname text;
  send timestamptz;
begin
  if p_season_id is null then
    select s.id, s.name, s.ends_at into sid, sname, send
    from public.seasons s
    where s.is_active and now() >= s.starts_at and now() < s.ends_at
    limit 1;
  else
    select s.id, s.name, s.ends_at into sid, sname, send
    from public.seasons s where s.id = p_season_id;
  end if;

  if sid is null then
    return;
  end if;

  return query
  with ranked as (
    select
      ss.user_id,
      p.parlor_name,
      p.friend_code,
      ss.cones,
      coalesce(sc.stars, 0) as stars,
      rank() over (order by ss.cones desc, ss.updated_at asc) as rank
    from public.season_scores ss
    join public.profiles p on p.id = ss.user_id
    left join public.scores sc on sc.user_id = ss.user_id
    where ss.season_id = sid and ss.cones > 0
  )
  select
    r.rank,
    r.user_id,
    r.parlor_name,
    r.friend_code,
    r.cones,
    r.stars,
    (r.user_id = auth.uid()) as is_me,
    sid,
    sname,
    send
  from ranked r
  where r.rank <= greatest(1, least(coalesce(p_limit, 100), 100))
  order by r.rank;
end;
$$;

revoke all on function public.get_season_leaderboard(int, uuid) from public;
grant execute on function public.get_season_leaderboard(int, uuid) to anon, authenticated;

-- Seed first Scoop Cup (30 days from migration apply)
insert into public.seasons (name, slug, starts_at, ends_at, is_active)
values (
  'Scoop Cup',
  'scoop-cup-1',
  now() - interval '1 hour',
  now() + interval '30 days',
  true
)
on conflict (slug) do nothing;


-- ========== 20260712210100_phase4b_clans.sql ==========

-- Phase 4b/c: Scoop Clans + clan season board
create table public.clans (
  id uuid primary key default gen_random_uuid(),
  name text not null
    check (char_length(trim(name)) between 2 and 18),
  tag text
    check (tag is null or tag ~ '^[A-Z0-9]{2,5}$'),
  invite_code text not null unique,
  owner_id uuid not null references public.profiles (id) on delete restrict,
  max_members int not null default 20 check (max_members between 2 and 50),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index clans_owner_idx on public.clans (owner_id);
create index clans_invite_code_idx on public.clans (invite_code);

create table public.clan_members (
  clan_id uuid not null references public.clans (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role text not null check (role in ('owner', 'member')),
  joined_at timestamptz not null default now(),
  primary key (clan_id, user_id)
);

-- one clan per player
create unique index clan_members_one_clan_idx on public.clan_members (user_id);

create index clan_members_clan_idx on public.clan_members (clan_id);

create trigger clans_set_updated_at
before update on public.clans
for each row execute function public.set_updated_at();

alter table public.clans enable row level security;
alter table public.clan_members enable row level security;

create policy "clans_select_all"
  on public.clans for select
  to authenticated, anon
  using (true);

create policy "clan_members_select_all"
  on public.clan_members for select
  to authenticated, anon
  using (true);

grant select on public.clans to anon, authenticated;
grant select on public.clan_members to anon, authenticated;

create or replace function public.generate_clan_code()
returns text
language plpgsql
as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  code text;
  i int;
begin
  loop
    code := '';
    for i in 1..6 loop
      code := code || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
    end loop;
    exit when not exists (select 1 from public.clans c where c.invite_code = code);
  end loop;
  return code;
end;
$$;

create or replace function public.create_clan(p_name text, p_tag text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  cname text := trim(p_name);
  ctag text := nullif(upper(trim(coalesce(p_tag, ''))), '');
  new_id uuid;
  code text;
begin
  if uid is null then raise exception 'not authenticated'; end if;
  if cname is null or char_length(cname) < 2 or char_length(cname) > 18 then
    raise exception 'invalid clan name';
  end if;
  if ctag is not null and ctag !~ '^[A-Z0-9]{2,5}$' then
    raise exception 'invalid tag';
  end if;
  if exists (select 1 from public.clan_members m where m.user_id = uid) then
    raise exception 'already in a clan';
  end if;

  code := public.generate_clan_code();
  insert into public.clans (name, tag, invite_code, owner_id)
  values (cname, ctag, code, uid)
  returning id into new_id;

  insert into public.clan_members (clan_id, user_id, role)
  values (new_id, uid, 'owner');

  return public.get_my_clan();
end;
$$;

create or replace function public.join_clan(p_invite_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  code text := upper(trim(p_invite_code));
  cid uuid;
  member_count int;
  max_m int;
begin
  if uid is null then raise exception 'not authenticated'; end if;
  if exists (select 1 from public.clan_members m where m.user_id = uid) then
    raise exception 'already in a clan';
  end if;

  select c.id, c.max_members into cid, max_m
  from public.clans c where c.invite_code = code;

  if cid is null then raise exception 'clan code not found'; end if;

  select count(*) into member_count from public.clan_members where clan_id = cid;
  if member_count >= max_m then raise exception 'clan is full'; end if;

  insert into public.clan_members (clan_id, user_id, role)
  values (cid, uid, 'member');

  return public.get_my_clan();
end;
$$;

create or replace function public.leave_clan()
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  mem public.clan_members;
  remaining int;
  new_owner uuid;
begin
  if uid is null then raise exception 'not authenticated'; end if;

  select * into mem from public.clan_members where user_id = uid;
  if mem.user_id is null then raise exception 'not in a clan'; end if;

  if mem.role = 'owner' then
    select count(*) into remaining
    from public.clan_members where clan_id = mem.clan_id and user_id <> uid;
    if remaining > 0 then
      -- auto-promote earliest remaining member
      select user_id into new_owner
      from public.clan_members
      where clan_id = mem.clan_id and user_id <> uid
      order by joined_at asc
      limit 1;
      update public.clan_members set role = 'owner' where clan_id = mem.clan_id and user_id = new_owner;
      update public.clans set owner_id = new_owner where id = mem.clan_id;
    else
      delete from public.clans where id = mem.clan_id;
      return true;
    end if;
  end if;

  delete from public.clan_members where clan_id = mem.clan_id and user_id = uid;
  return true;
end;
$$;

create or replace function public.get_my_clan()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  cid uuid;
  result jsonb;
  active_season uuid;
  my_season bigint := 0;
  clan_season bigint := 0;
begin
  if uid is null then
    return null;
  end if;

  select m.clan_id into cid from public.clan_members m where m.user_id = uid;
  if cid is null then
    return null;
  end if;

  select s.id into active_season
  from public.seasons s
  where s.is_active and now() >= s.starts_at and now() < s.ends_at
  limit 1;

  if active_season is not null then
    select coalesce(ss.cones, 0) into my_season
    from public.season_scores ss
    where ss.season_id = active_season and ss.user_id = uid;

    select coalesce(sum(ss.cones), 0) into clan_season
    from public.clan_members m
    left join public.season_scores ss
      on ss.user_id = m.user_id and ss.season_id = active_season
    where m.clan_id = cid;
  end if;

  select jsonb_build_object(
    'id', c.id,
    'name', c.name,
    'tag', c.tag,
    'invite_code', c.invite_code,
    'owner_id', c.owner_id,
    'max_members', c.max_members,
    'member_count', (select count(*) from public.clan_members m where m.clan_id = c.id),
    'my_role', (select m.role from public.clan_members m where m.clan_id = c.id and m.user_id = uid),
    'my_season_cones', coalesce(my_season, 0),
    'clan_season_cones', coalesce(clan_season, 0),
    'season_id', active_season,
    'members', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'user_id', m.user_id,
          'parlor_name', p.parlor_name,
          'friend_code', p.friend_code,
          'role', m.role,
          'joined_at', m.joined_at,
          'season_cones', coalesce(ss.cones, 0),
          'lifetime_cones', coalesce(sc.cones_served, 0),
          'is_me', m.user_id = uid
        )
        order by case m.role when 'owner' then 0 else 1 end, coalesce(ss.cones, 0) desc
      )
      from public.clan_members m
      join public.profiles p on p.id = m.user_id
      left join public.scores sc on sc.user_id = m.user_id
      left join public.season_scores ss
        on ss.user_id = m.user_id and ss.season_id = active_season
      where m.clan_id = c.id
    ), '[]'::jsonb)
  ) into result
  from public.clans c
  where c.id = cid;

  return result;
end;
$$;

create or replace function public.get_clan_leaderboard(p_limit int default 100)
returns table (
  rank bigint,
  user_id uuid,
  parlor_name text,
  friend_code text,
  cones bigint,
  stars int,
  is_me boolean,
  role text
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  cid uuid;
  active_season uuid;
begin
  if uid is null then
    return;
  end if;

  select m.clan_id into cid from public.clan_members m where m.user_id = uid;
  if cid is null then
    return;
  end if;

  select s.id into active_season
  from public.seasons s
  where s.is_active and now() >= s.starts_at and now() < s.ends_at
  limit 1;

  return query
  with pool as (
    select
      m.user_id,
      m.role,
      p.parlor_name,
      p.friend_code,
      case
        when active_season is null then coalesce(sc.cones_served, 0)
        else coalesce(ss.cones, 0)
      end as cones,
      coalesce(sc.stars, 0) as stars
    from public.clan_members m
    join public.profiles p on p.id = m.user_id
    left join public.scores sc on sc.user_id = m.user_id
    left join public.season_scores ss
      on ss.user_id = m.user_id and ss.season_id = active_season
    where m.clan_id = cid
  ),
  ranked as (
    select
      pool.*,
      rank() over (order by pool.cones desc, pool.parlor_name asc) as rank
    from pool
  )
  select
    r.rank,
    r.user_id,
    r.parlor_name,
    r.friend_code,
    r.cones,
    r.stars,
    (r.user_id = uid) as is_me,
    r.role
  from ranked r
  where r.rank <= greatest(1, least(coalesce(p_limit, 100), 100))
  order by r.rank;
end;
$$;

revoke all on function public.create_clan(text, text) from public;
revoke all on function public.join_clan(text) from public;
revoke all on function public.leave_clan() from public;
revoke all on function public.get_my_clan() from public;
revoke all on function public.get_clan_leaderboard(int) from public;

grant execute on function public.create_clan(text, text) to authenticated;
grant execute on function public.join_clan(text) to authenticated;
grant execute on function public.leave_clan() to authenticated;
grant execute on function public.get_my_clan() to authenticated;
grant execute on function public.get_clan_leaderboard(int) to authenticated;


-- ========== 20260712220000_kick_and_season_rewards.sql ==========

-- Clan kick (owner only) + season-end rewards
create or replace function public.kick_clan_member(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  cid uuid;
  my_role text;
  target_role text;
begin
  if uid is null then raise exception 'not authenticated'; end if;
  if p_user_id is null or p_user_id = uid then
    raise exception 'invalid target';
  end if;

  select m.clan_id, m.role into cid, my_role
  from public.clan_members m
  where m.user_id = uid;

  if cid is null then raise exception 'not in a clan'; end if;
  if my_role <> 'owner' then raise exception 'only owner can kick'; end if;

  select m.role into target_role
  from public.clan_members m
  where m.clan_id = cid and m.user_id = p_user_id;

  if target_role is null then raise exception 'member not found'; end if;
  if target_role = 'owner' then raise exception 'cannot kick owner'; end if;

  delete from public.clan_members
  where clan_id = cid and user_id = p_user_id;

  return public.get_my_clan();
end;
$$;

revoke all on function public.kick_clan_member(uuid) from public;
grant execute on function public.kick_clan_member(uuid) to authenticated;

-- Season reward claims
create table public.season_reward_claims (
  season_id uuid not null references public.seasons (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  rank int not null check (rank >= 1),
  reward_stars int not null default 0 check (reward_stars >= 0),
  reward_coins bigint not null default 0 check (reward_coins >= 0),
  claimed_at timestamptz not null default now(),
  primary key (season_id, user_id)
);

alter table public.season_reward_claims enable row level security;

create policy "season_reward_claims_select_own"
  on public.season_reward_claims for select
  to authenticated
  using (auth.uid() = user_id);

grant select on public.season_reward_claims to authenticated;

create or replace function public.finalize_ended_seasons()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  n int;
begin
  update public.seasons
  set is_active = false
  where is_active = true
    and ends_at <= now();
  get diagnostics n = row_count;
  return n;
end;
$$;

revoke all on function public.finalize_ended_seasons() from public;
grant execute on function public.finalize_ended_seasons() to authenticated, anon;

create or replace function public.season_reward_for_rank(p_rank int)
returns table (reward_stars int, reward_coins bigint)
language sql
immutable
as $$
  select
    case
      when p_rank = 1 then 5
      when p_rank <= 3 then 3
      when p_rank <= 10 then 2
      when p_rank <= 25 then 1
      else 0
    end::int,
    case
      when p_rank = 1 then 50000::bigint
      when p_rank <= 3 then 25000::bigint
      when p_rank <= 10 then 10000::bigint
      when p_rank <= 25 then 5000::bigint
      when p_rank <= 100 then 2000::bigint
      else 500::bigint
    end;
$$;

-- Pending reward for the newest ended season the player scored in and hasn't claimed
create or replace function public.get_pending_season_reward()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  sid uuid;
  sname text;
  send timestamptz;
  rnk bigint;
  stars int;
  coins bigint;
begin
  if uid is null then
    return null;
  end if;

  perform public.finalize_ended_seasons();

  select s.id, s.name, s.ends_at into sid, sname, send
  from public.seasons s
  join public.season_scores ss on ss.season_id = s.id and ss.user_id = uid
  where s.ends_at <= now()
    and not exists (
      select 1 from public.season_reward_claims c
      where c.season_id = s.id and c.user_id = uid
    )
  order by s.ends_at desc
  limit 1;

  if sid is null then
    return null;
  end if;

  select x.rank into rnk
  from (
    select
      ss.user_id,
      rank() over (order by ss.cones desc, ss.updated_at asc) as rank
    from public.season_scores ss
    where ss.season_id = sid and ss.cones > 0
  ) x
  where x.user_id = uid;

  if rnk is null then
    return null;
  end if;

  select reward_stars, reward_coins into stars, coins
  from public.season_reward_for_rank(rnk::int);

  return jsonb_build_object(
    'season_id', sid,
    'season_name', sname,
    'ends_at', send,
    'rank', rnk,
    'reward_stars', stars,
    'reward_coins', coins
  );
end;
$$;

create or replace function public.claim_season_reward(p_season_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  s public.seasons;
  rnk bigint;
  stars int;
  coins bigint;
begin
  if uid is null then raise exception 'not authenticated'; end if;
  if p_season_id is null then raise exception 'missing season'; end if;

  perform public.finalize_ended_seasons();

  select * into s from public.seasons where id = p_season_id;
  if s.id is null then raise exception 'season not found'; end if;
  if s.ends_at > now() then raise exception 'season still active'; end if;

  if exists (
    select 1 from public.season_reward_claims c
    where c.season_id = p_season_id and c.user_id = uid
  ) then
    raise exception 'already claimed';
  end if;

  select x.rank into rnk
  from (
    select
      ss.user_id,
      rank() over (order by ss.cones desc, ss.updated_at asc) as rank
    from public.season_scores ss
    where ss.season_id = p_season_id and ss.cones > 0
  ) x
  where x.user_id = uid;

  if rnk is null then raise exception 'no season score'; end if;

  select reward_stars, reward_coins into stars, coins
  from public.season_reward_for_rank(rnk::int);

  insert into public.season_reward_claims (
    season_id, user_id, rank, reward_stars, reward_coins
  ) values (p_season_id, uid, rnk::int, stars, coins);

  return jsonb_build_object(
    'season_id', p_season_id,
    'season_name', s.name,
    'rank', rnk,
    'reward_stars', stars,
    'reward_coins', coins
  );
end;
$$;

revoke all on function public.get_pending_season_reward() from public;
revoke all on function public.claim_season_reward(uuid) from public;
grant execute on function public.get_pending_season_reward() to authenticated;
grant execute on function public.claim_season_reward(uuid) to authenticated;

-- Keep get_active_season read-only (PostgREST may use read-only txs)
create or replace function public.get_active_season()
returns public.seasons
language sql
stable
security definer
set search_path = public
as $$
  select s.*
  from public.seasons s
  where s.is_active
    and now() >= s.starts_at
    and now() < s.ends_at
  order by s.starts_at desc
  limit 1;
$$;


-- ========== 20260713050000_name_profanity_filter.sql ==========
-- Age-friendly parlor / clan name filter
-- Basic blocklist + leetspeak / spacer normalization.
-- Run on hosted projects that already applied hosted-bootstrap.sql.

create or replace function public.normalize_display_name(raw text)
returns text
language plpgsql
immutable
as $$
declare
  s text := lower(coalesce(raw, ''));
  i int;
  ch text;
  out text := '';
begin
  s := regexp_replace(s, E'[\\u200B-\\u200D\\uFEFF]', '', 'g');
  for i in 1..char_length(s) loop
    ch := substr(s, i, 1);
    ch := case ch
      when '0' then 'o' when '1' then 'i' when '3' then 'e'
      when '4' then 'a' when '5' then 's' when '7' then 't'
      when '8' then 'b' when '@' then 'a' when '$' then 's'
      when '!' then 'i' when '+' then 't'
      else ch
    end;
    if ch ~ '[a-z0-9]' then
      out := out || ch;
    else
      out := out || ' ';
    end if;
  end loop;
  return trim(regexp_replace(out, '\s+', ' ', 'g'));
end;
$$;

create or replace function public.is_clean_display_name(raw text)
returns boolean
language plpgsql
immutable
as $$
declare
  blocked text[] := array[
    'asshole','assholes','bastard','bitch','bitches','bollocks','boob','boobs',
    'cocksucker','coon','cunt','cunts','dickhead','dildo','dyke',
    'faggot','faggots','fuck','fucker','fuckers','fucking','fucks','fuckface','fuckhead',
    'goddamn','jerkoff','jizz','kike','milf','motherfucker','motherfuckers',
    'nazi','nigga','nigger','niggers','nutsack','penis','prick','pussy',
    'rape','rapist','shithead','slut','sluts','twat','vagina','wank','wanker','whore','whores'
  ];
  short_whole text[] := array[
    'ass','cum','fag','sex','tit','hell','damn','cock','dick','piss','shit'
  ];
  norm text := public.normalize_display_name(raw);
  joined text;
  tok text;
  w text;
begin
  if norm is null or norm = '' then
    return false;
  end if;
  if norm !~ '[a-z]' then
    return false;
  end if;
  joined := regexp_replace(norm, '[^a-z]', '', 'g');

  foreach tok in array regexp_split_to_array(norm, '\s+') loop
    foreach w in array short_whole loop
      if tok = w then
        return false;
      end if;
    end loop;
    foreach w in array blocked loop
      if tok = w or (char_length(w) >= 4 and position(w in tok) > 0 and char_length(tok) <= char_length(w) + 3) then
        return false;
      end if;
    end loop;
  end loop;

  foreach w in array blocked loop
    if char_length(w) >= 4 and position(w in joined) > 0 then
      return false;
    end if;
  end loop;

  return true;
end;
$$;

create or replace function public.enforce_clean_parlor_name()
returns trigger
language plpgsql
as $$
begin
  if not public.is_clean_display_name(new.parlor_name) then
    raise exception 'unclean_name: please pick a friendlier parlor name'
      using errcode = 'P0001';
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_enforce_clean_name on public.profiles;
create trigger profiles_enforce_clean_name
before insert or update of parlor_name on public.profiles
for each row
execute function public.enforce_clean_parlor_name();

-- Wrap create_clan with name checks (replace body; keep signature)
create or replace function public.create_clan(p_name text, p_tag text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  cname text := trim(p_name);
  ctag text := nullif(upper(trim(coalesce(p_tag, ''))), '');
  new_id uuid;
  code text;
begin
  if uid is null then raise exception 'not authenticated'; end if;
  if cname is null or char_length(cname) < 2 or char_length(cname) > 18 then
    raise exception 'invalid clan name';
  end if;
  if not public.is_clean_display_name(cname) then
    raise exception 'unclean_name: please pick a friendlier clan name';
  end if;
  if ctag is not null and ctag !~ '^[A-Z0-9]{2,5}$' then
    raise exception 'invalid tag';
  end if;
  if ctag is not null and not public.is_clean_display_name(ctag) then
    raise exception 'unclean_name: please pick a friendlier clan tag';
  end if;
  if exists (select 1 from public.clan_members m where m.user_id = uid) then
    raise exception 'already in a clan';
  end if;

  code := public.generate_clan_code();
  insert into public.clans (name, tag, invite_code, owner_id)
  values (cname, ctag, code, uid)
  returning id into new_id;

  insert into public.clan_members (clan_id, user_id, role)
  values (new_id, uid, 'owner');

  return public.get_my_clan();
end;
$$;

-- One-shot scrub for preexisting blocked parlor names on the leaderboard
create or replace function public.scrub_unclean_parlor_names()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  n int;
begin
  update public.profiles p
  set parlor_name = 'Friendly Parlor',
      updated_at = now()
  where not public.is_clean_display_name(p.parlor_name)
    and p.parlor_name is distinct from 'Friendly Parlor';
  get diagnostics n = row_count;
  return n;
end;
$$;

revoke all on function public.scrub_unclean_parlor_names() from public;
-- Owners run this once from the SQL editor (as postgres / service role).
grant execute on function public.scrub_unclean_parlor_names() to postgres;

comment on function public.is_clean_display_name(text) is
  'Basic age-friendly blocklist for parlor/clan names';
comment on function public.scrub_unclean_parlor_names() is
  'Reset blocked parlor names to Friendly Parlor. Run once after deploy.';
