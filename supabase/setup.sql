-- =====================================================================
--  The Lost Strategy: Supabase setup
--  Paste this whole file into Supabase > SQL Editor > New query > Run.
--  The result at the bottom shows your FACILITATOR CODE. Write it down:
--  it is shown only once and stored encrypted.
--
--  Safe to run again: it keeps all teams and your facilitator code.
--  Everything here starts with "lost_", so other apps in the same
--  project (such as The Escape Trail) are not touched.
--
--  Forgot the code? Run this, then run this file again for a new one:
--     delete from public.lost_settings;
--
--  Security: the tables have Row Level Security on without policies, so
--  a browser can't read them directly. Everything goes through the six
--  functions at the end, which check the team or facilitator code.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.lost_settings (
  id         int primary key default 1 check (id = 1),
  admin_hash text not null,
  session    text not null default 'Session 1'
);

create table if not exists public.lost_teams (
  id          uuid primary key default gen_random_uuid(),
  session     text not null,
  name        text not null check (char_length(name) between 2 and 40),
  code        text not null unique,
  rev         int  not null default 0,
  state       jsonb,
  room        int  not null default 0,
  solved      int  not null default 0,
  hints       int  not null default 0,
  wrong       int  not null default 0,
  penalty_min numeric not null default 0,
  total_ms    bigint,
  started_at  timestamptz,
  finished_at timestamptz,
  pledge      text not null default '',
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create unique index if not exists lost_teams_name_idx on public.lost_teams (session, lower(name));

alter table public.lost_teams    add column if not exists timed_out boolean not null default false;
alter table public.lost_settings add column if not exists revealed text;  -- session whose full results teams may see

-- answers on the last screen, one row per sentence: m = milestone 2026, a = ambition 2027, f = feedback
create table if not exists public.lost_notes (
  id         uuid primary key,
  team_id    uuid not null references public.lost_teams(id) on delete cascade,
  kind       text not null check (kind in ('m','a','f')),
  text       text not null check (char_length(text) between 1 and 400),
  created_at timestamptz not null default now()
);
create index if not exists lost_notes_team_idx on public.lost_notes (team_id);

alter table public.lost_notes    enable row level security;
alter table public.lost_settings enable row level security;
alter table public.lost_teams    enable row level security;
revoke all on public.lost_settings, public.lost_teams, public.lost_notes from anon, authenticated;

-- ---------- helpers ----------
create or replace function public._lost_norm(t text) returns text
language sql immutable set search_path = public as $$ select upper(regexp_replace(coalesce(t,''), '[^A-Za-z0-9]', '', 'g')) $$;

create or replace function public._lost_num(t text) returns numeric
language sql immutable set search_path = public as $$ select case when t ~ '^[0-9]{1,15}(\.[0-9]{1,6})?$' then t::numeric else 0 end $$;

create or replace function public._lost_sum(j jsonb) returns int
language sql immutable set search_path = public as $$
  select case when jsonb_typeof(j) = 'object'
    then (select least(coalesce(sum(_lost_num(value)), 0), 9999)::int from jsonb_each_text(j)) else 0 end
$$;

create or replace function public._lost_random(n int) returns text
language plpgsql volatile set search_path = public, extensions as $$
declare a text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; b bytea := extensions.gen_random_bytes(n); c text := '';
begin
  for i in 0..n-1 loop c := c || substr(a, 1 + get_byte(b, i) % length(a), 1); end loop;
  return c;
end $$;

create or replace function public._lost_is_admin(p_code text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from lost_settings
    where _lost_norm(p_code) <> '' and admin_hash = extensions.crypt(_lost_norm(p_code), admin_hash))
$$;

create or replace function public._lost_now() returns bigint
language sql volatile set search_path = public as $$ select (extract(epoch from clock_timestamp()) * 1000)::bigint $$;

create or replace function public._lost_notes(p_team uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'text', text) order by created_at), '[]'::jsonb)
    from lost_notes where team_id = p_team
$$;

