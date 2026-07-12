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
