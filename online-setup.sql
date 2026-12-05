-- Ascend online: friends, leaderboards, accounts and reminders.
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

-- ============================================================
-- Accounts: save all progress and sign in on a new phone.
-- Passwords are stored as bcrypt hashes. Sign-ins get a random token, stored hashed.
-- ============================================================
create table if not exists public.accounts (
  username text primary key,
  pass_hash text not null,
  data jsonb not null default '{}'::jsonb,
  rev integer not null default 0,
  fails integer not null default 0,
  locked_until timestamptz,
  data_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create table if not exists public.acct_sessions (
  token_hash text primary key,
  username text not null references public.accounts(username) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.accounts enable row level security;
alter table public.acct_sessions enable row level security;
revoke all on public.accounts, public.acct_sessions from anon, authenticated;

create or replace function public.asc_acct_auth(p_user text, p_token text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from public.acct_sessions where username = lower(trim(coalesce(p_user, ''))) and token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex'));
$$;

create or replace function public.asc_acct_token(p_user text) returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
declare t text := encode(extensions.gen_random_bytes(24), 'hex');
begin
  insert into public.acct_sessions (token_hash, username) values (encode(extensions.digest(t, 'sha256'), 'hex'), p_user);
  delete from public.acct_sessions where username = p_user and token_hash not in (select token_hash from public.acct_sessions where username = p_user order by created_at desc limit 8);
  return t;
end $$;

create or replace function public.asc_acct_create(p_user text, p_pass text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare u text := lower(trim(coalesce(p_user, '')));
begin
  if u !~ '^[a-z0-9_]{3,20}$' then return jsonb_build_object('err', 'name'); end if;
  if length(coalesce(p_pass, '')) < 8 or length(p_pass) > 200 then return jsonb_build_object('err', 'pass'); end if;
  begin
    insert into public.accounts (username, pass_hash) values (u, extensions.crypt(p_pass, extensions.gen_salt('bf', 10)));
  exception when unique_violation then return jsonb_build_object('err', 'taken');
  end;
  return jsonb_build_object('ok', true, 'user', u, 'token', public.asc_acct_token(u), 'rev', 0);
end $$;

create or replace function public.asc_acct_login(p_user text, p_pass text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare u text := lower(trim(coalesce(p_user, ''))); a public.accounts;
begin
  select * into a from public.accounts where username = u for update;
  if not found then perform extensions.crypt(coalesce(p_pass, ''), extensions.gen_salt('bf', 10)); return jsonb_build_object('err', 'wrong'); end if;
  if a.locked_until is not null and a.locked_until > now() then
    return jsonb_build_object('err', 'locked', 'mins', ceil(extract(epoch from (a.locked_until - now())) / 60));
  end if;
  if a.pass_hash <> extensions.crypt(coalesce(p_pass, ''), a.pass_hash) then
    update public.accounts set fails = case when fails + 1 >= 5 then 0 else fails + 1 end,
      locked_until = case when fails + 1 >= 5 then now() + interval '15 minutes' else null end where username = u;
    return jsonb_build_object('err', 'wrong');
  end if;
  update public.accounts set fails = 0, locked_until = null where username = u;
  return jsonb_build_object('ok', true, 'user', u, 'token', public.asc_acct_token(u), 'rev', a.rev, 'data', a.data, 'at', a.data_at);
end $$;

-- newer data from the account, if the account is ahead of p_rev
create or replace function public.asc_acct_pull(p_user text, p_token text, p_rev integer) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare a public.accounts;
begin
  if not public.asc_acct_auth(p_user, p_token) then return jsonb_build_object('err', 'auth'); end if;
  select * into a from public.accounts where username = lower(trim(p_user));
  if a.rev > coalesce(p_rev, 0) then return jsonb_build_object('ok', true, 'rev', a.rev, 'at', a.data_at, 'data', a.data); end if;
  return jsonb_build_object('ok', true, 'rev', a.rev, 'at', a.data_at);
end $$;

-- save progress; refuses with 'conflict' if another phone saved since p_base, unless p_force
create or replace function public.asc_acct_push(p_user text, p_token text, p_data jsonb, p_base integer, p_force boolean) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare a public.accounts;
begin
  if not public.asc_acct_auth(p_user, p_token) then return jsonb_build_object('err', 'auth'); end if;
  if p_data is null or jsonb_typeof(p_data) <> 'object' or octet_length(p_data::text) > 4000000 then return jsonb_build_object('err', 'big'); end if;
  select * into a from public.accounts where username = lower(trim(p_user)) for update;
  if not coalesce(p_force, false) and a.rev <> coalesce(p_base, -1) then return jsonb_build_object('err', 'conflict', 'rev', a.rev, 'at', a.data_at); end if;
  update public.accounts set data = p_data, rev = a.rev + 1, data_at = now() where username = a.username;
  return jsonb_build_object('ok', true, 'rev', a.rev + 1);
end $$;

create or replace function public.asc_acct_logout(p_user text, p_token text) returns text
language sql volatile security definer set search_path = public, extensions as $$
  delete from public.acct_sessions where username = lower(trim(coalesce(p_user, ''))) and token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
  select 'ok';
$$;

create or replace function public.asc_acct_delete(p_user text, p_pass text) returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
declare u text := lower(trim(coalesce(p_user, ''))); a public.accounts;
begin
  select * into a from public.accounts where username = u;
  if not found or a.pass_hash <> extensions.crypt(coalesce(p_pass, ''), a.pass_hash) then return 'wrong'; end if;
  delete from public.accounts where username = u;
  return 'ok';
end $$;

revoke execute on function public.asc_acct_auth(text, text) from public, anon, authenticated;
revoke execute on function public.asc_acct_token(text) from public, anon, authenticated;
grant execute on function public.asc_acct_create(text, text) to anon, authenticated;
grant execute on function public.asc_acct_login(text, text) to anon, authenticated;
grant execute on function public.asc_acct_pull(text, text, integer) to anon, authenticated;
grant execute on function public.asc_acct_push(text, text, jsonb, integer, boolean) to anon, authenticated;
grant execute on function public.asc_acct_logout(text, text) to anon, authenticated;
grant execute on function public.asc_acct_delete(text, text) to anon, authenticated;

-- ============================================================
-- Reminders: web push notifications.
-- The ascend-push Edge Function sends them; this schedule calls it every hour.
-- The VAPID keys are made by the function the first time it runs and kept in asc_config.
-- ============================================================
create table if not exists public.asc_config (k text primary key, v text not null);
create table if not exists public.push_subs (
  id uuid primary key,
  secret_hash text not null,
  endpoint text not null unique,
  sub jsonb not null,
  tz text not null default 'America/Chicago',
  hour integer not null default 7,
  plan jsonb not null default '{}'::jsonb,
  streak integer not null default 0,
  last_day text not null default '',
  sent_day text not null default '',
  updated_at timestamptz not null default now()
);
alter table public.asc_config enable row level security;
alter table public.push_subs enable row level security;
revoke all on public.asc_config, public.push_subs from anon, authenticated;
insert into public.asc_config (k, v) values ('push_secret', encode(extensions.gen_random_bytes(24), 'hex')) on conflict (k) do nothing;

-- public key for the app to subscribe with (null until the function has run once)
create or replace function public.asc_push_key() returns text
language sql stable security definer set search_path = public as $$ select v from public.asc_config where k = 'vapid_public'; $$;

create or replace function public.asc_push_save(p_id uuid, p_secret text, p_sub jsonb, p_tz text, p_hour integer, p_plan jsonb, p_streak integer, p_last text) returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
declare tz text := coalesce(p_tz, 'America/Chicago'); ep text := p_sub ->> 'endpoint'; h text := encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex');
begin
  if length(coalesce(p_secret, '')) < 20 then raise exception 'secret too short'; end if;
  if ep is null or ep !~ '^https://' or length(ep) > 1000 or octet_length(p_sub::text) > 4000 then raise exception 'bad subscription'; end if;
  begin perform now() at time zone tz; exception when others then tz := 'America/Chicago'; end;
  if p_plan is null or jsonb_typeof(p_plan) <> 'object' or octet_length(p_plan::text) > 6000 then p_plan := '{}'::jsonb; end if;
  if exists (select 1 from public.push_subs where id = p_id and secret_hash <> h) then raise exception 'not allowed'; end if;
  delete from public.push_subs where endpoint = ep and id <> p_id;
  p_hour := greatest(0, least(23, coalesce(p_hour, 7)));
  insert into public.push_subs (id, secret_hash, endpoint, sub, tz, hour, plan, streak, last_day, sent_day)
  values (p_id, h, ep, p_sub, tz, p_hour, p_plan, greatest(0, coalesce(p_streak, 0)), left(coalesce(p_last, ''), 10),
    case when extract(hour from now() at time zone tz) >= p_hour then to_char(now() at time zone tz, 'YYYY-MM-DD') else '' end)
  on conflict (id) do update set endpoint = excluded.endpoint, sub = excluded.sub, tz = excluded.tz, hour = excluded.hour, plan = excluded.plan, streak = excluded.streak, last_day = excluded.last_day, sent_day = excluded.sent_day, updated_at = now();
  return 'ok';
end $$;

-- keep tomorrow's message current without subscribing again
create or replace function public.asc_push_state(p_id uuid, p_secret text, p_plan jsonb, p_streak integer, p_last text) returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
begin
  if p_plan is null or jsonb_typeof(p_plan) <> 'object' or octet_length(p_plan::text) > 6000 then p_plan := '{}'::jsonb; end if;
  update public.push_subs set plan = p_plan, streak = greatest(0, coalesce(p_streak, 0)), last_day = left(coalesce(p_last, ''), 10), updated_at = now()
  where id = p_id and secret_hash = encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex');
  return case when found then 'ok' else 'gone' end;
end $$;

create or replace function public.asc_push_delete(p_id uuid, p_secret text) returns text
language sql volatile security definer set search_path = public, extensions as $$
  delete from public.push_subs where id = p_id and secret_hash = encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex');
  select 'ok';
$$;

-- for the Edge Function only (it passes the schedule's secret)
create or replace function public.asc_push_vapid(p_cron text, p_pub text, p_priv text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  if p_cron is distinct from (select v from public.asc_config where k = 'push_secret') then raise exception 'not allowed'; end if;
  if p_pub is not null and p_priv is not null and not exists (select 1 from public.asc_config where k = 'vapid_private') then
    insert into public.asc_config (k, v) values ('vapid_public', p_pub), ('vapid_private', p_priv) on conflict (k) do nothing;
  end if;
  return jsonb_build_object('pub', (select v from public.asc_config where k = 'vapid_public'), 'priv', (select v from public.asc_config where k = 'vapid_private'));
end $$;

-- who gets a reminder this hour, and what it says; marks them as sent for today
create or replace function public.asc_push_due(p_cron text) returns table (endpoint text, sub jsonb, title text, body text)
language plpgsql volatile security definer set search_path = public as $$
begin
  if p_cron is distinct from (select v from public.asc_config where k = 'push_secret') then raise exception 'not allowed'; end if;
  return query
  with due as (
    select s.id, s.endpoint as ep, s.sub as sb, s.streak, s.last_day, to_char(now() at time zone s.tz, 'YYYY-MM-DD') as today, s.plan ->> to_char(now() at time zone s.tz, 'YYYY-MM-DD') as todo
    from public.push_subs s
    where extract(hour from now() at time zone s.tz) >= s.hour and s.sent_day <> to_char(now() at time zone s.tz, 'YYYY-MM-DD')
  ), msg as (
    select d.*, case when d.last_day = d.today then null
      when d.streak > 1 then 'Keep your ' || d.streak || '-day streak'
      when d.todo is not null then 'Today in Ascend' else null end as t,
      case when d.last_day = d.today then null
      when d.streak > 1 then coalesce('Today: ' || d.todo || '.', 'One workout or run keeps it alive.')
      else d.todo end as b
    from due d
  ), mark as (
    update public.push_subs p set sent_day = m.today from msg m where p.id = m.id returning p.id
  )
  select m.ep, m.sb, m.t, m.b from msg m where m.t is not null and m.b is not null;
end $$;

create or replace function public.asc_push_gone(p_cron text, p_endpoint text) returns text
language plpgsql volatile security definer set search_path = public as $$
begin
  if p_cron is distinct from (select v from public.asc_config where k = 'push_secret') then raise exception 'not allowed'; end if;
  delete from public.push_subs where endpoint = p_endpoint;
  return 'ok';
end $$;

grant execute on function public.asc_push_key() to anon, authenticated;
grant execute on function public.asc_push_save(uuid, text, jsonb, text, integer, jsonb, integer, text) to anon, authenticated;
grant execute on function public.asc_push_state(uuid, text, jsonb, integer, text) to anon, authenticated;
grant execute on function public.asc_push_delete(uuid, text) to anon, authenticated;
grant execute on function public.asc_push_vapid(text, text, text) to anon, authenticated;
grant execute on function public.asc_push_due(text) to anon, authenticated;
grant execute on function public.asc_push_gone(text, text) to anon, authenticated;
