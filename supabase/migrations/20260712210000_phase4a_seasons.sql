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