-- ---------- 1. public ranking of the current session (no codes) ----------
create or replace function public.lost_board() returns jsonb
language sql volatile security definer set search_path = public as $$
  with s as (select session, coalesce(revealed = session, false) as open from lost_settings where id = 1)
  select jsonb_build_object('now', _lost_now(), 'session', s.session, 'open', s.open,
    'teams', coalesce((select jsonb_agg(jsonb_build_object(
        'id', t.id, 'name', t.name, 'room', t.room, 'solved', t.solved, 'start', t.state->'start',
        'done', t.finished_at is not null, 'out', t.timed_out)
        || case when s.open then jsonb_build_object('hints', t.hints, 'wrong', t.wrong, 'shown', _lost_sum(t.state->'shown'), 'total', t.total_ms) else '{}'::jsonb end)
      from lost_teams t where t.session = s.session and t.started_at is not null), '[]'::jsonb))
  from s
$$;

-- ---------- 2. a new team ----------
create or replace function public.lost_start(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare n text := btrim(regexp_replace(coalesce(p_name,''), '\s+', ' ', 'g')); s text; c text; t lost_teams;
begin
  if char_length(n) not between 2 and 40 then return jsonb_build_object('error', 'name'); end if;
  select session into s from lost_settings where id = 1;
  if (select count(*) from lost_teams where session = s) >= 300 then return jsonb_build_object('error', 'full'); end if;
  loop
    c := _lost_random(6);
    exit when not exists (select 1 from lost_teams where code = c);
  end loop;
  insert into lost_teams (session, name, code) values (s, n, c)
    on conflict do nothing returning * into t;
  if t.id is null then return jsonb_build_object('error', 'taken'); end if;
  return jsonb_build_object('id', t.id, 'name', t.name, 'session', s, 'rev', 0, 'now', _lost_now(),
    'code', substr(c,1,3) || '-' || substr(c,4,3));
end $$;

-- ---------- 3. continue with a team code ----------
create or replace function public.lost_login(p_code text) returns jsonb
language sql volatile security definer set search_path = public as $$
  select coalesce((select jsonb_build_object('id', id, 'name', name, 'session', session, 'rev', rev,
      'state', state, 'now', _lost_now(), 'code', substr(code,1,3) || '-' || substr(code,4,3),
      'notes', _lost_notes(id))
    from lost_teams where code = _lost_norm(p_code)), jsonb_build_object('error', 'code'))
$$;

-- ---------- 4. save progress ----------
create or replace function public.lost_save(p_code text, p_rev int, p_state jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t lost_teams; n int; st numeric; en numeric; pn numeric; fin boolean;
begin
  if jsonb_typeof(p_state) is distinct from 'object' or octet_length(p_state::text) > 40000 then
    return jsonb_build_object('error', 'state');
  end if;
  select * into t from lost_teams where code = _lost_norm(p_code) for update;
  if t.id is null then return jsonb_build_object('error', 'code'); end if;

  -- a finished game can't change any more, only the promise can
  if t.finished_at is not null then
    update lost_teams set pledge = left(coalesce(p_state->>'pledge',''), 160),
      state = jsonb_set(state, '{pledge}', to_jsonb(left(coalesce(p_state->>'pledge',''), 160))), updated_at = now()
      where id = t.id;
    return jsonb_build_object('ok', true, 'finished', true, 'state', t.state, 'rev', t.rev, 'now', _lost_now());
  end if;

  -- another device saved in the meantime: hand back that version to merge
  if p_rev is distinct from t.rev then
    return jsonb_build_object('conflict', true, 'rev', t.rev, 'state', t.state, 'now', _lost_now());
  end if;

  select count(*) into n from unnest(array['dash','dom','pipe','voice','bud','safe']) k
    where jsonb_typeof(p_state->'solved') = 'object' and p_state->'solved' ? k;
  st := _lost_num(p_state->>'start'); en := _lost_num(p_state->>'end'); pn := least(_lost_num(p_state->>'pen'), 9999);
  fin := (n = 6 or _lost_num(p_state->>'out') = 1) and st > 0 and en >= st;
  update lost_teams set rev = rev + 1, state = p_state, solved = n,
    room = least(_lost_num(p_state->>'room'), 2)::int,
    hints = _lost_sum(p_state->'hints'), wrong = _lost_sum(p_state->'wrong'), penalty_min = pn,
    started_at = case when st > 0 and st < 4102444800000 then to_timestamp(st / 1000.0) end,
    finished_at = case when fin then now() end,
    timed_out = fin and _lost_num(p_state->>'out') = 1,
    total_ms = case when fin then (en - st)::bigint end,
    pledge = left(coalesce(p_state->>'pledge',''), 160), updated_at = now()
    where id = t.id;
  return jsonb_build_object('ok', true, 'rev', t.rev + 1, 'now', _lost_now());
end $$;

-- ---------- 5. one sentence on the last screen (an empty text removes it) ----------
create or replace function public.lost_note(p_code text, p_id uuid, p_kind text, p_text text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t uuid; v text := btrim(left(coalesce(p_text,''), 400));
begin
  select id into t from lost_teams where code = _lost_norm(p_code) for update;
  if t is null then return jsonb_build_object('error', 'code'); end if;
  if v = '' then
    delete from lost_notes where id = p_id and team_id = t;
    return jsonb_build_object('ok', true);
  end if;
  if p_kind is null or p_kind not in ('m','a','f') then return jsonb_build_object('error', 'kind'); end if;
  if (select count(*) from lost_notes where team_id = t and kind = p_kind) >= 60 then return jsonb_build_object('error', 'full'); end if;
  insert into lost_notes (id, team_id, kind, text, created_at) values (p_id, t, p_kind, v, clock_timestamp()) on conflict (id) do nothing;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- 6. facilitator ----------
create or replace function public.lost_admin(p_code text, p_action text, p_data jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v text;
begin
  if not _lost_is_admin(p_code) then return jsonb_build_object('error', 'code'); end if;
  if p_action = 'remove' then
    delete from lost_teams where id::text = p_data->>'id';
  elsif p_action = 'session' then
    v := btrim(left(coalesce(p_data->>'name',''), 60));
    if v = '' then return jsonb_build_object('error', 'name'); end if;
    update lost_settings set session = v where id = 1;
  elsif p_action = 'open' then
    update lost_settings set revealed = session where id = 1;
  elsif p_action = 'hide' then
    update lost_settings set revealed = null where id = 1;
  elsif p_action = 'code' then
    v := _lost_norm(p_data->>'code');
    if char_length(v) < 8 then return jsonb_build_object('error', 'short'); end if;
    update lost_settings set admin_hash = extensions.crypt(v, extensions.gen_salt('bf')) where id = 1;
  end if;
  return jsonb_build_object('now', _lost_now(),
    'session', (select session from lost_settings where id = 1),
    'open', (select coalesce(revealed = session, false) from lost_settings where id = 1),
    'teams', coalesce((select jsonb_agg(jsonb_build_object(
        'id', id, 'session', session, 'name', name, 'code', substr(code,1,3) || '-' || substr(code,4,3),
        'room', room, 'solved', solved, 'hints', hints, 'wrong', wrong, 'pen', penalty_min,
        'total', total_ms, 'done', finished_at is not null, 'out', timed_out, 'notes', _lost_notes(id),
        'started', started_at, 'finished', finished_at, 'seen', updated_at, 'start', state->'start',
        'times', state->'solved', 'phints', state->'hints', 'pwrong', state->'wrong', 'shown', state->'shown')
        order by created_at desc)
      from lost_teams), '[]'::jsonb));
end $$;

-- ---------- who may call what ----------
revoke execute on function public._lost_norm(text), public._lost_num(text), public._lost_sum(jsonb),
  public._lost_random(int), public._lost_is_admin(text), public._lost_now(), public._lost_notes(uuid) from public, anon, authenticated;
revoke execute on function public.lost_board(), public.lost_start(text), public.lost_login(text),
  public.lost_save(text,int,jsonb), public.lost_note(text,uuid,text,text), public.lost_admin(text,text,jsonb) from public;
grant execute on function public.lost_board(), public.lost_start(text), public.lost_login(text),
  public.lost_save(text,int,jsonb), public.lost_note(text,uuid,text,text), public.lost_admin(text,text,jsonb) to anon, authenticated;

notify pgrst, 'reload schema';

-- ---------- facilitator code: made here, shown once ----------
with c as materialized (
  select public._lost_random(8) as code where not exists (select 1 from public.lost_settings)
), i as (
  insert into public.lost_settings (id, admin_hash)
  select 1, extensions.crypt(code, extensions.gen_salt('bf')) from c returning 1
)
select coalesce((select substr(code,1,4) || '-' || substr(code,5,4) from c), 'Already set. Your existing code still works.') as facilitator_code;
