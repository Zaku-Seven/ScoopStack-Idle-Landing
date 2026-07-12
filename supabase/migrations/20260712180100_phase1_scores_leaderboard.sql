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
