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
