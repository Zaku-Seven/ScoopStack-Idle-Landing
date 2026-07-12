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
