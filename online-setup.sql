-- Ascend online: friends and leaderboards.
-- One-time setup: open your Supabase project, go to SQL Editor, paste this whole file and press Run.
-- Safe to run again later; it only creates what is missing and refreshes the functions.
--
-- Privacy: players share a display name, their player card look and training totals
-- (level, ranks, weekly distance, streak, pass tier). No location, routes or individual runs.
-- The tables are locked; the app can only reach them through the functions below,
-- and every function checks the player's private secret first.

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.players (
  id uuid primary key,
  secret_hash text not null,
  code text not null unique,
  name text not null,
  card jsonb not null default '{}'::jsonb,
  stats jsonb not null default '{}'::jsonb,
  global boolean not null default false,
  last_act text not null default '',
  hype integer not null default 0,
  hype_from text not null default '',
  updated_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);

create table if not exists public.friends (
  a uuid not null references public.players(id) on delete cascade,
  b uuid not null references public.players(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (a, b)
);

create table if not exists public.hypes (
  a uuid not null references public.players(id) on delete cascade,
  b uuid not null references public.players(id) on delete cascade,
  day date not null default current_date,
  primary key (a, b, day)
);

create index if not exists players_global_idx on public.players (global);

alter table public.players enable row level security;
alter table public.friends enable row level security;
alter table public.hypes enable row level security;
revoke all on public.players, public.friends, public.hypes from anon, authenticated;

-- a number from a stats field, 0 when missing or not a number
create or replace function public.asc_num(v text) returns numeric
language sql immutable set search_path = public as $$
  select case when v ~ '^-?[0-9]+(\.[0-9]+)?$' then v::numeric else 0 end;
$$;

-- does this secret belong to this player?
create or replace function public.asc_ok(p_id uuid, p_secret text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (
    select 1 from public.players
    where id = p_id and secret_hash = encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex')
  );
$$;

-- create or update my player; returns my friend code
create or replace function public.asc_save(p_id uuid, p_secret text, p_name text, p_card jsonb, p_stats jsonb, p_global boolean, p_act text)
returns text
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_hash text := encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex');
  v_name text := left(btrim(regexp_replace(coalesce(p_name, ''), '[[:cntrl:]]', '', 'g')), 24);
  v_old text;
  v_code text;
begin
  if char_length(coalesce(p_secret, '')) < 20 then raise exception 'bad secret'; end if;
  if v_name = '' then v_name := 'Athlete'; end if;
  if pg_column_size(coalesce(p_card, '{}'::jsonb)) > 2000 or pg_column_size(coalesce(p_stats, '{}'::jsonb)) > 4000 then raise exception 'too big'; end if;
  select pl.secret_hash into v_old from public.players pl where pl.id = p_id;
  if found then
    if v_old <> v_hash then raise exception 'not allowed'; end if;
    update public.players pl
      set name = v_name, card = coalesce(p_card, '{}'::jsonb), stats = coalesce(p_stats, '{}'::jsonb),
          global = coalesce(p_global, false), last_act = left(coalesce(p_act, ''), 80), updated_at = now()
      where pl.id = p_id
      returning pl.code into v_code;
  else
    loop
      v_code := '';
      for i in 1..6 loop
        v_code := v_code || substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1);
      end loop;
      exit when not exists (select 1 from public.players pl where pl.code = v_code);
    end loop;
    insert into public.players (id, secret_hash, code, name, card, stats, global, last_act)
      values (p_id, v_hash, v_code, v_name, coalesce(p_card, '{}'::jsonb), coalesce(p_stats, '{}'::jsonb), coalesce(p_global, false), left(coalesce(p_act, ''), 80));
  end if;
  return v_code;
end $$;

-- my code, hype count and friend count
create or replace function public.asc_me(p_id uuid, p_secret text)
returns table (code text, hype integer, hype_from text, friends integer)
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if not public.asc_ok(p_id, p_secret) then raise exception 'not allowed'; end if;
  return query
    select pl.code, pl.hype, pl.hype_from, (select count(*)::int from public.friends f where f.a = p_id)
    from public.players pl where pl.id = p_id;
end $$;

-- add a friend by their code; both players become friends
create or replace function public.asc_add_friend(p_id uuid, p_secret text, p_code text)
returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v_f uuid; v_n int;
begin
  if not public.asc_ok(p_id, p_secret) then raise exception 'not allowed'; end if;
  select pl.id into v_f from public.players pl where pl.code = upper(btrim(coalesce(p_code, '')));
  if v_f is null then return 'not_found'; end if;
  if v_f = p_id then return 'self'; end if;
  if exists (select 1 from public.friends f where f.a = p_id and f.b = v_f) then return 'already'; end if;
  select count(*) into v_n from public.friends f where f.a = p_id;
  if v_n >= 200 then return 'full'; end if;
  insert into public.friends (a, b) values (p_id, v_f), (v_f, p_id) on conflict do nothing;
  return 'ok';
end $$;

create or replace function public.asc_remove_friend(p_id uuid, p_secret text, p_code text)
returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v_f uuid;
begin
  if not public.asc_ok(p_id, p_secret) then raise exception 'not allowed'; end if;
  select pl.id into v_f from public.players pl where pl.code = upper(btrim(coalesce(p_code, '')));
  if v_f is null then return 'not_found'; end if;
  delete from public.friends f where (f.a = p_id and f.b = v_f) or (f.a = v_f and f.b = p_id);
  return 'ok';
end $$;

-- my friends with their cards, stats and latest activity
create or replace function public.asc_friends(p_id uuid, p_secret text)
returns table (code text, name text, card jsonb, stats jsonb, last_act text, updated_at timestamptz)
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if not public.asc_ok(p_id, p_secret) then raise exception 'not allowed'; end if;
  return query
    select p.code, p.name, p.card, p.stats, p.last_act, p.updated_at
    from public.friends f join public.players p on p.id = f.b
    where f.a = p_id
    order by p.name;
end $$;

-- leaderboard for one stat, among friends or everyone who joined the global board
create or replace function public.asc_board(p_id uuid, p_secret text, p_kind text, p_scope text, p_week text, p_month text)
returns table (pos bigint, code text, name text, card jsonb, stats jsonb, last_act text, updated_at timestamptz, me boolean)
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if not public.asc_ok(p_id, p_secret) then raise exception 'not allowed'; end if;
  if p_kind not in ('xp', 'wk', 'pt', 'run', 'gym', 'cal', 'st', 'mi', 'bd', 'sk') then raise exception 'bad kind'; end if;
  if p_scope not in ('friends', 'global') then raise exception 'bad scope'; end if;
  return query
    with pool as (
      select p.*,
        case p_kind
          when 'wk' then case when p.stats ->> 'wkk' = p_week then public.asc_num(p.stats ->> 'wk') else 0 end
          when 'pt' then case when p.stats ->> 'pm' = p_month then public.asc_num(p.stats ->> 'pt') else 0 end
          else public.asc_num(p.stats ->> p_kind)
        end as val
      from public.players p
      where (p_scope = 'friends' and (p.id = p_id or p.id in (select f.b from public.friends f where f.a = p_id)))
         or (p_scope = 'global' and (p.global or p.id = p_id))
    ), ranked as (
      select row_number() over (order by pool.val desc, public.asc_num(pool.stats ->> 'xp') desc, pool.created_at) as rk, pool.*
      from pool
    )
    select r.rk,
      case when p_scope = 'friends' or r.id = p_id then r.code else null end,
      r.name, r.card, r.stats, r.last_act, r.updated_at, r.id = p_id
    from ranked r
    where r.rk <= 100 or r.id = p_id
    order by r.rk;
end $$;

-- send a friend hype, once a day per friend
create or replace function public.asc_hype(p_id uuid, p_secret text, p_code text)
returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v_f uuid;
begin
  if not public.asc_ok(p_id, p_secret) then raise exception 'not allowed'; end if;
  select pl.id into v_f from public.players pl where pl.code = upper(btrim(coalesce(p_code, '')));
  if v_f is null or not exists (select 1 from public.friends f where f.a = p_id and f.b = v_f) then return 'not_friend'; end if;
  insert into public.hypes (a, b) values (p_id, v_f) on conflict do nothing;
  if not found then return 'already'; end if;
  update public.players pl set hype = pl.hype + 1, hype_from = (select me.name from public.players me where me.id = p_id) where pl.id = v_f;
  return 'ok';
end $$;

-- leave online play: removes the player, their friendships and hypes
create or replace function public.asc_delete(p_id uuid, p_secret text)
returns text
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.asc_ok(p_id, p_secret) then raise exception 'not allowed'; end if;
  delete from public.players pl where pl.id = p_id;
  return 'ok';
end $$;

revoke execute on function public.asc_ok(uuid, text) from public, anon, authenticated;
grant execute on function public.asc_save(uuid, text, text, jsonb, jsonb, boolean, text) to anon, authenticated;
grant execute on function public.asc_me(uuid, text) to anon, authenticated;
grant execute on function public.asc_add_friend(uuid, text, text) to anon, authenticated;
grant execute on function public.asc_remove_friend(uuid, text, text) to anon, authenticated;
grant execute on function public.asc_friends(uuid, text) to anon, authenticated;
grant execute on function public.asc_board(uuid, text, text, text, text, text) to anon, authenticated;
grant execute on function public.asc_hype(uuid, text, text) to anon, authenticated;
grant execute on function public.asc_delete(uuid, text) to anon, authenticated;
