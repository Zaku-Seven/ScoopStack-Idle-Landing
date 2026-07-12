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
