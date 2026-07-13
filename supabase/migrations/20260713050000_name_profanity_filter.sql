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
