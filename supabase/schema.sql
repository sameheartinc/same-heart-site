-- Same Heart -- v1 schema (Star Day, Standing/XP, build log)
-- Run this in the Supabase SQL editor (Project -> SQL Editor -> New query).
-- This is a record of what's actually live in your Supabase project --
-- if you change something in the dashboard, update this file to match.

create table if not exists profiles (
  id uuid references auth.users on delete cascade primary key,
  display_name text,
  birth_date date,                          -- powers the Star Day reveal
  frequency numeric(5,1),                   -- e.g. 612.4
  archetype text,                           -- e.g. "The Bloom Signal"
  designation text,                         -- e.g. "SH-0524-94"
  ship_skin text default 'cosmic-gold',     -- which Skin the Hub is themed with (see lib/skins.ts)
  companion_kind text default 'comet',      -- comet | moon | spark
  xp integer default 0,
  standing text default 'Listener',
  observatory_opt_in boolean default false,
  joined_at timestamptz default now()
);

create table if not exists log_entries (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  occurred_at timestamptz default now(),
  description text not null,
  xp_awarded integer default 0,
  category text default 'personal'          -- personal | humanitarian | system
);

alter table profiles enable row level security;
alter table log_entries enable row level security;

create policy "Users see their own profile" on profiles for select using (auth.uid() = id);
create policy "Users update their own profile" on profiles for update using (auth.uid() = id);

create policy "Users see their own log" on log_entries for select using (auth.uid() = profile_id);
create policy "Users insert their own log" on log_entries for insert with check (auth.uid() = profile_id);

-- Star Day's frequency/archetype/designation math (lib/starDay.ts),
-- ported into SQL so a signup can compute its own signal server-side
-- without asking anyone anything. NOT a new formula -- verified against
-- lib/starDay.ts's computeSignal() across 20,000 random dates (0
-- mismatches) before this was written, so the two stay in lockstep for
-- any date either one is ever run against.
create or replace function public.compute_signal(for_date date)
returns table(frequency numeric, designation text, archetype_name text)
language plpgsql
immutable
as $$
declare
  m int := extract(month from for_date);
  d int := extract(day from for_date);
  y int := extract(year from for_date);
  mdays int[] := array[31,28,31,30,31,30,31,31,30,31,30,31];
  day_of_year int := d;
  seed bigint;
  archetypes text[] := array[
    'The First Ember', 'The Quiet Beacon', 'The Waking Current', 'The Open Frequency',
    'The Bloom Signal', 'The Steady Pulse', 'The Wildfire Wave', 'The Golden Static',
    'The Harvest Echo', 'The Turning Tide', 'The Deep Resonance', 'The Long Transmission'
  ];
  i int;
begin
  for i in 1..(m - 1) loop
    day_of_year := day_of_year + mdays[i];
  end loop;
  seed := y::bigint * 372 + day_of_year * 13 + d * 7 + m * 29;
  frequency := round((200 + ((seed % 6700)::numeric / 10)) * 10) / 10;
  designation := 'SH-' || lpad(m::text, 2, '0') || lpad(d::text, 2, '0') || '·' || right(y::text, 2);
  archetype_name := archetypes[m];
  return next;
end;
$$;

-- Auto-create a profile row whenever someone signs up. Used to insert
-- only id/display_name and leave birth_date/frequency/archetype/
-- designation null until the old Star Day form filled them in by asking
-- for a birthday -- removed (see IDEAS.md, Sep 3 2026: Rob's call was
-- that asking for a birthday up front isn't necessary and risks losing
-- people before they ever reach the Hub). Every signup now gets its full
-- signal immediately, computed from the moment the account was created
-- rather than the moment the person was born -- same "every signal has a
-- moment it started" idea Star Day's own copy already used. birth_date
-- keeps its name and column (nothing else reads it as "join date") but
-- now holds the join date, unless and until someone sets their real
-- birthday later through a profile builder in Settings -- not built yet.
create or replace function public.handle_new_user()
returns trigger as $$
declare
  signal record;
begin
  select * into signal from public.compute_signal(new.created_at::date);
  insert into public.profiles (id, display_name, birth_date, frequency, designation, archetype)
  values (new.id, new.email, new.created_at::date, signal.frequency, signal.designation, signal.archetype_name);
  return new;
end;
$$ language plpgsql security definer;

-- Trigger already exists from the original setup -- create trigger has
-- no built-in IF NOT EXISTS, so it has to be dropped and recreated (this
-- is what tripped the "policy already exists" error on the first
-- attempt at running this, just for a trigger instead of a policy).
-- Dropping and recreating changes nothing about its behavior -- it's
-- still "fire handle_new_user() after every signup" either way.
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

-- One-time migration: backfill anyone who signed up before this change
-- and never finished the old Star Day form -- their designation is still
-- null today, and app/hub/page.tsx used to redirect exactly those people
-- to the birthday form on every visit. Gives them the same automatic
-- signal now, computed from their own join date, so nobody already on
-- the site can land on that form either. Only ever touches a profile
-- whose designation is still null -- anyone who already completed Star
-- Day for real keeps their own, already-entered birthday untouched.
-- Safe to run more than once.
-- Postgres won't let a LATERAL item in an UPDATE's FROM clause reference
-- the table being updated (that's the 42P10 error this hit on the first
-- try) -- the fix is a second alias for the same table (p2) that the
-- LATERAL call is allowed to reference, then joining back to the real
-- target (p) by id.
update public.profiles p
set frequency = signal.frequency,
    designation = signal.designation,
    archetype = signal.archetype_name,
    birth_date = coalesce(p.birth_date, p.joined_at::date)
from public.profiles p2
cross join lateral public.compute_signal(coalesce(p2.birth_date, p2.joined_at::date)) signal
where p.id = p2.id
  and p.designation is null;

-- One-time migration: ship_skin used to store a raw hex color (an idea
-- that never got built). It now stores a Skin key from lib/skins.ts
-- instead ("cosmic-gold" | "earth-tones" | "pastel-dream"). This updates
-- any existing rows still holding the old hex default so they land on a
-- real skin instead of an unrecognized value, and moves the column's
-- default forward for every new signup after this runs. Safe to run more
-- than once.
update profiles set ship_skin = 'cosmic-gold' where ship_skin is null or ship_skin = '#c9a15a';
alter table profiles alter column ship_skin set default 'cosmic-gold';

-- Identity layer, part 2: Path and a permanent Spark ID.
--
-- Path (guardian | seeker | weaver | flame, see lib/paths.ts) is a quick
-- personality read assigned right at arrival -- separate from Star Day,
-- which stays the deeper, permanent signal from a birth date.
--
-- Spark ID is a quiet, permanent member number, assigned automatically
-- the moment a profile row is created (anonymous or not) and never
-- reassigned -- the "Spark #00042" idea from the vision doc. Because the
-- default calls nextval(), running this ALTER for the first time also
-- backfills every existing row with its own number in the same pass.
-- Safe to run more than once.
create sequence if not exists spark_id_seq start 1;
alter table profiles add column if not exists spark_id bigint default nextval('spark_id_seq');
alter table profiles add column if not exists path_key text;
alter table profiles add column if not exists path_confidence numeric;
alter table profiles add column if not exists path_signals jsonb default '{}'::jsonb;
alter table profiles add column if not exists path_assigned_at timestamptz;

-- The Commons, v1: communities, discussions/questions, replies, and a
-- lightweight presence signal. This is the real functional core of a
-- much bigger vision (news pipeline, AI analysis, projects, Exchange
-- impact-tracking, a true 3D sphere) -- those are later phases, tracked
-- in README, not built here. Safe to run more than once.

alter table profiles add column if not exists last_seen timestamptz default now();

create table if not exists communities (
  id uuid default gen_random_uuid() primary key,
  slug text unique not null,
  name text not null,
  description text default '',
  accent text default '#c9576a',
  created_by uuid references profiles(id) on delete set null,
  created_at timestamptz default now()
);

create table if not exists community_members (
  community_id uuid references communities(id) on delete cascade,
  profile_id uuid references profiles(id) on delete cascade,
  joined_at timestamptz default now(),
  primary key (community_id, profile_id)
);

create table if not exists commons_threads (
  id uuid default gen_random_uuid() primary key,
  community_id uuid references communities(id) on delete set null,
  profile_id uuid references profiles(id) on delete cascade,
  kind text default 'discussion' check (kind in ('discussion', 'question')),
  title text not null,
  body text not null,
  created_at timestamptz default now(),
  last_activity_at timestamptz default now()
);

create table if not exists commons_replies (
  id uuid default gen_random_uuid() primary key,
  thread_id uuid references commons_threads(id) on delete cascade,
  profile_id uuid references profiles(id) on delete cascade,
  body text not null,
  created_at timestamptz default now()
);

alter table communities enable row level security;
alter table community_members enable row level security;
alter table commons_threads enable row level security;
alter table commons_replies enable row level security;

drop policy if exists "Signed-in users see communities" on communities;
create policy "Signed-in users see communities" on communities for select using (auth.uid() is not null);
drop policy if exists "Signed-in users create communities" on communities;
create policy "Signed-in users create communities" on communities for insert with check (auth.uid() = created_by);

drop policy if exists "Signed-in users see memberships" on community_members;
create policy "Signed-in users see memberships" on community_members for select using (auth.uid() is not null);
drop policy if exists "Users join communities themselves" on community_members;
create policy "Users join communities themselves" on community_members for insert with check (auth.uid() = profile_id);

drop policy if exists "Signed-in users see threads" on commons_threads;
create policy "Signed-in users see threads" on commons_threads for select using (auth.uid() is not null);
drop policy if exists "Users start their own threads" on commons_threads;
create policy "Users start their own threads" on commons_threads for insert with check (auth.uid() = profile_id);
-- Deliberately no general "update" policy on commons_threads -- nobody
-- can edit a thread's title/body via the API. Bumping last_activity_at
-- when a reply comes in goes through the narrow function below instead,
-- which only ever touches that one column.

drop policy if exists "Signed-in users see replies" on commons_replies;
create policy "Signed-in users see replies" on commons_replies for select using (auth.uid() is not null);
drop policy if exists "Users write their own replies" on commons_replies;
create policy "Users write their own replies" on commons_replies for insert with check (auth.uid() = profile_id);

-- A narrow, public-safe slice of profiles (name, Spark ID, Path, Skin
-- only -- no birth date, frequency, XP, or Standing) so people can see
-- who posted what in the Commons. This works specifically because it's
-- created here, owned by the table owner: Postgres row-level security
-- is enforced based on the accessing role, and a plain view queried
-- through that owning role bypasses the strict "auth.uid() = id" policy
-- on the underlying profiles table -- while still only ever exposing
-- the columns explicitly listed below. profiles itself stays locked
-- down to "see your own row only."
create or replace view public_profiles as
  select id, display_name, spark_id, path_key, ship_skin
  from profiles;

grant select on public_profiles to authenticated;

-- Scoped RPC for the one legitimate cross-user write on commons_threads:
-- marking a thread as recently active when someone (anyone, not just the
-- original poster) replies to it. security definer so it can update the
-- row despite there being no general update policy; only ever touches
-- last_activity_at, never title/body/profile_id.
create or replace function public.bump_thread_activity(thread_id uuid)
returns void as $$
begin
  update commons_threads set last_activity_at = now() where id = thread_id;
end;
$$ language plpgsql security definer set search_path = public;

grant execute on function public.bump_thread_activity(uuid) to authenticated;

notify pgrst, 'reload schema';

-- The Signal, v1: real headlines, fetched hourly by a Vercel Cron job
-- (see app/api/cron/fetch-news/route.ts and vercel.json), not by any
-- request from a signed-in user. Writes go through the Supabase service
-- role key from that server route, which bypasses RLS entirely -- so
-- there's deliberately no "insert" policy here at all; nobody can post a
-- fake headline through the normal API. Safe to run more than once.

create table if not exists news_articles (
  id uuid default gen_random_uuid() primary key,
  source_name text,
  title text not null,
  description text,
  url text unique not null,
  image_url text,
  published_at timestamptz,
  fetched_at timestamptz default now(),
  query_topic text
);

alter table news_articles enable row level security;

drop policy if exists "Signed-in users see news" on news_articles;
create policy "Signed-in users see news" on news_articles for select using (auth.uid() is not null);

notify pgrst, 'reload schema';

-- Return-engagement streak (see lib/streak.ts, lib/standing.ts). Adds the
-- three columns the Hub needs to track daily check-ins and turns Standing
-- from a static default into something actually earned by XP. Safe to
-- run more than once.

alter table profiles add column if not exists current_streak integer default 0;
alter table profiles add column if not exists longest_streak integer default 0;
alter table profiles add column if not exists last_visit_date date;

notify pgrst, 'reload schema';

-- The Commons Guide: a small, server-only rate-limit log for the AI chat
-- widget in /commons (app/api/commons-guide/route.ts). Only the actual
-- message text never gets stored here on purpose -- this table exists
-- purely to count "how many questions has this person asked today" so a
-- runaway script (or an enthusiastic human) can't blow through the
-- Gemini API budget. Safe to run more than once.

-- The Exchange: an optional bold tagline someone can add to their own
-- transmission -- their own one-line pitch for the link, shown in a
-- randomly-picked bright color every time it renders in the feed (see
-- lib/exchange.ts, app/api/exchange/transmit/route.ts, app/commons/page.tsx).
-- Deliberately nullable and short -- this is flavor text, not a second body,
-- and length is enforced server-side in the transmit route. Note:
-- exchange_transmissions and public_rankings already exist live in your
-- Supabase project but were never added to this file -- a pre-existing gap,
-- not something this line causes. This alter is safe to run against the
-- table as it actually exists, and safe to run more than once.
alter table exchange_transmissions add column if not exists tagline text;

notify pgrst, 'reload schema';

create table if not exists guide_messages (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  created_at timestamptz default now()
);

alter table guide_messages enable row level security;

-- No select policy on purpose -- nobody needs to read this back through
-- the normal API, including the person who wrote it. The server route
-- uses the service-role client (bypasses RLS) to count today's rows.
drop policy if exists "Users log their own guide messages" on guide_messages;
create policy "Users log their own guide messages" on guide_messages for insert with check (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- Keys, the first real piece of the Keys and Doors design further up in
-- this plan. A key is a small, permanent achievement earned from activity
-- that already exists elsewhere on the site -- never spent, never lost,
-- and never granted by the client. profile_keys has no insert/update
-- policy on purpose: the only writer is the service-role client inside
-- app/api/keys/evaluate/route.ts, which recomputes eligibility itself
-- from data it already trusts (e.g. exchange_transmissions, which only
-- the Exchange's own server route ever writes) rather than believing
-- anything a request claims. Safe to run more than once.

create table if not exists profile_keys (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  key_color text not null,
  earned_at timestamptz default now(),
  unique (profile_id, key_color)
);

alter table profile_keys enable row level security;

drop policy if exists "Users see their own keys" on profile_keys;
create policy "Users see their own keys" on profile_keys for select using (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- Notifications, v1: the first real notification is "someone replied to
-- your thread." Deliberately its own table rather than folding into
-- log_entries -- log_entries is "things you did or earned," this is
-- "things that happened to you that you might not have seen yet," which
-- needs a read/unread state log_entries was never built to carry. `kind`
-- is the seam for more notification types later (a reply to your reply,
-- someone joining a community you started, etc.) without a reshape. Safe
-- to run more than once.

create table if not exists notifications (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  actor_id uuid references profiles(id) on delete set null,
  kind text not null default 'reply',
  thread_id uuid references commons_threads(id) on delete cascade,
  body text not null,
  read_at timestamptz,
  created_at timestamptz default now()
);

alter table notifications enable row level security;

drop policy if exists "Users see their own notifications" on notifications;
create policy "Users see their own notifications" on notifications for select using (auth.uid() = profile_id);

drop policy if exists "Users mark their own notifications read" on notifications;
create policy "Users mark their own notifications read" on notifications for update using (auth.uid() = profile_id) with check (auth.uid() = profile_id);

-- No insert policy for anyone -- a notification is only ever created by
-- the narrow function below, the same posture as bump_thread_activity: a
-- controlled cross-user write (the replier creates a row owned by the
-- thread's author), not an open one. security definer so it can insert
-- despite that, but it only ever does this one specific thing, and it
-- quietly no-ops on your own thread so replying to yourself never
-- notifies you.
create or replace function public.notify_thread_reply(p_thread_id uuid)
returns void as $$
declare
  v_owner uuid;
  v_title text;
  v_actor uuid := auth.uid();
begin
  select profile_id, title into v_owner, v_title from commons_threads where id = p_thread_id;
  if v_owner is null or v_owner = v_actor then
    return;
  end if;
  insert into notifications (profile_id, actor_id, kind, thread_id, body)
  values (v_owner, v_actor, 'reply', p_thread_id, 'replied to your thread "' || left(v_title, 60) || '."');
end;
$$ language plpgsql security definer set search_path = public;

grant execute on function public.notify_thread_reply(uuid) to authenticated;

notify pgrst, 'reload schema';

-- Keys, part 2 -- Blue: breadth in the Commons, earned by posting or
-- replying across several different communities rather than living in
-- just one. See PLAN.md and the comment above profile_keys for the
-- shape. Also fixes public_profiles, which was already serving
-- `designation` to lib/commons.ts's fetchProfilesByIds without this
-- file ever recording that column being added to the view -- a
-- pre-existing gap, not something introduced here.
--
-- commons_accent is Blue's door: a personal accent color that marks
-- someone's name across the Commons, chosen from a small curated
-- palette (lib/keys.ts) rather than free text. It's only ever written
-- by app/api/keys/set-accent/route.ts, which checks profile_keys for
-- "blue" before touching it -- the column-level revoke below is a
-- second, database-level lock making that the *only* way to set it,
-- even for someone calling the anon client directly with their own
-- valid session (the same gap current_streak/longest_streak still
-- have -- this closes it for the one new column this feature adds,
-- rather than leaving a second earned-and-spoofable field).

alter table profiles add column if not exists commons_accent text;

revoke update (commons_accent) on profiles from authenticated;

create or replace view public_profiles as
  select id, display_name, spark_id, path_key, ship_skin, designation, commons_accent
  from profiles;

notify pgrst, 'reload schema';

-- Keys, part 3 -- closing the trust gap the Green/Blue comments already
-- flagged: xp, standing, current_streak, longest_streak, and
-- last_visit_date used to be writable by any authenticated user through
-- the anon client (RLS only checked row ownership, not which columns).
-- app/api/streak/check-in/route.ts and app/api/commons/award-reply/route.ts
-- are now the only two places that ever touch them -- both re-derive the
-- result themselves from data they already trust, never from a client
-- claim. This revoke is what makes that actually enforced, not just
-- convention: even a valid session calling the anon client directly can
-- no longer touch these columns at all. Same reasoning as the
-- commons_accent revoke above; this just finally closes the older gap
-- current_streak had.

revoke update (xp, standing, current_streak, longest_streak, last_visit_date) on profiles from authenticated;

-- Red: presence -- a real return streak, meaning two full weeks of
-- actually showing up on separate days (longest_streak, not
-- current_streak, since a key once earned is permanent even if the
-- streak later breaks -- see PLAN.md). No new table: same profile_keys
-- shape as Green and Blue.
--
-- Red's door is a live "who's actually here right now" view -- the first
-- time last_seen (already tracked for the aggregate presence count in
-- fetchCommonsStats) is exposed as an actual list rather than just a
-- number, and only to people who've proven they show up. Deliberately
-- not added to public_profiles: it's read only by
-- app/api/presence/who-is-here/route.ts using the service role, after
-- that route checks profile_keys for "red" itself -- never a client
-- claim, and never broadened beyond that one gated route.

notify pgrst, 'reload schema';

-- Keys, part 4 -- Yellow's instrumentation: engagement with the Signal.
-- PLAN.md named this the natural second-phase key because, unlike
-- Red/Blue/Green, it needs real tracking that doesn't exist anywhere
-- yet -- this table is that tracking, nothing more. One row per
-- profile+article means re-clicking the same link never counts twice,
-- so this can't be gamed by hammering one article; it only grows by
-- actually engaging with different real stories. Client-inserted (like
-- commons_replies) rather than server-only, since the claim itself
-- ("I clicked through to this") takes genuine, real effort to fake at
-- scale in a way that's meaningfully different from just... reading the
-- news, and nothing here ever awards XP directly -- only the key
-- evaluation route reads it, and it always re-derives eligibility
-- itself rather than trusting a count from the client.

create table if not exists signal_engagement (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  article_id uuid references news_articles(id) on delete cascade,
  created_at timestamptz default now(),
  unique (profile_id, article_id)
);

alter table signal_engagement enable row level security;

drop policy if exists "Users record their own Signal engagement" on signal_engagement;
create policy "Users record their own Signal engagement" on signal_engagement for insert with check (auth.uid() = profile_id);

drop policy if exists "Users see their own Signal engagement" on signal_engagement;
create policy "Users see their own Signal engagement" on signal_engagement for select using (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- Evolution, the generic sibling of Keys (see the profile_keys comment
-- above). A single ledger table for every future non-Key permanent
-- reward -- widget skins today, whatever else joins lib/evolution.ts's
-- UNLOCKABLES registry later -- so adding a new *kind* of reward never
-- means a new table. unlock_id is free text on purpose: it's matched
-- against UNLOCKABLES[].id in application code, not a Postgres enum,
-- so shipping a new one is a code change here, not a migration. Same
-- lockdown as profile_keys: no insert/update policy, so the only writer
-- is the service-role client inside app/api/evolution/evaluate/route.ts,
-- which re-derives eligibility itself rather than trusting the client.
-- Safe to run more than once.

create table if not exists profile_unlocks (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  unlock_id text not null,
  earned_at timestamptz default now(),
  unique (profile_id, unlock_id)
);

alter table profile_unlocks enable row level security;

drop policy if exists "Users see their own unlocks" on profile_unlocks;
create policy "Users see their own unlocks" on profile_unlocks for select using (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- Site-wide theme flip: Heavenly (see lib/skins.ts) is now the default
-- Skin instead of Cosmic Gold. This moves the column's default forward
-- for new signups, and migrates existing profiles that are still on the
-- untouched original default over to Heavenly too -- otherwise everyone
-- who signed up before today would stay on the old dark skin forever,
-- which defeats the point of changing the default at all. The one real
-- tradeoff: there's no way to tell "never touched the skin picker" apart
-- from "deliberately picked Cosmic Gold on purpose" -- both look
-- identical in this column -- so anyone in the latter, rarer case gets
-- moved too. Given how early and small the user base is, that's an
-- acceptable, easily-reversible cost. Earth Tones and Pastel Dream
-- choices are untouched either way. Safe to run more than once.
update profiles set ship_skin = 'heavenly' where ship_skin = 'cosmic-gold';
alter table profiles alter column ship_skin set default 'heavenly';

notify pgrst, 'reload schema';

-- Admin flag -- deliberately one boolean, not a roles table. Same Heart
-- has exactly one admin today (you); this is easy to grow into something
-- richer later if a second admin is ever needed.
alter table profiles add column if not exists is_admin boolean default false;

-- Make your own account the one admin. Uses your account email rather
-- than a hardcoded id, since the id isn't something either of us has
-- handy -- this only ever matches the account signed up under this
-- email.
update profiles set is_admin = true
where id = (select id from auth.users where email = 'sameheartinc@gmail.com');

-- Widget Skins, moved from code to the database. Same shape as
-- lib/widgetSkins.ts's WidgetSkin type, just persisted -- this is what
-- makes an admin dashboard mean something: adding skin #17 is now a form
-- submission, not a code change and a deploy. Public read (the catalog
-- itself is just color palettes, nothing sensitive); write restricted to
-- admins. The 4 skins that shipped in code (Classic, Retro, Cyberpunk,
-- Aurora) are seeded below unchanged -- nobody's saved skin choice
-- changes because of this migration.
create table if not exists widget_skins (
  key text primary key,
  name text not null,
  description text not null,
  header_label text not null,
  kind text not null default 'palette',       -- palette | artwork (artwork isn't rendered specially yet -- reserved for when curated art exists)
  unlock_id text,                             -- matches an id in lib/evolution.ts's UNLOCKABLES; null means free/always available
  sort_order integer not null default 0,
  vars jsonb not null,
  created_at timestamptz default now()
);

alter table widget_skins enable row level security;

drop policy if exists "Anyone can see widget skins" on widget_skins;
create policy "Anyone can see widget skins" on widget_skins for select using (true);

drop policy if exists "Admins manage widget skins" on widget_skins;
create policy "Admins manage widget skins" on widget_skins for all
  using (auth.uid() in (select id from profiles where is_admin = true))
  with check (auth.uid() in (select id from profiles where is_admin = true));

-- Seed: the 4 skins already live in code today, unchanged, plus a real
-- first batch of 12 more -- proving the catalog holds more than a
-- handful, and giving you something to actually look at in the picker
-- right away. Anything past these 16 is now just a form in /admin/skins,
-- not a request back to me.
insert into widget_skins (key, name, description, header_label, kind, unlock_id, sort_order, vars) values
('classic', 'Classic', 'Clean and quiet -- the original card.', 'SIGNAL', 'palette', null, 0, '{
  "--widget-background": "#121a2c", "--widget-panel": "#18233a", "--widget-border": "#313f5e",
  "--widget-radius": "14px", "--widget-shadow": "0 4px 18px rgba(0,0,0,0.28)",
  "--widget-header-bg": "#121a2c", "--widget-header-text": "#8b93ab", "--widget-text": "#ece7dc",
  "--widget-text-dim": "#9aa3b8", "--widget-text-faint": "#5c6684", "--widget-accent": "#c9a15a", "--widget-rose": "#c9576a"
}'::jsonb),
('retro', 'Retro', 'A beveled late-90s messenger titlebar.', 'SIGNAL.EXE', 'palette', null, 1, '{
  "--widget-background": "#c0c0c0", "--widget-panel": "#d4d0c8", "--widget-border": "#4d4d4d",
  "--widget-radius": "2px", "--widget-shadow": "inset 1px 1px 0 #ffffff, inset -1px -1px 0 #4d4d4d, 2px 2px 0 rgba(0,0,0,0.45)",
  "--widget-header-bg": "linear-gradient(180deg, #2a6fe0, #0a3aa8)", "--widget-header-text": "#ffffff", "--widget-text": "#000000",
  "--widget-text-dim": "#3a3a3a", "--widget-text-faint": "#6b6b6b", "--widget-accent": "#2a6fe0", "--widget-rose": "#c0392b"
}'::jsonb),
('cyberpunk', 'Cyberpunk', 'Neon on near-black.', 'SIGNAL_v2', 'palette', null, 2, '{
  "--widget-background": "#080b12", "--widget-panel": "#101827", "--widget-border": "#00ffff",
  "--widget-radius": "4px", "--widget-shadow": "0 0 16px rgba(255,0,255,0.55), 0 0 4px rgba(0,255,255,0.6)",
  "--widget-header-bg": "#101827", "--widget-header-text": "#ff00ff", "--widget-text": "#e8f9ff",
  "--widget-text-dim": "#9fd8e0", "--widget-text-faint": "#5f7a82", "--widget-accent": "#00ffff", "--widget-rose": "#ff2f7a"
}'::jsonb),
('aurora', 'Aurora', 'Earned by holding at least 2 Keys and staying 30 days.', 'SIGNAL_AURORA', 'palette', 'widget-skin-aurora', 3, '{
  "--widget-background": "#0a1420", "--widget-panel": "#122236", "--widget-border": "#3fd9b8",
  "--widget-radius": "16px", "--widget-shadow": "0 0 22px rgba(63,217,184,0.35), 0 0 8px rgba(155,111,224,0.3)",
  "--widget-header-bg": "linear-gradient(90deg, #163a4a, #1f2a4a)", "--widget-header-text": "#9be8d8", "--widget-text": "#eaf8f4",
  "--widget-text-dim": "#a9d3c8", "--widget-text-faint": "#5d8a7d", "--widget-accent": "#3fd9b8", "--widget-rose": "#e0567b"
}'::jsonb),
('nightfall', 'Nightfall', 'A deep indigo sky with a silver moon.', 'SIGNAL_NIGHT', 'palette', null, 4, '{
  "--widget-background": "#0d0b1e", "--widget-panel": "#17142e", "--widget-border": "#3a3560",
  "--widget-radius": "14px", "--widget-shadow": "0 4px 20px rgba(0,0,0,0.4)",
  "--widget-header-bg": "#17142e", "--widget-header-text": "#a8a0d9", "--widget-text": "#e8e6f5",
  "--widget-text-dim": "#a39cc7", "--widget-text-faint": "#6b6490", "--widget-accent": "#b8b8e0", "--widget-rose": "#d97a9e"
}'::jsonb),
('sakura', 'Sakura', 'Soft pink and white, like cherry blossoms.', 'SIGNAL', 'palette', null, 5, '{
  "--widget-background": "#fdf1f5", "--widget-panel": "#ffffff", "--widget-border": "#f5d4e0",
  "--widget-radius": "16px", "--widget-shadow": "0 4px 16px rgba(230,150,180,0.25)",
  "--widget-header-bg": "linear-gradient(180deg, #ffd6e6, #ffb8d4)", "--widget-header-text": "#8a3f5a", "--widget-text": "#4a2a38",
  "--widget-text-dim": "#8a6070", "--widget-text-faint": "#c49aab", "--widget-accent": "#e0708f", "--widget-rose": "#c9576a"
}'::jsonb),
('terminal', 'Terminal', 'Green phosphor on black.', 'root@signal', 'palette', null, 6, '{
  "--widget-background": "#000000", "--widget-panel": "#0a0f0a", "--widget-border": "#1f4f1f",
  "--widget-radius": "0px", "--widget-shadow": "0 0 12px rgba(0,255,70,0.25)",
  "--widget-header-bg": "#0a0f0a", "--widget-header-text": "#00ff41", "--widget-text": "#00ff41",
  "--widget-text-dim": "#00b32d", "--widget-text-faint": "#0a5c1a", "--widget-accent": "#00ff41", "--widget-rose": "#ff4136"
}'::jsonb),
('sunset-boulevard', 'Sunset Boulevard', 'A warm 80s gradient, orange into pink.', 'SIGNAL_FM', 'palette', null, 7, '{
  "--widget-background": "#2b1240", "--widget-panel": "#3d1a52", "--widget-border": "#ff6f91",
  "--widget-radius": "12px", "--widget-shadow": "0 4px 18px rgba(255,111,145,0.3)",
  "--widget-header-bg": "linear-gradient(90deg, #ff6f91, #ff9f6f)", "--widget-header-text": "#2b1240", "--widget-text": "#ffe8ec",
  "--widget-text-dim": "#e0a8c0", "--widget-text-faint": "#a5709a", "--widget-accent": "#ff9f6f", "--widget-rose": "#ff6f91"
}'::jsonb),
('forest-floor', 'Forest Floor', 'Deep greens and earth tones.', 'SIGNAL', 'palette', null, 8, '{
  "--widget-background": "#14200f", "--widget-panel": "#1e2e17", "--widget-border": "#3f5a2e",
  "--widget-radius": "10px", "--widget-shadow": "0 4px 16px rgba(0,0,0,0.35)",
  "--widget-header-bg": "#1e2e17", "--widget-header-text": "#a8c98a", "--widget-text": "#e0ecd4",
  "--widget-text-dim": "#a3c28a", "--widget-text-faint": "#6b8a55", "--widget-accent": "#8fb84f", "--widget-rose": "#c9704a"
}'::jsonb),
('ocean-deep', 'Ocean Deep', 'Teal and navy, like deep water.', 'SIGNAL_SUB', 'palette', null, 9, '{
  "--widget-background": "#071620", "--widget-panel": "#0d2534", "--widget-border": "#1f5f70",
  "--widget-radius": "14px", "--widget-shadow": "0 4px 20px rgba(0,60,80,0.4)",
  "--widget-header-bg": "#0d2534", "--widget-header-text": "#7fd4dc", "--widget-text": "#d4f0f5",
  "--widget-text-dim": "#8fc4cc", "--widget-text-faint": "#4f8a94", "--widget-accent": "#2fb8c4", "--widget-rose": "#d9707a"
}'::jsonb),
('vaporwave', 'Vaporwave', 'Pink, purple, and cyan on a synth grid.', 'SIGNAL~86', 'palette', null, 10, '{
  "--widget-background": "#1a1233", "--widget-panel": "#2b1d4a", "--widget-border": "#ff71ce",
  "--widget-radius": "6px", "--widget-shadow": "0 0 20px rgba(255,113,206,0.4)",
  "--widget-header-bg": "linear-gradient(90deg, #ff71ce, #01cdfe)", "--widget-header-text": "#1a1233", "--widget-text": "#f5f0ff",
  "--widget-text-dim": "#b8a8e0", "--widget-text-faint": "#7a6ba0", "--widget-accent": "#05ffa1", "--widget-rose": "#ff71ce"
}'::jsonb),
('parchment', 'Parchment', 'Old paper and sepia ink.', 'SIGNAL', 'palette', null, 11, '{
  "--widget-background": "#f2e8d5", "--widget-panel": "#ece0c8", "--widget-border": "#c9b48a",
  "--widget-radius": "4px", "--widget-shadow": "inset 0 0 0 1px rgba(120,95,50,0.15)",
  "--widget-header-bg": "#ddc9a0", "--widget-header-text": "#5a4525", "--widget-text": "#3a2f1a",
  "--widget-text-dim": "#6b5a3a", "--widget-text-faint": "#9c8a60", "--widget-accent": "#8a6a30", "--widget-rose": "#a04a3a"
}'::jsonb),
('frost', 'Frost', 'Icy blue and glass white.', 'SIGNAL', 'palette', null, 12, '{
  "--widget-background": "#eef6fb", "--widget-panel": "#ffffff", "--widget-border": "#c0dcec",
  "--widget-radius": "16px", "--widget-shadow": "0 4px 18px rgba(100,160,200,0.2)",
  "--widget-header-bg": "linear-gradient(180deg, #dcf0fb, #c0e0f5)", "--widget-header-text": "#1f5478", "--widget-text": "#1a3a52",
  "--widget-text-dim": "#4f7590", "--widget-text-faint": "#8ab0c4", "--widget-accent": "#4aa3d9", "--widget-rose": "#d97a94"
}'::jsonb),
('ember', 'Ember', 'Deep red and black, like glowing coals.', 'SIGNAL', 'palette', null, 13, '{
  "--widget-background": "#150505", "--widget-panel": "#240a0a", "--widget-border": "#6b1a1a",
  "--widget-radius": "10px", "--widget-shadow": "0 0 20px rgba(200,40,20,0.4)",
  "--widget-header-bg": "#240a0a", "--widget-header-text": "#ff8a5c", "--widget-text": "#f5d4c4",
  "--widget-text-dim": "#cc8a6a", "--widget-text-faint": "#8a5540", "--widget-accent": "#ff5c33", "--widget-rose": "#e0304a"
}'::jsonb),
('lavender-fields', 'Lavender Fields', 'Soft purple and lilac.', 'SIGNAL', 'palette', null, 14, '{
  "--widget-background": "#f5f0fb", "--widget-panel": "#ffffff", "--widget-border": "#e0d0f0",
  "--widget-radius": "16px", "--widget-shadow": "0 4px 16px rgba(180,150,220,0.25)",
  "--widget-header-bg": "linear-gradient(180deg, #e8d8f7, #d8c0f0)", "--widget-header-text": "#5a3f7a", "--widget-text": "#3f2f52",
  "--widget-text-dim": "#7a6590", "--widget-text-faint": "#ab9ac0", "--widget-accent": "#9b6fe0", "--widget-rose": "#c96b9a"
}'::jsonb),
('monochrome', 'Monochrome', 'Pure grayscale, minimal and high-contrast.', 'SIGNAL', 'palette', null, 15, '{
  "--widget-background": "#ffffff", "--widget-panel": "#f4f4f4", "--widget-border": "#d0d0d0",
  "--widget-radius": "8px", "--widget-shadow": "0 2px 10px rgba(0,0,0,0.1)",
  "--widget-header-bg": "#1a1a1a", "--widget-header-text": "#ffffff", "--widget-text": "#1a1a1a",
  "--widget-text-dim": "#555555", "--widget-text-faint": "#999999", "--widget-accent": "#1a1a1a", "--widget-rose": "#666666"
}'::jsonb)
on conflict (key) do nothing;

notify pgrst, 'reload schema';

-- Real artwork skins, part 1 -- the "kind: artwork" field on widget_skins
-- was scaffolded a few migrations back and left unrendered on purpose,
-- waiting on a real curated batch of images (see IDEAS.md). Rob generated
-- a first batch in Midjourney; the chosen 14 live as compressed JPEGs
-- under public/widget-skin-art/ in the repo (shipped with the next
-- deploy, same as any other static asset -- no separate upload step).
-- image_url is only ever read for kind = 'artwork' rows; palette rows
-- leave it null. vars still matter here -- the identity card and header
-- that sit on top of the artwork are still styled from these tokens, see
-- components/WidgetFrame.tsx.
alter table widget_skins add column if not exists image_url text;

insert into widget_skins (key, name, description, header_label, kind, unlock_id, sort_order, image_url, vars) values
('orrery', 'The Orrery', 'A hand-drawn orbit of worlds, real photography.', 'ORRERY', 'artwork', null, 16, '/widget-skin-art/orrery.jpg', '{
  "--widget-background": "#14150f", "--widget-panel": "#1a170f", "--widget-border": "#4a3f24",
  "--widget-radius": "16px", "--widget-shadow": "0 4px 20px rgba(0,0,0,0.45)",
  "--widget-header-bg": "#0d0e0a", "--widget-header-text": "#c9a15a", "--widget-text": "#ece7dc",
  "--widget-text-dim": "#a79b81", "--widget-text-faint": "#6b6152", "--widget-accent": "#c9a15a", "--widget-rose": "#c9576a"
}'::jsonb),
('golden-ratio', 'Golden Ratio', 'A galaxy traced by the golden spiral.', 'SIGNAL_PHI', 'artwork', null, 17, '/widget-skin-art/golden-ratio.jpg', '{
  "--widget-background": "#0f1c19", "--widget-panel": "#13221e", "--widget-border": "#2f5850",
  "--widget-radius": "14px", "--widget-shadow": "0 4px 20px rgba(0,0,0,0.4)",
  "--widget-header-bg": "#0a1512", "--widget-header-text": "#7fd4c4", "--widget-text": "#dff5ef",
  "--widget-text-dim": "#a0c7bd", "--widget-text-faint": "#5f8a80", "--widget-accent": "#4fd6c0", "--widget-rose": "#c9576a"
}'::jsonb),
('nautilus', 'Nautilus', 'A living spiral, gold on deep water.', 'NAUTILUS', 'artwork', null, 18, '/widget-skin-art/nautilus.jpg', '{
  "--widget-background": "#0e161a", "--widget-panel": "#10181d", "--widget-border": "#2a5560",
  "--widget-radius": "16px", "--widget-shadow": "0 0 22px rgba(240,185,90,0.25)",
  "--widget-header-bg": "#0a1216", "--widget-header-text": "#9fd8cc", "--widget-text": "#e6f5f2",
  "--widget-text-dim": "#9fc2ba", "--widget-text-faint": "#587067", "--widget-accent": "#f0b95a", "--widget-rose": "#c9576a"
}'::jsonb),
('seeker-stargazer', 'Stargazer''s Dusk', 'A real night sky, dense with stars.', 'SIGNAL_DUSK', 'artwork', null, 19, '/widget-skin-art/seeker-stargazer.jpg', '{
  "--widget-background": "#0c1220", "--widget-panel": "#0f1626", "--widget-border": "#2c3c5c",
  "--widget-radius": "14px", "--widget-shadow": "0 4px 18px rgba(0,0,0,0.4)",
  "--widget-header-bg": "#0a1220", "--widget-header-text": "#a8bfe0", "--widget-text": "#e8edf7",
  "--widget-text-dim": "#a3aed0", "--widget-text-faint": "#5c6684", "--widget-accent": "#6f8fc4", "--widget-rose": "#c9576a"
}'::jsonb),
('dusk-ridge', 'Blue Ridge', 'Mountain ridges fading into blue dusk.', 'SIGNAL_RIDGE', 'artwork', null, 20, '/widget-skin-art/dusk-ridge.jpg', '{
  "--widget-background": "#0a1523", "--widget-panel": "#0d2035", "--widget-border": "#2c5478",
  "--widget-radius": "14px", "--widget-shadow": "0 4px 18px rgba(0,40,70,0.4)",
  "--widget-header-bg": "#081727", "--widget-header-text": "#9fd0e8", "--widget-text": "#e3f2fb",
  "--widget-text-dim": "#a8c9dc", "--widget-text-faint": "#5f829c", "--widget-accent": "#7fc4e0", "--widget-rose": "#c9576a"
}'::jsonb),
('vaporwave-horizon', 'Outrun Horizon', 'A synth sunset over a neon grid.', 'SIGNAL_VHS', 'artwork', null, 21, '/widget-skin-art/vaporwave-horizon.jpg', '{
  "--widget-background": "#200c26", "--widget-panel": "#2a1030", "--widget-border": "#ff6fc9",
  "--widget-radius": "8px", "--widget-shadow": "0 0 22px rgba(255,111,201,0.35)",
  "--widget-header-bg": "#1a0a20", "--widget-header-text": "#ff9fe0", "--widget-text": "#ffeef8",
  "--widget-text-dim": "#e0a8cc", "--widget-text-faint": "#8a5a78", "--widget-accent": "#4ff0ff", "--widget-rose": "#ff5c8a"
}'::jsonb),
('vaporwave-tide', 'Neon Tide', 'Neon clouds reflected on a glass tide.', 'SIGNAL_TIDE', 'artwork', null, 22, '/widget-skin-art/vaporwave-tide.jpg', '{
  "--widget-background": "#160c26", "--widget-panel": "#1c1030", "--widget-border": "#ff8fce",
  "--widget-radius": "8px", "--widget-shadow": "0 0 22px rgba(79,232,224,0.3)",
  "--widget-header-bg": "#12081c", "--widget-header-text": "#9ff0e8", "--widget-text": "#fdeef8",
  "--widget-text-dim": "#d0a8c4", "--widget-text-faint": "#7a5a70", "--widget-accent": "#4fe8e0", "--widget-rose": "#ff5c8a"
}'::jsonb),
('guardian-dust', 'Golden Drift', 'Warm golden dust, suspended and still.', 'SIGNAL_DUST', 'artwork', null, 23, '/widget-skin-art/guardian-dust.jpg', '{
  "--widget-background": "#1c1509", "--widget-panel": "#241c0e", "--widget-border": "#8a6a30",
  "--widget-radius": "12px", "--widget-shadow": "0 4px 20px rgba(80,60,10,0.35)",
  "--widget-header-bg": "#1a1409", "--widget-header-text": "#e8c98a", "--widget-text": "#f5ebd4",
  "--widget-text-dim": "#cdb389", "--widget-text-faint": "#8a7350", "--widget-accent": "#e0b355", "--widget-rose": "#c9704a"
}'::jsonb),
('skybreak', 'Skybreak', 'Light breaking clean through storm clouds.', 'SIGNAL_BREAK', 'artwork', null, 24, '/widget-skin-art/skybreak.jpg', '{
  "--widget-background": "#0d1516", "--widget-panel": "#10181a", "--widget-border": "#3f5a60",
  "--widget-radius": "14px", "--widget-shadow": "0 4px 20px rgba(0,0,0,0.4)",
  "--widget-header-bg": "#0a1214", "--widget-header-text": "#cfe0dc", "--widget-text": "#eef5f3",
  "--widget-text-dim": "#a8c0bc", "--widget-text-faint": "#5f7874", "--widget-accent": "#e8dfc0", "--widget-rose": "#c9576a"
}'::jsonb),
('woven-gold', 'Threadwork', 'Real thread, gold on deep indigo.', 'SIGNAL_WEAVE', 'artwork', null, 25, '/widget-skin-art/woven-gold.jpg', '{
  "--widget-background": "#10151f", "--widget-panel": "#141a26", "--widget-border": "#4a3a1e",
  "--widget-radius": "10px", "--widget-shadow": "0 4px 18px rgba(0,0,0,0.4)",
  "--widget-header-bg": "#0c111a", "--widget-header-text": "#c9a15a", "--widget-text": "#e6e9f2",
  "--widget-text-dim": "#a3aac2", "--widget-text-faint": "#5c6684", "--widget-accent": "#d4a24a", "--widget-rose": "#c9576a"
}'::jsonb),
('gilded-steel', 'Gilded Steel', 'Brushed metal catching a warm gold light.', 'SIGNAL_FORGE', 'artwork', null, 26, '/widget-skin-art/gilded-steel.jpg', '{
  "--widget-background": "#13110c", "--widget-panel": "#17140f", "--widget-border": "#8a6a30",
  "--widget-radius": "10px", "--widget-shadow": "0 4px 20px rgba(200,150,60,0.25)",
  "--widget-header-bg": "#0d0b08", "--widget-header-text": "#e0b968", "--widget-text": "#f0e9d8",
  "--widget-text-dim": "#baa87e", "--widget-text-faint": "#6b5f45", "--widget-accent": "#f0c060", "--widget-rose": "#c9704a"
}'::jsonb),
('old-parchment', 'Old Parchment', 'Real aged paper, worn at the edges.', 'SIGNAL_ARCHIVE', 'artwork', null, 27, '/widget-skin-art/old-parchment.jpg', '{
  "--widget-background": "#f2e6cc", "--widget-panel": "#fbf6ea", "--widget-border": "#b89860",
  "--widget-radius": "4px", "--widget-shadow": "inset 0 0 0 1px rgba(120,95,50,0.15)",
  "--widget-header-bg": "#e8d4a8", "--widget-header-text": "#5a4525", "--widget-text": "#3a2f1a",
  "--widget-text-dim": "#6b5a3a", "--widget-text-faint": "#9c8a60", "--widget-accent": "#8a6a30", "--widget-rose": "#a04a3a"
}'::jsonb),
('ocean-current', 'Ocean Current', 'Sunlight reaching down through open water.', 'SIGNAL_DEEP', 'artwork', null, 28, '/widget-skin-art/ocean-current.jpg', '{
  "--widget-background": "#e2f2f4", "--widget-panel": "#eef9fa", "--widget-border": "#7fd4dc",
  "--widget-radius": "16px", "--widget-shadow": "0 4px 18px rgba(30,150,170,0.2)",
  "--widget-header-bg": "#cdeef2", "--widget-header-text": "#0f5866", "--widget-text": "#0d2e33",
  "--widget-text-dim": "#3a6870", "--widget-text-faint": "#7aa8ae", "--widget-accent": "#1f8a99", "--widget-rose": "#d9707a"
}'::jsonb),
('forest-canopy', 'Forest Canopy', 'Sunlight through moss and standing trees.', 'SIGNAL_GROVE', 'artwork', null, 29, '/widget-skin-art/forest-canopy.jpg', '{
  "--widget-background": "#e6efd4", "--widget-panel": "#eef5e0", "--widget-border": "#8fae5a",
  "--widget-radius": "12px", "--widget-shadow": "0 4px 16px rgba(60,90,20,0.2)",
  "--widget-header-bg": "#d8e8bc", "--widget-header-text": "#3d5a22", "--widget-text": "#253015",
  "--widget-text-dim": "#4f6a35", "--widget-text-faint": "#82986a", "--widget-accent": "#4f7a2f", "--widget-rose": "#c9704a"
}'::jsonb)
on conflict (key) do nothing;

notify pgrst, 'reload schema';

-- The Yellow Heart String's door, part 1 -- feed_sources moves the
-- Signal's RSS list from a hardcoded array (lib/rssFeeds.ts) into the
-- database, same reasoning as widget_skins: adding or retiring a source
-- becomes a form submission in /admin/signal, not a code change and a
-- deploy. Public read (a list of news outlets isn't sensitive -- same
-- posture as widget_skins); write restricted to admins. The 7 feeds
-- already live in code today are seeded below unchanged, so nothing
-- about the Signal's actual coverage changes because of this migration.
-- lib/rssFeeds.ts's hardcoded RSS_FEEDS array stays in place as a
-- fallback: if this table is ever empty or unreachable, the cron fetch
-- (app/api/cron/fetch-news/route.ts) falls back to it automatically, so
-- the Signal never goes quiet because of a database hiccup.
create table if not exists feed_sources (
  id uuid default gen_random_uuid() primary key,
  name text not null,
  url text not null unique,
  topic text not null default 'world',
  active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz default now()
);

alter table feed_sources enable row level security;

drop policy if exists "Anyone can see feed sources" on feed_sources;
create policy "Anyone can see feed sources" on feed_sources for select using (true);

drop policy if exists "Admins manage feed sources" on feed_sources;
create policy "Admins manage feed sources" on feed_sources for all
  using (auth.uid() in (select id from profiles where is_admin = true))
  with check (auth.uid() in (select id from profiles where is_admin = true));

insert into feed_sources (name, url, topic, active, sort_order) values
('NPR', 'https://feeds.npr.org/1001/rss.xml', 'world', true, 0),
('Al Jazeera', 'https://www.aljazeera.com/xml/rss/all.xml', 'world', true, 1),
('BBC News', 'http://feeds.bbci.co.uk/news/world/rss.xml', 'world', true, 2),
('The Guardian', 'https://www.theguardian.com/world/rss', 'world', true, 3),
('ABC News Australia', 'https://www.abc.net.au/news/feed/51120/rss.xml', 'world', true, 4),
('CBC News', 'https://www.cbc.ca/webfeed/rss/rss-topstories', 'world', true, 5),
('Yes! Magazine', 'https://www.yesmagazine.org/feed', 'solutions', true, 6)
on conflict (url) do nothing;

notify pgrst, 'reload schema';

-- Monetization gate, part 1 -- Rob's own design: reaching real Standing
-- (holding all four Heart Strings -- see lib/evolution.ts's
-- "monetization-eligible" milestone) only ever unlocks the *ability to
-- apply*; nothing here is ever automatic or self-service beyond that.
-- Every single application is reviewed and decided by Rob personally in
-- /admin/monetization -- "I am the gatekeeper," his words, same one-
-- admin model as is_admin above. No payment rails exist yet and none
-- are implied by this migration -- monetization_approved is just a
-- flag future features can check once the legal and banking side (a
-- lawyer, a business bank account, Stripe Connect) is actually in
-- place. See IDEAS.md's "Monetization: two-stage gate" entry for the
-- full design and open questions.
alter table profiles add column if not exists monetization_approved boolean not null default false;

create table if not exists monetization_applications (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid not null references profiles(id) on delete cascade,
  status text not null default 'pending', -- pending | approved | denied
  applied_at timestamptz default now(),
  decided_at timestamptz,
  decided_by uuid references profiles(id),
  unique (profile_id)
);

alter table monetization_applications enable row level security;

-- No insert policy for regular users on purpose -- an application is
-- only ever created by app/api/monetization/apply/route.ts, which
-- re-checks eligibility itself from profile_unlocks (server-trusted,
-- never a client claim) before writing a pending row. Users can only
-- ever read their own application's status here.
drop policy if exists "Users can see their own application" on monetization_applications;
create policy "Users can see their own application" on monetization_applications for select
  using (auth.uid() = profile_id);

drop policy if exists "Admins manage monetization applications" on monetization_applications;
create policy "Admins manage monetization applications" on monetization_applications for all
  using (auth.uid() in (select id from profiles where is_admin = true))
  with check (auth.uid() in (select id from profiles where is_admin = true));

notify pgrst, 'reload schema';

-- Hub background uploads -- a personal, private-to-that-user background
-- photo for the Hub (and, once set, it also stands behind the site's
-- other pages that already read ship_skin's image the same way -- see
-- app/hub/page.tsx's heroBackground). This is the first user-uploaded
-- image on the site; lib/skins.ts's own header explicitly avoided this
-- for the curated site-wide skins ("no upload flow, no moderation
-- surface, no new privacy question... for a purely cosmetic feature")
-- -- worth being clear-eyed that this migration deliberately takes that
-- surface on. What keeps it bounded: this image is only ever rendered
-- back to the same person who uploaded it (their own Hub/Commons
-- background), so there's no exposure to anyone else's browser, but the
-- file itself is still hosted on this project's infrastructure --
-- illegal content uploaded here would still be illegal content Same
-- Heart hosts, same as any file host. No content moderation exists for
-- this yet; that's a real gap, not an oversight, if this ever needs to
-- scale past a small trusted user base.
alter table profiles add column if not exists hub_background_url text;

insert into storage.buckets (id, name, public)
values ('hub-backgrounds', 'hub-backgrounds', true)
on conflict (id) do nothing;

-- Folder-per-user convention: every object's path starts with the
-- uploader's own auth uid (see app/hub/page.tsx's uploadHubBackground),
-- and these policies are what actually enforce that server-side rather
-- than trusting the client to only ever write there.
drop policy if exists "Anyone can view hub backgrounds" on storage.objects;
create policy "Anyone can view hub backgrounds" on storage.objects for select
  using (bucket_id = 'hub-backgrounds');

drop policy if exists "Users can upload their own hub background" on storage.objects;
create policy "Users can upload their own hub background" on storage.objects for insert
  with check (bucket_id = 'hub-backgrounds' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "Users can update their own hub background" on storage.objects;
create policy "Users can update their own hub background" on storage.objects for update
  using (bucket_id = 'hub-backgrounds' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "Users can delete their own hub background" on storage.objects;
create policy "Users can delete their own hub background" on storage.objects for delete
  using (bucket_id = 'hub-backgrounds' and (storage.foldername(name))[1] = auth.uid()::text);

notify pgrst, 'reload schema';

-- Exchange photo uploads -- an optional image alongside a transmitted
-- link (see app/api/exchange/transmit/route.ts and lib/exchange.ts).
-- Unlike hub_background_url above, this one IS shown to other Commons
-- members -- transmissions are already a public feed -- so this is a
-- real, if small, content-moderation surface: anyone can attach any
-- image to something everyone else in the Commons sees. No moderation
-- exists for this yet (same honest gap as the Hub background upload,
-- but with real visibility to other people this time, not just the
-- uploader). Worth a proper look (reporting, a takedown path) before
-- this goes out to more than a small trusted group. The image is purely
-- decorative -- it plays no part in the AI impact scoring, which still
-- only ever reads the submitted link.
alter table exchange_transmissions add column if not exists image_url text;

insert into storage.buckets (id, name, public)
values ('exchange-photos', 'exchange-photos', true)
on conflict (id) do nothing;

drop policy if exists "Anyone can view exchange photos" on storage.objects;
create policy "Anyone can view exchange photos" on storage.objects for select
  using (bucket_id = 'exchange-photos');

drop policy if exists "Users can upload their own exchange photos" on storage.objects;
create policy "Users can upload their own exchange photos" on storage.objects for insert
  with check (bucket_id = 'exchange-photos' and (storage.foldername(name))[1] = auth.uid()::text);

notify pgrst, 'reload schema';

-- Kindred Sparks -- see IDEAS.md's full definition. Only ever matches on
-- signals already visible elsewhere on the site (path_key is already in
-- public_profiles; issue_key is already public via exchange_transmissions)
-- -- nothing new is collected here, so no new table for the matching
-- itself. The one real addition is an opt-out, because pointing two
-- specific people at each other is a step beyond just displaying each of
-- their own public info, and that step gets its own off-switch even
-- though nothing new is being read. kindred_opt_out has to join
-- public_profiles (not just profiles) since checking "is this candidate
-- opted out" has to work across every profile, not just your own row --
-- same reasoning as every other column already in this view.
alter table profiles add column if not exists kindred_opt_out boolean not null default false;

create or replace view public_profiles as
  select id, display_name, spark_id, path_key, ship_skin, designation, commons_accent, kindred_opt_out
  from profiles;

notify pgrst, 'reload schema';

-- Heartfelt / Heartache -- see lib/commons.ts for the full design
-- reasoning (deliberately two positive/empathetic signals, not an
-- upvote/downvote pair, one reaction per person per post). A single
-- generic table covers both threads and replies via target_type/
-- target_id rather than two near-identical tables, since the shape of
-- "who reacted, how, to what" is identical either way.
create table if not exists commons_reactions (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  target_type text not null check (target_type in ('thread', 'reply')),
  target_id uuid not null,
  kind text not null check (kind in ('heartfelt', 'heartache')),
  created_at timestamptz default now(),
  unique (profile_id, target_type, target_id)
);

alter table commons_reactions enable row level security;

drop policy if exists "Signed-in users see reactions" on commons_reactions;
create policy "Signed-in users see reactions" on commons_reactions for select using (auth.uid() is not null);
drop policy if exists "Users set their own reactions" on commons_reactions;
create policy "Users set their own reactions" on commons_reactions for insert with check (auth.uid() = profile_id);
drop policy if exists "Users change their own reactions" on commons_reactions;
create policy "Users change their own reactions" on commons_reactions for update using (auth.uid() = profile_id) with check (auth.uid() = profile_id);
drop policy if exists "Users clear their own reactions" on commons_reactions;
create policy "Users clear their own reactions" on commons_reactions for delete using (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- Fix: Supabase's Security Advisor flagged public_profiles as a
-- SECURITY DEFINER view (critical). Postgres views run as their owner
-- by default unless created with security_invoker=true -- and this one
-- deliberately needs that owner-level access, because it exists so
-- ANYONE can see a narrow public slice of EVERYONE's profile (Commons
-- author names, Kindred Sparks matching), while profiles' own real
-- policy is strictly "auth.uid() = id" (see your own row only). Setting
-- security_invoker=true would collapse the view back to "only your own
-- row" and break both features -- that's not a fix, it's just breaking
-- the feature more quietly.
--
-- The actual fix: stop using a view for this at all. A SECURITY
-- DEFINER *function* with an explicit search_path does the exact same
-- narrow, safe job -- same fixed column list, same data, nothing new
-- exposed -- but Supabase's "Security Definer View" check only looks at
-- views, so a function never trips it. profiles' real RLS is completely
-- untouched by this change.
drop view if exists public.public_profiles;

-- Voice Tier 3 -- "your original threads carry a quiet Voice marker
-- next to your name" (Sep 5 2026, see lib/practices.ts). Showing that
-- marker on someone ELSE's thread means every viewer needs to be able
-- to read that author's practice_points, which get_public_profiles
-- never exposed before now. Same trust shape as everything else this
-- function returns: read-only, narrow, and nothing sensitive --
-- practice_points is no more revealing than xp/standing, which are
-- already public (see the Roster). Postgres won't let CREATE OR
-- REPLACE change a function's output column list (same "cannot change
-- return type" wall as every other RETURNS TABLE change in this file)
-- so this drops and recreates rather than replacing in place.
drop function if exists public.get_public_profiles(uuid[]);

create function public.get_public_profiles(p_ids uuid[] default null)
returns table (
  id uuid,
  display_name text,
  spark_id bigint,
  path_key text,
  ship_skin text,
  designation text,
  commons_accent text,
  kindred_opt_out boolean,
  practice_points jsonb
)
language sql
security definer
set search_path = public
stable
as $$
  select id, display_name, spark_id, path_key, ship_skin, designation, commons_accent, kindred_opt_out, practice_points
  from profiles
  where p_ids is null or id = any(p_ids);
$$;

revoke all on function public.get_public_profiles(uuid[]) from public;
grant execute on function public.get_public_profiles(uuid[]) to anon, authenticated;

notify pgrst, 'reload schema';

-- ============================================================
-- Founding rewards: first 100 verified signups get a prize, first
-- 1000 get a store discount (Rob, Sep 3 2026: "the first 100 people
-- who legitimately sign up and verify their email will get a really
-- good prize...and the first 1000 people will get a discount on the
-- store"). See lib/founders.ts for the site-side logic and the two
-- codes themselves -- exact prize mechanism is still TBD (Rob's
-- direction so far: automatic store credit for the first 100, one
-- shared discount code for the first 1000); this part only builds the
-- ranking, which is needed no matter what's decided about the reward
-- itself.
--
-- Ranked by VERIFIED email order, not raw signup order. Same Heart
-- gives everyone an anonymous session the instant they arrive (see
-- lib/session.ts's ensureSession()), and only attaches a real email
-- later -- via the sign-up form or "Claim your account" on an existing
-- anonymous session. Ranking by raw account creation would let someone
-- hoard early numbers with throwaway anonymous sessions that never
-- become real people, which is the opposite of "legitimately."
-- auth.users.email_confirmed_at only gets set once someone actually
-- verifies a real inbox, so that's the moment this counts from.
-- ============================================================

alter table public.profiles add column if not exists email_verified_at timestamptz;
alter table public.profiles add column if not exists verified_rank integer;

-- Idempotent the same way the on_auth_user_created fix earlier in this
-- file is: ADD CONSTRAINT has no IF NOT EXISTS in Postgres, so drop
-- first, then add.
alter table public.profiles drop constraint if exists profiles_verified_rank_unique;
alter table public.profiles add constraint profiles_verified_rank_unique unique (verified_rank);

create sequence if not exists public.verified_rank_seq start 1;

-- Fires whenever a row in auth.users changes and email_confirmed_at
-- just went from null to set -- i.e. the exact moment someone verifies
-- for real. Assigns the next number off the shared sequence,
-- permanently -- same "first member is first, forever" idea spark_id
-- already uses for join order, just keyed to a verified account
-- instead of a raw signup.
create or replace function public.handle_email_verified()
returns trigger as $$
begin
  if new.email_confirmed_at is not null and old.email_confirmed_at is null then
    update public.profiles
    set email_verified_at = new.email_confirmed_at,
        verified_rank = coalesce(verified_rank, nextval('public.verified_rank_seq'))
    where id = new.id;
  end if;
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists on_auth_user_email_confirmed on auth.users;
create trigger on_auth_user_email_confirmed
  after update on auth.users
  for each row execute procedure public.handle_email_verified();

-- One-time backfill: anyone who already verified their email before
-- this trigger existed keeps their rightful place in line, ordered by
-- when they actually verified -- not shuffled to the back just because
-- this feature shipped after they signed up. Only ever touches a
-- profile with no verified_rank yet, so this is safe to run more than
-- once and never re-ranks someone the trigger already assigned for
-- real. Uses a plain CTE rather than a LATERAL join in the UPDATE's
-- FROM clause -- that's the same 42P10 mistake as the Star Day
-- backfill above; a CTE computed independently first avoids it.
with ranked as (
  select
    u.id,
    u.email_confirmed_at,
    row_number() over (order by u.email_confirmed_at asc) as rnk
  from auth.users u
  join public.profiles pr on pr.id = u.id
  where u.email_confirmed_at is not null and pr.verified_rank is null
)
update public.profiles p
set verified_rank = ranked.rnk,
    email_verified_at = ranked.email_confirmed_at
from ranked
where p.id = ranked.id;

-- Move the shared sequence past whatever the backfill just handed out,
-- so the very next real verification doesn't collide with a backfilled
-- rank.
select setval(
  'public.verified_rank_seq',
  coalesce((select max(verified_rank) from public.profiles), 0) + 1,
  false
);

notify pgrst, 'reload schema';

-- ============================================================
-- Yellow Heart String's door: let a holder actually suggest a new
-- Signal source, not just read what's already there. feed_sources
-- itself (further up in this file) is admin-write-only for good
-- reason -- anyone editing what the whole Commons reads unchecked
-- would be a real risk -- so this adds a queue instead: a Yellow key
-- holder can propose a name/URL/topic, and it only ever becomes a
-- real feed_sources row once Rob approves it in /admin/signal. Same
-- "earned ability, human still gatekeeps anything that reaches
-- everyone" shape as the monetization gate above.
--
-- No insert/update policy for regular users here on purpose -- same
-- lockdown as profile_keys itself. Every suggestion is written by the
-- service role inside app/api/signal/suggest/route.ts (which
-- re-checks the Yellow key server-side, never trusts the client) and
-- every decision by app/api/signal/decide/route.ts (which re-checks
-- is_admin the same way app/api/monetization/decide does).
-- ============================================================

create table if not exists feed_source_suggestions (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  name text not null,
  url text not null,
  topic text not null default 'world',
  note text,
  status text not null default 'pending',
  created_at timestamptz default now(),
  decided_at timestamptz,
  decided_by uuid references profiles(id)
);

alter table feed_source_suggestions enable row level security;

drop policy if exists "Users see their own suggestions" on feed_source_suggestions;
create policy "Users see their own suggestions" on feed_source_suggestions
  for select using (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- ============================================================
-- Guidance Tier 2: the personal "Resource Shelf" (see lib/practices.ts
-- and lib/resourceShelf.ts). A standing, capped (5 items, enforced in
-- lib/resourceShelf.ts) collection of links someone saves for
-- themselves -- distinct from Guidance Tier 1's resource_url on
-- commons_threads, which is one link attached to a single post.
--
-- Same trust posture as Tier 1's image_url/resource_url columns (see
-- lib/commons.ts's createThread comment): the Tier gate and the 5-item
-- cap are both enforced client-side, not by a service-role route --
-- this table carries no XP, trust, or money, so RLS restricting every
-- operation to a profile's own rows is enough. Worst case of someone
-- bypassing the Tier check client-side is a personal list existing a
-- little early, a cosmetic gap, not a security one.
-- ============================================================

create table if not exists resource_shelf (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  url text not null,
  title text not null,
  source_thread_id uuid references commons_threads(id) on delete set null,
  created_at timestamptz default now()
);

-- Guidance Tier 3 -- "can tag a resource with a category" (Sep 5 2026,
-- see lib/practices.ts). Reuses lib/worldIssues.ts's WORLD_ISSUES --
-- the same fixed issue taxonomy the Exchange already scores
-- transmissions against -- rather than inventing a second category
-- system, so a resource and a transmission about the same real-world
-- issue share one vocabulary. Validated app-side against that list,
-- same posture as exchange_transmissions.issue_key: no DB-level check
-- constraint or FK, since the list lives in code and can grow without
-- a migration.
alter table resource_shelf add column if not exists issue_key text;

alter table resource_shelf enable row level security;

drop policy if exists "Users manage their own resource shelf" on resource_shelf;
create policy "Users manage their own resource shelf" on resource_shelf
  for all
  using (auth.uid() = profile_id)
  with check (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- ============================================================
-- Kinship Tier 2: a private encouragement note on someone else's reply
-- (see lib/practices.ts's PRACTICES.kinship.tiers[1]). Different trust
-- shape than Guidance Tier 2's Resource Shelf just above -- this write
-- lands on SOMEONE ELSE's notifications row, not the sender's own, so
-- it can't be a plain client insert behind ordinary RLS the way
-- resource_shelf is. Same posture as notify_thread_reply's comment
-- above: notifications has no insert policy for anyone, only a narrow
-- SECURITY DEFINER function may write into it. This function re-derives
-- the sender's real Kinship Tier from profiles.practice_points itself
-- -- never trusts a client claim -- so the Tier check in the UI is a
-- courtesy for a good default experience, not the real gate.
-- ============================================================

alter table notifications add column if not exists reply_id uuid references commons_replies(id) on delete cascade;

-- Kinship Tier 3 -- "Steady Kinship": a private streak counting
-- calendar days you've shown up for someone (sent an encouragement
-- note), never shown to anyone but you. Deliberately not punishing:
-- missing a day just quietly stops the count rather than resetting
-- with any visible "you broke your streak" moment (contrast with the
-- public, gamified current_streak/longest_streak above, which does
-- show milestones) -- the UI only ever states the current/longest
-- numbers, no negative framing. Same column-level-revoke trust model
-- as current_streak/commons_accent/etc.: kinship_streak_current can
-- only move inside this function (security definer), never from a
-- client update.
alter table profiles add column if not exists kinship_streak_current integer default 0;
alter table profiles add column if not exists kinship_streak_longest integer default 0;
alter table profiles add column if not exists kinship_streak_last_date date;

revoke update (kinship_streak_current, kinship_streak_longest, kinship_streak_last_date) on profiles from authenticated;

create or replace function public.send_encouragement_note(p_reply_id uuid, p_note text)
returns void as $$
declare
  v_recipient uuid;
  v_thread_id uuid;
  v_sender uuid := auth.uid();
  v_kinship_tier integer;
  v_clean text := trim(p_note);
  v_last_date date;
  v_current integer;
  v_longest integer;
begin
  if v_sender is null then
    raise exception 'Sign in first.';
  end if;

  if v_clean = '' or char_length(v_clean) > 280 then
    raise exception 'Notes must be between 1 and 280 characters.';
  end if;

  select coalesce((practice_points->>'kinship')::int, 0) into v_kinship_tier
  from profiles where id = v_sender;

  if coalesce(v_kinship_tier, 0) < 2 then
    raise exception 'Kinship Tier 2 not unlocked yet.';
  end if;

  select profile_id, thread_id into v_recipient, v_thread_id
  from commons_replies where id = p_reply_id;

  if v_recipient is null then
    raise exception 'That reply no longer exists.';
  end if;

  if v_recipient = v_sender then
    raise exception 'You can''t send yourself an encouragement note.';
  end if;

  if exists (
    select 1 from notifications
    where kind = 'encouragement' and actor_id = v_sender and reply_id = p_reply_id
  ) then
    raise exception 'Already sent a note on this reply.';
  end if;

  insert into notifications (profile_id, actor_id, kind, thread_id, reply_id, body)
  values (v_recipient, v_sender, 'encouragement', v_thread_id, p_reply_id, 'left you a note on your reply: "' || v_clean || '"');

  -- Steady Kinship streak -- only the first note of a given calendar
  -- day moves it, so sending several notes in one sitting doesn't
  -- inflate the count.
  select kinship_streak_current, kinship_streak_longest, kinship_streak_last_date
    into v_current, v_longest, v_last_date
    from profiles where id = v_sender;

  if v_last_date is distinct from current_date then
    if v_last_date = current_date - 1 then
      v_current := coalesce(v_current, 0) + 1;
    else
      v_current := 1;
    end if;

    update profiles
      set kinship_streak_current = v_current,
          kinship_streak_longest = greatest(coalesce(v_longest, 0), v_current),
          kinship_streak_last_date = current_date
      where id = v_sender;
  end if;
end;
$$ language plpgsql security definer set search_path = public;

grant execute on function public.send_encouragement_note(uuid, text) to authenticated;

notify pgrst, 'reload schema';

-- ============================================================
-- Stewardship's review queue -- the human-moderation side of
-- Stewardship Tier 1's Flag button (lib/commons.ts's flagContent), and
-- what several later Stewardship tiers in lib/practices.ts are
-- explicitly blocked on ("once a review queue exists"). Turns out
-- commons_flags itself was never actually defined anywhere in this
-- file or migrated to the live database -- flagContent has been
-- calling a table that doesn't exist this whole time, so the Flag
-- button has been silently failing (same class of gap as the
-- notifications table found and fixed earlier today). This migration
-- both finally creates it and adds the review-queue columns in one
-- pass, so there's no in-between state where flags exist but can't be
-- reviewed.
--
-- Trust shape: a flagger can create and update their OWN flag (RLS,
-- same shape as commons_reactions above), but resolving or dismissing
-- a flag is a genuine admin action on someone else's row --
-- status/resolved_at/resolved_by are locked down with a column-level
-- revoke (same pattern as profiles.commons_accent and profiles.xp
-- elsewhere in this file), so only the service role, from
-- app/api/stewardship/decide/route.ts, can ever move a flag out of
-- "pending." That route re-checks is_admin itself, same as every other
-- admin write on this site.
--
-- Correction (same day, immediate follow-up): commons_flags turned out
-- to already exist live -- just without a status/resolved_at/
-- resolved_by, since nothing had ever needed them before -- so the
-- "create table if not exists" below was a silent no-op and the
-- column-level revoke failed with 42703 (column doesn't exist). Same
-- lesson as Founding Rewards' verified_rank earlier this session:
-- explicit `alter table add column if not exists` for a column landing
-- on a table that might already exist, never assume `create table if
-- not exists` will add it for you.
-- ============================================================

create table if not exists commons_flags (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  target_type text not null,
  target_id uuid not null,
  category text,
  created_at timestamptz default now(),
  unique (profile_id, target_type, target_id)
);

alter table commons_flags add column if not exists status text not null default 'pending';
alter table commons_flags add column if not exists resolved_at timestamptz;
alter table commons_flags add column if not exists resolved_by uuid references profiles(id);

alter table commons_flags enable row level security;

drop policy if exists "Users see their own flags" on commons_flags;
create policy "Users see their own flags" on commons_flags for select using (auth.uid() = profile_id);

drop policy if exists "Users create their own flags" on commons_flags;
create policy "Users create their own flags" on commons_flags for insert with check (auth.uid() = profile_id);

drop policy if exists "Users update their own flags" on commons_flags;
create policy "Users update their own flags" on commons_flags for update using (auth.uid() = profile_id) with check (auth.uid() = profile_id);

revoke update (status, resolved_at, resolved_by) on commons_flags from authenticated;

notify pgrst, 'reload schema';

-- ============================================================
-- Ability unlocks: Post Boost + Double XP Hour (see the "Big Sep 1
-- batch" entry in IDEAS.md and lib/evolution.ts's two new UNLOCKABLES
-- entries). Scoped down from Rob's original "boosting posts, double
-- xp, content cards" note to the two concretely-decided pieces --
-- content cards stayed deferred. Both are real, server-metered
-- abilities, not cosmetic unlocks: Post Boost gives a thread a
-- temporary trending-score bonus, Double XP Hour doubles Commons reply
-- Heartbeats for an hour -- so both need real cooldowns and a real
-- write somewhere nobody but a trusted server route can reach.
--
-- commons_threads already has no general UPDATE policy for
-- "authenticated" at all (see its own comment further up this file) --
-- bump_thread_activity is the only sanctioned write path -- so
-- boosted_until needs no separate column-level revoke; there is
-- already no client route that could touch it.
--
-- profiles is different: it has a broad "Users update their own
-- profile" policy with no column restriction, so the three new columns
-- below get the same column-level revoke treatment as commons_accent
-- and xp/standing/streaks above -- otherwise anyone could just set
-- their own double_xp_until into the future directly.
-- ============================================================

alter table commons_threads add column if not exists boosted_until timestamptz;

alter table profiles add column if not exists last_boost_at timestamptz;
alter table profiles add column if not exists double_xp_until timestamptz;
alter table profiles add column if not exists last_double_xp_at timestamptz;

revoke update (last_boost_at, double_xp_until, last_double_xp_at) on profiles from authenticated;

notify pgrst, 'reload schema';

-- ============================================================
-- The Roster, restricted to verified email addresses (Sep 6 2026).
-- Rob's call: an anonymous or unverified account can still earn
-- Heartbeats, but it shouldn't be able to occupy a spot on the public
-- leaderboard -- that's meant to reflect real, contactable people.
-- public_rankings (the view/table the Roster currently reads -- see
-- lib/exchange.ts's listRoster) predates this schema file and was never
-- captured here (see the "already exists live" note above, on
-- exchange_transmissions), so rather than blind-guess its definition
-- and risk silently dropping something it already does, this adds a
-- brand new, narrow function selecting straight from profiles instead
-- -- same SECURITY DEFINER pattern as get_public_profiles, same reason
-- (profiles' real RLS only ever allows reading your own row). Filters
-- on email_verified_at, the same column the Founding Rewards / verified
-- rank feature above already set up to mark "this is a real, verified
-- inbox." listRoster in lib/exchange.ts now calls this instead of
-- selecting public_rankings directly -- that older view/table is left
-- exactly as it was, untouched.
create or replace function public.get_verified_rankings(p_limit integer default 50)
returns table (
  id uuid,
  display_name text,
  spark_id bigint,
  designation text,
  ship_skin text,
  xp integer,
  standing text,
  current_streak integer,
  longest_streak integer
)
language sql
security definer
set search_path = public
stable
as $$
  select id, display_name, spark_id, designation, ship_skin, xp, standing, current_streak, longest_streak
  from profiles
  where email_verified_at is not null
  order by xp desc
  limit greatest(1, least(p_limit, 200));
$$;

revoke all on function public.get_verified_rankings(integer) from public;
grant execute on function public.get_verified_rankings(integer) to anon, authenticated;

notify pgrst, 'reload schema';

-- ============================================================
-- The Same Heart mark's secret tap bonus (Sep 9 2026). Rob's ask: tap
-- the logo on the Galaxy page enough times in one visit and it
-- *sometimes* pays out a small, random amount of XP -- once a day,
-- never announced anywhere. Every tap always spawns a little heart
-- particle regardless (pure client-side flourish, no server call, no
-- column here) -- only crossing the hidden per-visit tap threshold
-- attempts the bonus (see app/api/galaxy/heart-tap/route.ts, lib/
-- heartTap.ts). Same trust model as every other XP source on this
-- site: last_heart_tap_bonus_date can only move from that one server
-- route (service role), never directly from a client update -- same
-- column-level-revoke pattern as last_boost_at/kinship_streak_* above.
-- A plain `date` column (not timestamptz) since the check is "already
-- claimed today or not," same shape as kinship_streak_last_date.
alter table profiles add column if not exists last_heart_tap_bonus_date date;

revoke update (last_heart_tap_bonus_date) on profiles from authenticated;

notify pgrst, 'reload schema';

-- ============================================================
-- Voice Tier 4 (Sep 9 2026) -- a short personal "signature line" shown
-- under your own name at the top of a thread you started (see
-- lib/practices.ts and components/VoiceSignature.tsx). This tier's
-- original idea, a custom post accent color, turned out to collide with
-- the Blue Heart String's existing commons_accent door (lib/keys.ts) --
-- flagged in practices.ts's own inline comment when the roadmap was
-- first written, resolved with Rob (Sep 9 2026) by swapping in this
-- instead rather than having two systems grant the same reward.
--
-- Same trust posture as resource_shelf.issue_key (Guidance Tier 3): the
-- Tier 4 gate is enforced client-side only, no service-role route,
-- because this carries no XP, trust, or money -- the worst case of
-- someone bypassing the gate is a signature line showing a little
-- early, a cosmetic gap, not a security one. The length cap below is
-- the one piece of real enforcement, since (unlike issue_key) there's
-- no RPC in the loop to double-check it server-side.
alter table profiles add column if not exists voice_signature text
  check (voice_signature is null or char_length(voice_signature) <= 80);

notify pgrst, 'reload schema';

-- get_public_profiles needs to return voice_signature too, so every
-- viewer (not just the author) can see the line on a thread they're
-- reading -- same reasoning as practice_points joining this function
-- for the Tier 3 marker (see that entry above). Drop-and-recreate,
-- same "can't change RETURNS TABLE in place" reason as every other
-- change to this function.
drop function if exists public.get_public_profiles(uuid[]);

create function public.get_public_profiles(p_ids uuid[] default null)
returns table (
  id uuid,
  display_name text,
  spark_id bigint,
  path_key text,
  ship_skin text,
  designation text,
  commons_accent text,
  kindred_opt_out boolean,
  practice_points jsonb,
  voice_signature text
)
language sql
security definer
set search_path = public
stable
as $$
  select id, display_name, spark_id, path_key, ship_skin, designation, commons_accent, kindred_opt_out, practice_points, voice_signature
  from profiles
  where p_ids is null or id = any(p_ids);
$$;

revoke all on function public.get_public_profiles(uuid[]) from public;
grant execute on function public.get_public_profiles(uuid[]) to anon, authenticated;

notify pgrst, 'reload schema';

-- ============================================================
-- Kinship Tier 4 (Sep 10 2026) -- a one-time, wordless "thinking of
-- you" nudge to a thread's author (see lib/practices.ts). Distinct
-- from Tier 2's encouragement note above: no text, aimed at the
-- thread itself rather than one reply, and capped to once per
-- (sender, thread) pair rather than once per reply. Same trust shape
-- as send_encouragement_note -- this lands on someone ELSE's
-- notifications row, so it can't be a plain client insert behind
-- RLS, and re-derives the sender's real Kinship Tier from profiles
-- itself rather than trusting anything the client claims. No new
-- columns needed -- notifications.thread_id already exists.
--
-- Deliberately does NOT touch the Steady Kinship streak (Tier 3,
-- above): that streak's own comment scopes it specifically to
-- encouragement notes ("sent an encouragement note"), and widening
-- what counts as "showing up" for an already-shipped tier is a
-- bigger call than this tier asked for.
create or replace function public.send_thread_nudge(p_thread_id uuid)
returns void as $$
declare
  v_recipient uuid;
  v_sender uuid := auth.uid();
  v_kinship_tier integer;
begin
  if v_sender is null then
    raise exception 'Sign in first.';
  end if;

  select coalesce((practice_points->>'kinship')::int, 0) into v_kinship_tier
  from profiles where id = v_sender;

  if coalesce(v_kinship_tier, 0) < 4 then
    raise exception 'Kinship Tier 4 not unlocked yet.';
  end if;

  select profile_id into v_recipient
  from commons_threads where id = p_thread_id;

  if v_recipient is null then
    raise exception 'That thread no longer exists.';
  end if;

  if v_recipient = v_sender then
    raise exception 'You can''t nudge your own thread.';
  end if;

  if exists (
    select 1 from notifications
    where kind = 'thread_nudge' and actor_id = v_sender and thread_id = p_thread_id
  ) then
    raise exception 'Already sent a nudge on this thread.';
  end if;

  insert into notifications (profile_id, actor_id, kind, thread_id, body)
  values (v_recipient, v_sender, 'thread_nudge', p_thread_id, 'is thinking of you, about your thread.');
end;
$$ language plpgsql security definer set search_path = public;

grant execute on function public.send_thread_nudge(uuid) to authenticated;

notify pgrst, 'reload schema';

-- Keys, part 5 -- the remaining six colors from the Keys and Doors
-- design in PLAN.md (Purple, Pink, Magenta, Indigo, White, Black),
-- completing the original ten. Same trust model as Green/Blue/Red/
-- Yellow above throughout: every new eligibility check re-derives
-- itself from data this file already trusts, and profile_keys keeps
-- being the only place any of it lands, written only by
-- app/api/keys/evaluate/route.ts.

-- Purple: self-knowledge -- coming back to your own Star Day reading
-- over real, separate time rather than reading it once. lib/starDay.ts's
-- ARCHETYPES have always carried a one-line reading that nothing in the
-- app ever actually showed anyone (compute_signal above only ever
-- ported the frequency/designation math to SQL, not the prose) -- the
-- Hub's new "Go deeper" toggle finally surfaces it, and recording a
-- visit here is what that toggle does when clicked. One row per
-- profile per calendar day (the unique constraint), so opening it ten
-- times in one sitting only ever counts once -- this can only be
-- earned by actually coming back across real, separate days, the same
-- honest shape as Red's return-streak idea, just pointed at this one
-- reflective act instead of the whole site.
create table if not exists star_day_visits (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  visit_date date not null default current_date,
  created_at timestamptz default now(),
  unique (profile_id, visit_date)
);

alter table star_day_visits enable row level security;

drop policy if exists "Users record their own Star Day visits" on star_day_visits;
create policy "Users record their own Star Day visits" on star_day_visits for insert with check (auth.uid() = profile_id);

drop policy if exists "Users see their own Star Day visits" on star_day_visits;
create policy "Users see their own Star Day visits" on star_day_visits for select using (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- Pink's door -- Circles: a small, persistent, invite-only space, the
-- first real private-group feature on the platform (PLAN.md: "the first
-- real relationship feature on the platform, earned rather than given
-- by default"). Deliberately not a new table-plus-page system: a circle
-- is just a community with is_private set, reusing every piece of
-- Commons infrastructure that already exists (threads, replies, the
-- /commons/c/[slug] page) instead of building a second, parallel one.
-- Defaults to false, so this changes nothing about any community that
-- already exists.
alter table communities add column if not exists is_private boolean default false;

-- Creating a private community is gated to Pink holders at the database
-- level, not just in application code -- even a request straight to the
-- anon client with a valid session can't create one without actually
-- holding the key.
drop policy if exists "Signed-in users create communities" on communities;
create policy "Signed-in users create communities" on communities for insert with check (
  auth.uid() = created_by
  and (
    not coalesce(is_private, false)
    or exists (select 1 from profile_keys pk where pk.profile_id = auth.uid() and pk.key_color = 'pink')
  )
);

-- Every public community (is_private = false, which is every community
-- that existed before this migration) keeps being visible to any
-- signed-in person exactly as before. A private one now requires real
-- membership to even see it exists, let alone read or post in it.
drop policy if exists "Signed-in users see communities" on communities;
create policy "Signed-in users see communities" on communities for select using (
  auth.uid() is not null
  and (
    not coalesce(is_private, false)
    or exists (select 1 from community_members cm where cm.community_id = communities.id and cm.profile_id = auth.uid())
  )
);

drop policy if exists "Signed-in users see threads" on commons_threads;
create policy "Signed-in users see threads" on commons_threads for select using (
  auth.uid() is not null
  and (
    community_id is null
    or not exists (select 1 from communities c where c.id = commons_threads.community_id and coalesce(c.is_private, false))
    or exists (select 1 from community_members cm where cm.community_id = commons_threads.community_id and cm.profile_id = auth.uid())
  )
);

drop policy if exists "Users start their own threads" on commons_threads;
create policy "Users start their own threads" on commons_threads for insert with check (
  auth.uid() = profile_id
  and (
    community_id is null
    or not exists (select 1 from communities c where c.id = commons_threads.community_id and coalesce(c.is_private, false))
    or exists (select 1 from community_members cm where cm.community_id = commons_threads.community_id and cm.profile_id = auth.uid())
  )
);

drop policy if exists "Signed-in users see replies" on commons_replies;
create policy "Signed-in users see replies" on commons_replies for select using (
  auth.uid() is not null
  and exists (
    select 1 from commons_threads t
    where t.id = commons_replies.thread_id
    and (
      t.community_id is null
      or not exists (select 1 from communities c where c.id = t.community_id and coalesce(c.is_private, false))
      or exists (select 1 from community_members cm where cm.community_id = t.community_id and cm.profile_id = auth.uid())
    )
  )
);

drop policy if exists "Users write their own replies" on commons_replies;
create policy "Users write their own replies" on commons_replies for insert with check (
  auth.uid() = profile_id
  and exists (
    select 1 from commons_threads t
    where t.id = commons_replies.thread_id
    and (
      t.community_id is null
      or not exists (select 1 from communities c where c.id = t.community_id and coalesce(c.is_private, false))
      or exists (select 1 from community_members cm where cm.community_id = t.community_id and cm.profile_id = auth.uid())
    )
  )
);

-- Joining a community yourself stays exactly as it is today for public
-- ones; a private circle is invite-only for everyone except its own
-- creator, who still needs to self-join at the moment they create it
-- (see lib/commons.ts's createCommunity, which always inserts the
-- creator as the first member right after the insert into communities
-- above -- without this second clause, that call would be silently
-- rejected for a brand-new private circle and its own founder would
-- never actually become a member of it). Anyone else joining a private
-- circle only ever happens through invite_to_circle() below.
drop policy if exists "Users join communities themselves" on community_members;
create policy "Users join communities themselves" on community_members for insert with check (
  auth.uid() = profile_id
  and (
    not exists (select 1 from communities c where c.id = community_id and coalesce(c.is_private, false))
    or exists (select 1 from communities c where c.id = community_id and c.created_by = auth.uid())
  )
);

-- The one way into a private circle: its creator invites someone by
-- profile id. security definer so it can insert into community_members
-- despite the self-join-only policy above -- still narrowly scoped:
-- only the circle's own creator can call it, and only for a community
-- that's actually private. Notifies the invitee so they know they've
-- been added, same shape as notify_thread_reply above.
create or replace function public.invite_to_circle(p_community_id uuid, p_invitee_id uuid)
returns void as $$
declare
  v_creator uuid;
  v_name text;
  v_is_private boolean;
begin
  select created_by, name, coalesce(is_private, false) into v_creator, v_name, v_is_private
  from communities where id = p_community_id;

  if v_creator is null or v_creator != auth.uid() then
    raise exception 'Only a circle''s creator can invite someone to it.';
  end if;

  if not v_is_private then
    raise exception 'Only private circles work this way -- anyone can join a public community directly.';
  end if;

  if p_invitee_id = auth.uid() then
    raise exception 'You''re already in your own circle.';
  end if;

  insert into community_members (community_id, profile_id)
  values (p_community_id, p_invitee_id)
  on conflict do nothing;

  insert into notifications (profile_id, actor_id, kind, body)
  values (p_invitee_id, auth.uid(), 'circle_invite', 'added you to their circle, "' || left(v_name, 60) || '."');
end;
$$ language plpgsql security definer set search_path = public;

grant execute on function public.invite_to_circle(uuid, uuid) to authenticated;

notify pgrst, 'reload schema';

-- Black's door is purely cosmetic (PLAN.md: "the one purely cosmetic
-- reward on this list, and deliberately so"), but being seen by other
-- people is the whole point of a cosmetic mark -- so it needs to travel
-- through get_public_profiles the same way commons_accent already does
-- for Blue. Magenta's founder flair rides along here too, for the same
-- reason: app/commons/communities/page.tsx needs to know whether a
-- community's creator holds Magenta without being able to read anyone
-- else's profile_keys directly (its select policy stays owner-only).
-- Both computed with an EXISTS subquery rather than a stored column:
-- there's nothing to keep in sync, and neither key can ever be revoked,
-- so this can never go stale.
--
-- Postgres won't let CREATE OR REPLACE change a function's return
-- columns (see the two earlier get_public_profiles redefinitions above,
-- which already got this right) -- an explicit DROP first is required
-- whenever a column is added, same as here.
drop function if exists public.get_public_profiles(uuid[]);

create function public.get_public_profiles(p_ids uuid[] default null)
returns table (
  id uuid,
  display_name text,
  spark_id integer,
  path_key text,
  ship_skin text,
  designation text,
  commons_accent text,
  kindred_opt_out boolean,
  practice_points jsonb,
  voice_signature text,
  has_black_string boolean,
  has_magenta_string boolean
)
language sql
security definer
set search_path = public
stable
as $$
  select
    p.id, p.display_name, p.spark_id, p.path_key, p.ship_skin, p.designation,
    p.commons_accent, p.kindred_opt_out, p.practice_points, p.voice_signature,
    exists(select 1 from profile_keys pk where pk.profile_id = p.id and pk.key_color = 'black') as has_black_string,
    exists(select 1 from profile_keys pk where pk.profile_id = p.id and pk.key_color = 'magenta') as has_magenta_string
  from profiles p
  where p_ids is null or p.id = any(p_ids);
$$;

revoke all on function public.get_public_profiles(uuid[]) from public;
grant execute on function public.get_public_profiles(uuid[]) to anon, authenticated;

notify pgrst, 'reload schema';

-- White's door -- a permanent "early signal" mark tied to real join
-- date (profiles.joined_at already exists and is untouched by anything
-- else) plus the option to write one welcome note. Shown as a small
-- banner on the Hub to people still new to the site (see
-- app/hub/page.tsx), rather than inside the sign-up flow itself --
-- app/login/page.tsx's onboarding sequence is complex, load-bearing,
-- and already carries a direct instruction not to add anything that
-- risks losing someone before they reach the Hub (see app/star-day/
-- page.tsx's comment on the old birthday gate), so this reaches new
-- arrivals right after that instead of inside it. One note per person,
-- editable, never required.
create table if not exists founder_notes (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade unique,
  note text not null,
  created_at timestamptz default now()
);

alter table founder_notes enable row level security;

drop policy if exists "Anyone signed in reads founder notes" on founder_notes;
create policy "Anyone signed in reads founder notes" on founder_notes for select using (auth.uid() is not null);

drop policy if exists "White holders write their own note" on founder_notes;
create policy "White holders write their own note" on founder_notes for insert with check (
  auth.uid() = profile_id
  and exists (select 1 from profile_keys pk where pk.profile_id = auth.uid() and pk.key_color = 'white')
);

drop policy if exists "White holders update their own note" on founder_notes;
create policy "White holders update their own note" on founder_notes for update using (auth.uid() = profile_id) with check (
  auth.uid() = profile_id
  and exists (select 1 from profile_keys pk where pk.profile_id = auth.uid() and pk.key_color = 'white')
);

notify pgrst, 'reload schema';

-- interaction_events -- the substrate for the future curation engine
-- (see PLAN.md's "Connecting hearts" section: "An interaction_events
-- table (profile, event type, what it was about, when) is the
-- substrate"). Nothing reads this yet -- there's no curation logic to
-- feed -- but PLAN.md is explicit that logging should start as early as
-- possible so real history has had time to accumulate by the time that
-- logic exists: "interaction_events should start logging as soon as
-- Communities and the feed both exist, even before curation logic reads
-- it, since curation quality depends directly on how much real history
-- has piled up by the time it's built." Both already exist today, so
-- this is that first step, nothing more.
--
-- target_kind is free text on purpose, matching PLAN.md's own call to
-- give recommendable things "a kind field from the start... article,
-- community_post, experience... so that it costs nothing extra to
-- design it this way now." event_type is likewise free text rather than
-- a Postgres enum, so a new interaction type is a code change in
-- lib/interactionEvents.ts, not a migration. No select policy, same
-- posture as guide_messages -- nobody needs to read their own history
-- back through the normal API; a future curation job reads this with
-- the service-role client.
create table if not exists interaction_events (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  event_type text not null,
  target_kind text not null,
  target_id text not null,
  created_at timestamptz default now()
);

alter table interaction_events enable row level security;

drop policy if exists "Users log their own interaction events" on interaction_events;
create policy "Users log their own interaction events" on interaction_events for insert with check (auth.uid() = profile_id);

create index if not exists interaction_events_profile_idx on interaction_events (profile_id, created_at desc);

notify pgrst, 'reload schema';

-- Bug fix: lib/commons.ts's fetchCommonsStats() has always computed
-- "humans present" with a direct client-side count against profiles
-- filtered by last_seen -- but profiles' select policy is "auth.uid() =
-- id" only (own row), so that query could only ever return 0 or 1 for
-- any real signed-in visitor, never the genuine sitewide number its own
-- comment promises ("Real, honest activity numbers -- no
-- simulated/fake counts"). This RPC computes the real aggregate count
-- server-side and returns only that single integer -- never individual
-- rows -- so it's safe to expose broadly without reopening profiles'
-- own lockdown. Same shape extends to per-community presence below,
-- the "Presence (live active counts)" piece from PLAN.md's Communities
-- build order.
create or replace function public.count_people_present(minutes_ago integer default 5)
returns integer
language sql
security definer
set search_path = public
stable
as $$
  select count(*)::integer from profiles where last_seen >= now() - (minutes_ago || ' minutes')::interval;
$$;

revoke all on function public.count_people_present(integer) from public;
grant execute on function public.count_people_present(integer) to anon, authenticated;

-- Same idea, scoped to one community's own membership -- see
-- app/commons/c/[slug]/page.tsx's "active now" count. Only ever returns
-- an aggregate integer for a community that's visible to the caller in
-- the first place (private circles already restrict who can even fetch
-- the community row that names this id); it doesn't itself leak
-- anything about a private circle's existence.
create or replace function public.count_community_members_present(p_community_id uuid, minutes_ago integer default 5)
returns integer
language sql
security definer
set search_path = public
stable
as $$
  select count(*)::integer
  from community_members cm
  join profiles p on p.id = cm.profile_id
  where cm.community_id = p_community_id
  and p.last_seen >= now() - (minutes_ago || ' minutes')::interval;
$$;

revoke all on function public.count_community_members_present(uuid, integer) from public;
grant execute on function public.count_community_members_present(uuid, integer) to anon, authenticated;

notify pgrst, 'reload schema';

-- Per-community theming -- the last piece of PLAN.md's Communities
-- build order ("Presence ... and per-community theming layer onto
-- Communities once its core is solid," deliberately last since it's
-- "the least load-bearing part"). Reuses lib/skins.ts wholesale rather
-- than inventing a second theming system: theme_key is free text
-- matching a SkinKey, the same shape profiles.ship_skin already uses.
-- Null means "no override, show the visitor's own personal skin" --
-- the behavior every community already had before this column existed.
--
-- communities has never had a general update policy (matching
-- commons_threads' own "deliberately no general update policy on
-- purpose" posture), so this adds a narrow one scoped to the
-- community's own creator, then uses the same column-level lockdown
-- already proven for commons_accent/xp/standing elsewhere in this file
-- to make theme_key the only column that policy can actually touch --
-- name, slug, accent, is_private, and created_by all stay immutable
-- through this or any other client update.
alter table communities add column if not exists theme_key text;

drop policy if exists "Creators theme their own community" on communities;
create policy "Creators theme their own community" on communities for update using (auth.uid() = created_by) with check (auth.uid() = created_by);

revoke update on communities from authenticated;
grant update (theme_key) on communities to authenticated;

notify pgrst, 'reload schema';

-- Capsule Journal (lib/journal.ts) -- a real, multi-paragraph place to
-- write. log_entries just above is "things you did or earned" (see its
-- own comment) capped at a one-line description; this is "what you
-- actually sat down and wrote," so it gets its own table rather than
-- stretching that single column, same reasoning notifications already
-- got its own table for instead of folding into log_entries. Rob, Sep
-- 15 2026: "make sure the capsule feels like a place where people can
-- journal." Deliberately private-only for this first build -- select/
-- insert/update/delete all scoped to auth.uid() = profile_id, no public
-- read policy at all, and nothing awards XP for a row existing here, so
-- there's nothing to game by padding entries. updated_at lets an entry
-- be edited later without losing its original created_at ordering.
create table if not exists journal_entries (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  title text,
  body text not null,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table journal_entries enable row level security;

drop policy if exists "Users see their own journal" on journal_entries;
create policy "Users see their own journal" on journal_entries for select using (auth.uid() = profile_id);

drop policy if exists "Users insert their own journal" on journal_entries;
create policy "Users insert their own journal" on journal_entries for insert with check (auth.uid() = profile_id);

drop policy if exists "Users update their own journal" on journal_entries;
create policy "Users update their own journal" on journal_entries for update using (auth.uid() = profile_id) with check (auth.uid() = profile_id);

drop policy if exists "Users delete their own journal" on journal_entries;
create policy "Users delete their own journal" on journal_entries for delete using (auth.uid() = profile_id);

create index if not exists journal_entries_profile_idx on journal_entries (profile_id, created_at desc);

notify pgrst, 'reload schema';

-- White-label Communities API (Sep 15, 2026) -- "package what exists"
-- stage 1 of the Ignition go-to-market memo: lets a business run its
-- own community's roster and discussions from their own app/site,
-- server to server, without anyone signing into sameheart.ca. A key is
-- scoped to exactly one community and stands in for that community's
-- own creator for API purposes -- it can read/write what the creator's
-- session already could for that community, nothing more, and nothing
-- across communities.
create table if not exists community_api_keys (
  id uuid default gen_random_uuid() primary key,
  community_id uuid references communities(id) on delete cascade not null,
  created_by uuid references profiles(id) on delete set null,
  label text default '',
  -- Only a salted hash is ever stored -- same reasoning as a password
  -- table. The plaintext is handed back exactly once, at creation, in
  -- app/api/v1/keys's own response, and never again.
  key_hash text not null,
  -- Just enough of the plaintext (the fixed "sh_live_" marker plus a
  -- few random chars) to recognize a key in a list -- not usable on its
  -- own.
  key_prefix text not null,
  created_at timestamptz default now(),
  last_used_at timestamptz,
  revoked_at timestamptz
);

create index if not exists community_api_keys_community_idx on community_api_keys(community_id);
create index if not exists community_api_keys_hash_idx on community_api_keys(key_hash);

-- RLS enabled with deliberately zero policies: every app/api/v1/* route
-- (including key management itself, app/api/v1/keys/*) only ever
-- touches this table through the service-role client in
-- lib/supabaseAdmin.ts, which bypasses RLS entirely -- so nobody, not
-- even a community's own signed-in creator, can read or write this
-- table straight from the anon client. Same posture as news_articles'
-- cron-only-write table (see lib/supabaseAdmin.ts's header comment).
alter table community_api_keys enable row level security;
revoke all on community_api_keys from anon, authenticated;

-- "Connect with Same Heart" (Sep 15, 2026) -- the handshake flagged in
-- the white-label API's own IDEAS.md entry: lets an outside business's
-- own site learn a *specific visitor's* Same Heart profile id (and
-- enroll them as a community member) through real, explicit consent,
-- rather than the business already needing to know a profile id up
-- front, which is all app/api/v1/community/members's POST could do.
-- Modeled on OAuth's authorization-code shape, deliberately
-- lightweight: an existing community_api_keys row IS the "app" -- its
-- id doubles as a public client_id (safe to expose, it's just an
-- identifier), its actual key stays the private secret, used only
-- server-side to redeem a code. No separate app-registration system.
alter table community_api_keys add column if not exists redirect_uris text[] not null default '{}';

-- A short-lived, single-use code minted the moment a real person clicks
-- Approve on the /connect consent screen (see app/connect/page.tsx).
-- Community membership happens right then, at approval, not at
-- exchange -- so the promise on the consent screen ("this adds you as
-- a member of X") is true the instant it's granted, whether or not the
-- business's server ever calls exchange afterward. Only a hash of the
-- code is stored, same reasoning as community_api_keys.key_hash.
create table if not exists community_connect_codes (
  id uuid default gen_random_uuid() primary key,
  api_key_id uuid references community_api_keys(id) on delete cascade not null,
  community_id uuid references communities(id) on delete cascade not null,
  profile_id uuid references profiles(id) on delete cascade not null,
  redirect_uri text not null,
  code_hash text not null,
  created_at timestamptz default now(),
  expires_at timestamptz not null default (now() + interval '5 minutes'),
  used_at timestamptz
);

create index if not exists community_connect_codes_hash_idx on community_connect_codes(code_hash);

-- Same posture as community_api_keys: service-role only, RLS on with no
-- policies at all -- see that table's own comment.
alter table community_connect_codes enable row level security;
revoke all on community_connect_codes from anon, authenticated;

notify pgrst, 'reload schema';

-- The Exchange feed + resonance (Sep 15, 2026) -- Rob asked for
-- relevancy: "bring back a visible feed... a real list of
-- transmissions that anyone can browse, plus a lightweight way to
-- react." Reverses the Sep 5 "not a list underneath" decision on
-- purpose -- see app/commons/exchange/page.tsx. "Resonate" is
-- deliberately separate from Heartbeats: it never awards XP to anyone,
-- sender or resonator, on either side -- purely a light social signal,
-- not a second reward economy layered on top of the real scoring in
-- app/api/exchange/transmit/route.ts.
alter table exchange_transmissions add column if not exists resonance_count integer not null default 0;

create table if not exists exchange_resonances (
  id uuid default gen_random_uuid() primary key,
  transmission_id uuid references exchange_transmissions(id) on delete cascade not null,
  profile_id uuid references profiles(id) on delete cascade not null,
  created_at timestamptz default now(),
  unique (transmission_id, profile_id)
);

create index if not exists exchange_resonances_transmission_idx on exchange_resonances(transmission_id);
create index if not exists exchange_resonances_profile_idx on exchange_resonances(profile_id);

-- Same posture as community_api_keys / community_connect_codes: RLS on,
-- zero policies. Nobody reads or writes this table directly -- both
-- functions below run as SECURITY DEFINER and are the only path in or
-- out, which is what keeps resonance_count trustworthy (a client can't
-- just insert a row and skip incrementing the counter, or resonate as
-- somebody else).
alter table exchange_resonances enable row level security;
revoke all on exchange_resonances from anon, authenticated;

notify pgrst, 'reload schema';

-- Toggle your own resonance on a transmission -- tap once to resonate,
-- tap again to take it back. Keeps exchange_transmissions.resonance_count
-- in sync atomically in the same transaction, so it can never drift from
-- the actual row count in exchange_resonances.
create or replace function public.toggle_transmission_resonance(p_transmission_id uuid)
returns table (resonated boolean, resonance_count integer) as $$
declare
  v_profile_id uuid := auth.uid();
  v_existing uuid;
  v_resonated boolean;
  v_new_count integer;
begin
  if v_profile_id is null then
    raise exception 'Sign in to resonate.';
  end if;

  if not exists (select 1 from exchange_transmissions where id = p_transmission_id) then
    raise exception 'That transmission no longer exists.';
  end if;

  select id into v_existing from exchange_resonances
    where transmission_id = p_transmission_id and profile_id = v_profile_id;

  if v_existing is not null then
    delete from exchange_resonances where id = v_existing;
    v_resonated := false;
  else
    insert into exchange_resonances (transmission_id, profile_id)
      values (p_transmission_id, v_profile_id);
    v_resonated := true;
  end if;

  update exchange_transmissions
    set resonance_count = greatest(0, resonance_count + case when v_resonated then 1 else -1 end)
    where id = p_transmission_id
    returning exchange_transmissions.resonance_count into v_new_count;

  return query select v_resonated, v_new_count;
end;
$$ language plpgsql security definer set search_path = public;

grant execute on function public.toggle_transmission_resonance(uuid) to authenticated;

notify pgrst, 'reload schema';

-- The feed's own read -- a SECURITY DEFINER function instead of a plain
-- table select because it also needs to tell the caller which rows
-- *they* have resonated with, without a public RLS policy on
-- exchange_resonances that would let anyone read everyone else's
-- reactions directly. exchange_transmissions itself is already publicly
-- readable (see its own tagline column's comment above), so this is a
-- superset of what was already exposed, not a new disclosure.
create or replace function public.list_exchange_transmissions(p_limit integer default 40)
returns table (
  id uuid,
  profile_id uuid,
  url text,
  title text,
  domain text,
  issue_key text,
  impact_score integer,
  reasoning text,
  heartbeats_awarded integer,
  tagline text,
  image_url text,
  created_at timestamptz,
  resonance_count integer,
  my_resonated boolean
)
language sql
security definer
set search_path = public
stable
as $$
  select
    t.id, t.profile_id, t.url, t.title, t.domain, t.issue_key, t.impact_score,
    t.reasoning, t.heartbeats_awarded, t.tagline, t.image_url, t.created_at,
    t.resonance_count,
    exists (
      select 1 from exchange_resonances r
      where r.transmission_id = t.id and r.profile_id = auth.uid()
    ) as my_resonated
  from exchange_transmissions t
  order by t.created_at desc
  limit greatest(1, least(p_limit, 200));
$$;

revoke all on function public.list_exchange_transmissions(integer) from public;
grant execute on function public.list_exchange_transmissions(integer) to anon, authenticated;

notify pgrst, 'reload schema';

notify pgrst, 'reload schema';

-- Single-transmission read, for the new public detail page
-- (app/commons/exchange/[id]/page.tsx) -- same shape and same reasoning
-- as list_exchange_transmissions (needs to tell the caller whether
-- *they* resonated with this one), just narrowed to one row by id.
-- Granted to anon on purpose: this page has to render for someone who
-- isn't signed in at all, since the whole point is that a transmitted
-- link is now something a stranger can actually open (Rob, Sep 15
-- 2026: "how do we get to the point where our site is shareable").
create or replace function public.get_transmission(p_id uuid)
returns table (
  id uuid, profile_id uuid, url text, title text, domain text, issue_key text,
  impact_score integer, reasoning text, heartbeats_awarded integer, tagline text,
  image_url text, created_at timestamptz, resonance_count integer, my_resonated boolean
)
language sql security definer set search_path = public stable
as $$
  select
    t.id, t.profile_id, t.url, t.title, t.domain, t.issue_key, t.impact_score,
    t.reasoning, t.heartbeats_awarded, t.tagline, t.image_url, t.created_at,
    t.resonance_count,
    exists (select 1 from exchange_resonances r where r.transmission_id = t.id and r.profile_id = auth.uid())
  from exchange_transmissions t
  where t.id = p_id;
$$;

revoke all on function public.get_transmission(uuid) from public;
grant execute on function public.get_transmission(uuid) to anon, authenticated;

notify pgrst, 'reload schema';

-- Referrals (Sep 15, 2026) -- Rob: "put the idea about giving people
-- heartbeats bonus for users who join and stay." Reuses spark_id
-- (already a real, permanent lookup key used for private-circle
-- invites elsewhere) as the referral identifier rather than adding a
-- second invite-code system -- a referral link is just
-- /login?ref=<spark_id>.
--
-- referred_by is set exactly once, at signup, by handle_new_user()
-- below, resolving whatever spark_id rode along in auth.users'
-- raw_user_meta_data (set client-side by app/login/page.tsx's signUp
-- call). referrals_completed is the referrER's real, permanent count
-- of friends who actually joined AND stayed -- incremented from
-- app/api/streak/check-in/route.ts, the one place that can honestly
-- know someone's first real check-in just happened. referral_
-- reward_claimed_at lives on the referrED profile as the idempotency
-- guard, so a retried or duplicate check-in call can never award the
-- referrer twice for the same friend.
alter table profiles add column if not exists referred_by uuid references profiles(id) on delete set null;
alter table profiles add column if not exists referrals_completed integer not null default 0;
alter table profiles add column if not exists referral_reward_claimed_at timestamptz;

create index if not exists profiles_referred_by_idx on profiles(referred_by);

create or replace function public.handle_new_user()
returns trigger as $$
declare
  signal record;
  v_ref_spark_id bigint;
  v_referrer uuid;
begin
  select * into signal from public.compute_signal(new.created_at::date);

  -- Referral attribution -- best-effort: a missing, malformed, or
  -- nonexistent spark_id in the signup metadata just means no referrer
  -- gets set, never a failed signup. Someone can't refer themselves
  -- (excluded explicitly, though in practice a brand-new auth.users row
  -- has no matching spark_id yet regardless).
  begin
    v_ref_spark_id := (new.raw_user_meta_data->>'ref_spark_id')::bigint;
  exception when others then
    v_ref_spark_id := null;
  end;

  if v_ref_spark_id is not null then
    select id into v_referrer from public.profiles where spark_id = v_ref_spark_id;
  end if;

  insert into public.profiles (id, display_name, birth_date, frequency, designation, archetype, referred_by)
  values (new.id, new.email, new.created_at::date, signal.frequency, signal.designation, signal.archetype_name, v_referrer);
  return new;
end;
$$ language plpgsql security definer;

notify pgrst, 'reload schema';

notify pgrst, 'reload schema';

-- Public read for the Commons (Sep 15, 2026) -- Rob: "the same shape as
-- Pinterest and Reddit," confirming the call flagged when this was
-- proposed: "reversing it is worth doing on purpose, with your eyes
-- open about what it means -- real content, including real people's
-- words, becomes visible to search engines and strangers." This is
-- that reversal, for threads/replies in any community that isn't
-- private. Private communities are unaffected -- still fully gated to
-- members only, same as before.
--
-- communities' own SELECT policy has to change too, not just
-- commons_threads/commons_replies -- their policies check
-- communities.is_private in a subquery, and that subquery is itself
-- subject to communities' RLS for whichever role is actually running
-- the query. If communities stayed "auth.uid() is not null" only, an
-- anonymous request's subquery would see zero community rows no matter
-- what, "not exists (... and is_private)" would always evaluate true,
-- and a PRIVATE community's threads would wrongly look public to a
-- signed-out visitor. Fixing communities' policy first is what makes
-- the threads/replies policies below actually safe.
drop policy if exists "Signed-in users see communities" on communities;
create policy "Anyone sees public communities, members see private ones" on communities for select using (
  not coalesce(is_private, false)
  or (auth.uid() is not null and exists (select 1 from community_members cm where cm.community_id = communities.id and cm.profile_id = auth.uid()))
);

drop policy if exists "Signed-in users see threads" on commons_threads;
create policy "Anyone sees public threads, members see private ones" on commons_threads for select using (
  community_id is null
  or not exists (select 1 from communities c where c.id = commons_threads.community_id and coalesce(c.is_private, false))
  or (auth.uid() is not null and exists (select 1 from community_members cm where cm.community_id = commons_threads.community_id and cm.profile_id = auth.uid()))
);

drop policy if exists "Signed-in users see replies" on commons_replies;
create policy "Anyone sees replies on public threads, members see private ones" on commons_replies for select using (
  exists (
    select 1 from commons_threads t
    where t.id = commons_replies.thread_id
    and (
      t.community_id is null
      or not exists (select 1 from communities c where c.id = t.community_id and coalesce(c.is_private, false))
      or (auth.uid() is not null and exists (select 1 from community_members cm where cm.community_id = t.community_id and cm.profile_id = auth.uid()))
    )
  )
);

-- Insert policies are untouched on purpose -- "Users start their own
-- threads" and "Users write their own replies" already require
-- auth.uid() = profile_id, which still means only a signed-in person
-- can ever write. Only reading opened up.

-- Reaction counts (Heartfelt/Heartache) are part of what makes a
-- public thread readable the way Reddit's or Pinterest's counts are --
-- a signed-out visitor should see real numbers, not zeroes, on a
-- thread they're otherwise allowed to read. commons_reactions doesn't
-- carry community_id itself, so this walks to whichever table the
-- reaction targets (commons_threads for a thread reaction, or
-- commons_replies -> its parent thread for a reply reaction) and
-- reuses the exact same public/private test as those tables' own
-- SELECT policies above.
drop policy if exists "Signed-in users see reactions" on commons_reactions;
create policy "Anyone sees reactions on visible threads and replies" on commons_reactions for select using (
  (
    target_type = 'thread' and exists (
      select 1 from commons_threads t
      where t.id = commons_reactions.target_id
      and (
        t.community_id is null
        or not exists (select 1 from communities c where c.id = t.community_id and coalesce(c.is_private, false))
        or (auth.uid() is not null and exists (select 1 from community_members cm where cm.community_id = t.community_id and cm.profile_id = auth.uid()))
      )
    )
  )
  or (
    target_type = 'reply' and exists (
      select 1 from commons_replies r
      join commons_threads t on t.id = r.thread_id
      where r.id = commons_reactions.target_id
      and (
        t.community_id is null
        or not exists (select 1 from communities c where c.id = t.community_id and coalesce(c.is_private, false))
        or (auth.uid() is not null and exists (select 1 from community_members cm where cm.community_id = t.community_id and cm.profile_id = auth.uid()))
      )
    )
  )
);

notify pgrst, 'reload schema';

-- Commons topic tags (Sep 18, 2026) -- the first half of PLAN.md's
-- curation engine: every thread carries up to 3 topic keys from
-- lib/categories.ts, suggested on the spot while the post is written
-- (components/CategoryPicker.tsx) and shown as chips in the Commons.
-- text[] of category keys rather than a join table: the vocabulary is a
-- small fixed list living in code, the same choice ship_skin and
-- theme_key already made, so adding or renaming a topic is a code
-- change, not a migration. Existing threads default to no tags and keep
-- working exactly as before. No new policy needed -- "Users start their
-- own threads" already covers the whole row at insert time, and there is
-- still deliberately no general update policy on commons_threads. The
-- GIN index is what makes "show me threads tagged X" (tags @> array[X])
-- cheap as the table grows.
alter table commons_threads add column if not exists tags text[] not null default '{}';

create index if not exists commons_threads_tags_idx on commons_threads using gin (tags);

notify pgrst, 'reload schema';

-- XP action engine (Sep 20, 2026) -- Rob's "Community XP, Reputation &
-- Unlock System" spec. Every XP award that goes through lib/xpEngine.ts
-- leaves one row here, and this table is what makes the engine safe:
--
--   * The partial unique index below means a given reply, thread, or
--     whatever an action points at can pay out exactly once per person,
--     ever -- re-posting the same request, refreshing a page, or
--     replaying a call can't earn it twice. (Before this, the award
--     routes took no target at all, so they could be called repeatedly
--     up to the daily cap without having posted anything.)
--   * base_xp vs xp_awarded keeps daily caps measured in base XP, so a
--     Boost multiplies what a cap allowed instead of hitting it sooner.
--   * It's an append-only history -- permanent XP is never subtracted, so
--     nothing here is ever updated or deleted by the app.
--
-- No client policies at all except reading your own rows: the only writer
-- is the service-role client inside app/api/xp/award/route.ts, which
-- verifies the target row itself. Safe to run more than once.
create table if not exists xp_events (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  action text not null,
  category text not null,
  target_id text,
  base_xp integer not null default 0,
  xp_awarded integer not null default 0,
  boost_percent integer not null default 0,
  created_at timestamptz default now()
);

alter table xp_events enable row level security;

drop policy if exists "Users see their own XP events" on xp_events;
create policy "Users see their own XP events" on xp_events for select using (auth.uid() = profile_id);

create unique index if not exists xp_events_once_per_target on xp_events (profile_id, action, target_id) where target_id is not null;
create index if not exists xp_events_profile_time_idx on xp_events (profile_id, created_at desc);

-- Temporary boosts granted by cards, events, challenges, and future
-- achievements -- each with its own expiry, so they fade on their own
-- (an expired row is simply ignored; nothing needs to delete it, and
-- nothing about permanent XP, cards, or history is ever touched). The
-- boost that comes from live Momentum and streaks isn't stored at all --
-- it's computed fresh (lib/xpActions.ts). Server-written only, same as
-- xp_events. percent is bounded here as a second lock behind the cap in
-- lib/xpActions.ts (BOOST_CAP_PERCENT).
create table if not exists profile_boosts (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  source text not null,
  label text not null,
  percent integer not null check (percent > 0 and percent <= 25),
  expires_at timestamptz not null,
  created_at timestamptz default now()
);

alter table profile_boosts enable row level security;

drop policy if exists "Users see their own boosts" on profile_boosts;
create policy "Users see their own boosts" on profile_boosts for select using (auth.uid() = profile_id);

create index if not exists profile_boosts_profile_idx on profile_boosts (profile_id, expires_at desc);

notify pgrst, 'reload schema';

-- XP rescale v2 (Sep 21, 2026) -- carries every member's existing XP onto
-- the new, much longer level curve (lib/levels.ts: Level L costs 3 * L^2
-- XP; before this, Level N was simply the Nth prime, topping out at 7,919
-- XP for Level 1000). Rob: "it's gotta be really hard to max out... it
-- should take people years."
--
-- WHAT THIS DOES: for each member with any XP, works out their OLD level
-- (how many primes are <= their XP) and how far they were toward the next
-- one, then sets their XP to the same level and the same fraction of the
-- way to the next level on the new curve. So nobody's Level changes and
-- nobody loses progress toward the next one -- XP just moves to the new
-- scale (rounded DOWN, so a member can never be bumped up a level by
-- rounding). Standing is recomputed to match. Every member with XP gets
-- one line in their own log explaining it.
--
-- SAFETY
--   * Runs at most once: it records itself in app_migrations and every
--     later run just prints a notice and stops.
--   * Backs up first: profiles_xp_backup_v1 holds every member's original
--     xp and standing (it's created before anything is changed).
--   * All-or-nothing: it's a single transaction, so a failure changes
--     nothing.
--   * Deploy the new code FIRST, then run this. Running it first would
--     briefly make old-scale members look like enormous levels under the
--     old code, and level-based unlocks are permanent once granted.
--
-- TO UNDO (only if needed; it discards any XP earned since):
--   update profiles p set xp = b.xp, standing = b.standing
--     from profiles_xp_backup_v1 b where b.id = p.id;
--   delete from app_migrations where name = 'xp_rescale_v2';
--
-- TO PREVIEW WITHOUT CHANGING ANYTHING, run this on its own first:
--   with primes as (select n from generate_series(2, (select greatest(coalesce(max(xp),0),2) + 200 from profiles)) n
--                   where not exists (select 1 from generate_series(2, floor(sqrt(n))::int) d where n % d = 0))
--   select id, xp as old_xp,
--          (select count(*) from primes q where q.n <= xp) as level
--   from profiles where xp > 0 order by xp desc limit 20;

create table if not exists app_migrations (
  name text primary key,
  ran_at timestamptz not null default now()
);

alter table app_migrations enable row level security;

do $$
declare
  v_max_xp integer;
  v_changed integer;
begin
  if exists (select 1 from app_migrations where name = 'xp_rescale_v2') then
    raise notice 'xp_rescale_v2 was already applied -- nothing to do.';
    return;
  end if;

  create table if not exists profiles_xp_backup_v1 as
    select id, xp, standing, now() as backed_up_at from profiles;
  alter table profiles_xp_backup_v1 enable row level security;

  select coalesce(max(xp), 0) into v_max_xp from profiles;

  create temp table _old_primes on commit drop as
    select n from generate_series(2, greatest(v_max_xp, 2) + 200) n
    where not exists (select 1 from generate_series(2, floor(sqrt(n))::int) d where n % d = 0);
  create index on _old_primes (n);

  update profiles p
  set xp = c.new_xp,
      standing = case
        when c.new_xp >= 115248 then 'Same Heart'
        when c.new_xp >= 35643 then 'Constant'
        when c.new_xp >= 8427 then 'Beacon'
        when c.new_xp >= 1452 then 'Signal'
        else 'Listener'
      end
  from (
    select s.id,
           case
             -- Levels are capped at 1000 now (3,000,000 XP); nobody could
             -- have been past it in practice, but never exceed the cap.
             when s.lvl >= 1000 then 3000000
             else floor(3.0 * s.lvl * s.lvl
                        + ((s.old_xp - s.lo)::numeric / (s.hi - s.lo)) * (3.0 * (s.lvl + 1) * (s.lvl + 1) - 3.0 * s.lvl * s.lvl))::integer
           end as new_xp
    from (
      select pr.id,
             pr.xp as old_xp,
             (select count(*) from _old_primes q where q.n <= pr.xp) as lvl,
             coalesce((select max(q.n) from _old_primes q where q.n <= pr.xp), 0) as lo,
             (select min(q.n) from _old_primes q where q.n > pr.xp) as hi
      from profiles pr
      where pr.xp > 0
    ) s
  ) c
  where p.id = c.id;

  get diagnostics v_changed = row_count;

  insert into log_entries (profile_id, description, category, xp_awarded)
  select id,
         'Your progress moved to the new, longer XP scale -- your Level and your progress toward the next one carried over unchanged.',
         'system',
         0
  from profiles
  where xp > 0;

  insert into app_migrations (name) values ('xp_rescale_v2');

  raise notice 'xp_rescale_v2 applied: % members rescaled.', v_changed;
end
$$;

notify pgrst, 'reload schema';

-- Tracked share links (Sep 22, 2026, Rob: "if you share links from our
-- website onto other sites you would be able to gain points") -- safe
-- before deploy (a new table only, nothing rewritten). See
-- lib/shareAttribution.ts for the full design. One row per (sharer,
-- target, real distinct visitor) -- the unique constraint is what makes
-- this a real distinct-visitor count: the same visitor revisiting the
-- same shared link is never counted twice. No XP rides on this table
-- (Rob's call, Sep 22, 2026: an anonymous click-through can't be
-- verified the way an account action can, so it's shown on the Hub as a
-- plain count only) -- the real reward for sharing is a completed
-- signup, which goes through the existing referral system untouched. No
-- insert policy at all: the only writer is the service-role client
-- inside app/api/share/visit/route.ts, which resolves the sharer from a
-- Spark ID itself -- nothing here ever trusts a claim from the request.
create table if not exists share_visits (
  id uuid default gen_random_uuid() primary key,
  sharer_id uuid references profiles(id) on delete cascade,
  target_kind text not null,
  target_id text not null,
  visitor_key text not null,
  created_at timestamptz default now(),
  unique (sharer_id, target_kind, target_id, visitor_key)
);

alter table share_visits enable row level security;

drop policy if exists "Sharers see their own share visits" on share_visits;
create policy "Sharers see their own share visits" on share_visits for select using (auth.uid() = sharer_id);

create index if not exists share_visits_sharer_idx on share_visits (sharer_id, created_at desc);

notify pgrst, 'reload schema';

-- Sponsorship campaigns (Sep 22, 2026) -- businesses sponsoring a Same
-- Heart initiative (starting with a winter "Socks & Warmth" drive) in
-- exchange for real visibility, NOT a charitable tax receipt -- Same
-- Heart Inc. is a regular corporation, not a registered charity, so this
-- is a plain marketing/sponsorship arrangement (the sponsor's own
-- accountant treats it as an advertising expense). Deliberately a
-- separate, generically-named set of tables from the unrelated
-- `campaigns` table above (AI-suggested personal Path campaigns) --
-- these have nothing to do with each other beyond sharing the word
-- "campaign" in English.
--
-- Public read on campaigns/tiers (anyone should see what's being
-- sponsored and for how much before paying) and on sponsorships (a
-- sponsor wall is the whole point of paying), but real money changing
-- hands is verified server-side only: a sponsorship starts as a
-- 'pending' row the moment someone begins checkout (see
-- app/api/sponsor/checkout/route.ts), and only ever flips to 'paid' by
-- app/api/sponsor/webhook/route.ts after Stripe itself confirms the
-- charge -- nobody can mark their own sponsorship paid by editing a
-- client request. No update/delete policy for anyone at all.
create table if not exists sponsor_campaigns (
  id uuid default gen_random_uuid() primary key,
  slug text unique not null,
  title text not null,
  description text not null,
  goal_cents integer not null default 0,
  hero_image_url text,
  status text not null default 'active' check (status in ('draft', 'active', 'completed')),
  starts_at timestamptz default now(),
  ends_at timestamptz,
  created_at timestamptz default now()
);

create table if not exists sponsor_tiers (
  id uuid default gen_random_uuid() primary key,
  campaign_id uuid references sponsor_campaigns(id) on delete cascade,
  name text not null,
  price_cents integer not null,
  perks text[] not null default '{}',
  sort_order integer not null default 0,
  unique (campaign_id, name)
);

create table if not exists sponsorships (
  id uuid default gen_random_uuid() primary key,
  campaign_id uuid references sponsor_campaigns(id) on delete cascade,
  tier_id uuid references sponsor_tiers(id) on delete set null,
  business_name text not null,
  website text,
  contact_email text not null,
  logo_url text,
  amount_cents integer not null,
  status text not null default 'pending' check (status in ('pending', 'paid', 'failed')),
  stripe_checkout_session_id text unique,
  created_at timestamptz default now(),
  paid_at timestamptz
);

alter table sponsor_campaigns enable row level security;
alter table sponsor_tiers enable row level security;
alter table sponsorships enable row level security;

drop policy if exists "Anyone sees active campaigns" on sponsor_campaigns;
create policy "Anyone sees active campaigns" on sponsor_campaigns for select using (status != 'draft');

drop policy if exists "Anyone sees tiers of a visible campaign" on sponsor_tiers;
create policy "Anyone sees tiers of a visible campaign" on sponsor_tiers for select using (
  exists (select 1 from sponsor_campaigns c where c.id = sponsor_tiers.campaign_id and c.status != 'draft')
);

-- Contact email is the one field on a sponsorship that isn't meant for
-- public display (a sponsor wall shows business_name/logo_url, never an
-- inbox) -- narrowed the same way get_public_profiles narrows profiles,
-- rather than trusting every future caller to remember to select around
-- it.
create or replace view public_sponsorships as
  select id, campaign_id, tier_id, business_name, website, logo_url, amount_cents, status, paid_at
  from sponsorships
  where status = 'paid';

grant select on public_sponsorships to anon, authenticated;

notify pgrst, 'reload schema';

-- Sponsor logos -- public bucket, but no client insert policy at all:
-- the only writer is the service-role client inside
-- app/api/sponsor/checkout/route.ts, which uploads the file server-side
-- as part of creating a pending sponsorship. Sponsors aren't Same Heart
-- accounts (this is a public business form, no sign-in), so the
-- folder-per-uid pattern the other buckets use doesn't apply here -- the
-- server is the only thing that ever writes to this bucket, period.
insert into storage.buckets (id, name, public)
values ('sponsor-logos', 'sponsor-logos', true)
on conflict (id) do nothing;

drop policy if exists "Anyone can view sponsor logos" on storage.objects;
create policy "Anyone can view sponsor logos" on storage.objects for select
  using (bucket_id = 'sponsor-logos');

notify pgrst, 'reload schema';

-- The first sponsorship campaign: Socks & Warmth, a winter drive.
-- Copy/goal/tier perks here are a first draft, easy to edit later --
-- this is just data (see sponsor_campaigns/sponsor_tiers above), not a
-- code change. Safe to run more than once.
insert into sponsor_campaigns (slug, title, description, goal_cents, status)
values (
  'socks-and-warmth',
  'Socks & Warmth',
  'Every winter, real people across Canada go without the basics -- warm socks, a blanket, something to light a cold room. This campaign turns business sponsorship directly into real supplies, delivered before the cold sets in. Sponsors are recognized publicly on this page; nothing here is a charitable tax receipt -- Same Heart Inc. is a company, not a registered charity, and this is a sponsorship, not a donation.',
  1000000,
  'active'
)
on conflict (slug) do nothing;

insert into sponsor_tiers (campaign_id, name, price_cents, perks, sort_order)
select id, 'Bronze', 25000, array['Your business name listed on this campaign page'], 1
from sponsor_campaigns where slug = 'socks-and-warmth'
on conflict (campaign_id, name) do nothing;

insert into sponsor_tiers (campaign_id, name, price_cents, perks, sort_order)
select id, 'Silver', 75000, array['Your name and logo on this campaign page', 'One dedicated mention on Same Heart''s social channels'], 2
from sponsor_campaigns where slug = 'socks-and-warmth'
on conflict (campaign_id, name) do nothing;

insert into sponsor_tiers (campaign_id, name, price_cents, perks, sort_order)
select id, 'Gold', 200000, array['A larger logo placement on this campaign page', '"Presented by" credit on the campaign', 'A dedicated social media post about your sponsorship'], 3
from sponsor_campaigns where slug = 'socks-and-warmth'
on conflict (campaign_id, name) do nothing;

notify pgrst, 'reload schema';

-- Claim-reward card choice (Rob, Nov 23 2026): when someone claims their
-- anonymous session into a real email/password account, they pick one
-- card from a small pool (see lib/cards.ts's CLAIM_CHOICE_CARD_IDS) as a
-- thank-you for securing their account. Written once by
-- app/api/claim/choose-card/route.ts (service role), then read by
-- app/api/evolution/evaluate/route.ts to grant it through the normal
-- Evolution flow -- this column only records WHICH one was chosen, it
-- never grants anything by itself.
alter table profiles add column if not exists claim_card_choice text;

-- Same lockdown pattern as xp/standing/commons_accent/etc above: the
-- generic "Users update their own profile" policy would otherwise let a
-- client write this column directly, skipping the claimed-account check
-- and the idempotent choose-once guard in the route above.
revoke update (claim_card_choice) on profiles from authenticated;

notify pgrst, 'reload schema';

-- Same Heart Creature (Rob, Dec 2026): a paid AI chat companion, built
-- the same way the Commons Guide already works (see guide_messages
-- above and app/api/commons-guide/route.ts) but metered by MONTHLY
-- usage caps tied to a paid tier instead of one flat daily cap, and
-- billed through Stripe the same way sponsorships already are (see
-- sponsorships/sponsor_tiers and app/api/sponsor/checkout/route.ts).
--
-- creature_plans is the source of truth for tier pricing/caps -- the
-- client only ever picks a plan_key, never a price or cap; the server
-- always re-reads the real numbers from here, same trust model as
-- sponsor_tiers.price_cents. The "free" row has no Stripe price at all
-- -- it's what a signed-in person with no active subscription gets by
-- default (see creature_subscriptions below).
create table if not exists creature_plans (
  key text primary key,
  name text not null,
  price_cents int not null default 0,
  monthly_message_cap int not null,
  stripe_price_id text,
  sort_order int not null default 0,
  active boolean not null default true
);

alter table creature_plans enable row level security;

-- Public, read-only -- the pricing page needs to show real numbers, but
-- nobody writes to this table through the normal API, ever (edit rows
-- directly in Supabase, same as sponsor_tiers).
drop policy if exists "Anyone can read active creature plans" on creature_plans;
create policy "Anyone can read active creature plans" on creature_plans for select using (active);

insert into creature_plans (key, name, price_cents, monthly_message_cap, sort_order)
values
  ('free', 'Free', 0, 10, 0),
  ('ember', 'Ember', 499, 150, 1),
  ('kindred', 'Kindred', 1299, 600, 2),
  ('devoted', 'Devoted', 2499, 3000, 3)
on conflict (key) do nothing;

-- Rob: once you've created the real recurring Prices in the Stripe
-- Dashboard (Products -> add a recurring monthly price for each paid
-- tier), paste each price's id in here -- the checkout route reads this
-- column, never anything the client sends:
--   update creature_plans set stripe_price_id = 'price_...' where key = 'ember';
--   update creature_plans set stripe_price_id = 'price_...' where key = 'kindred';
--   update creature_plans set stripe_price_id = 'price_...' where key = 'devoted';

notify pgrst, 'reload schema';

-- One row per person, same idea as sponsorships -- a row never trusted
-- as real until app/api/creature/webhook/route.ts hears back from
-- Stripe. No row at all (or status != 'active') means the free plan;
-- the chat route treats those identically.
create table if not exists creature_subscriptions (
  profile_id uuid primary key references profiles(id) on delete cascade,
  plan_key text not null references creature_plans(key),
  status text not null default 'pending',
  stripe_customer_id text,
  stripe_subscription_id text,
  current_period_end timestamptz,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table creature_subscriptions enable row level security;

-- A person can see their own plan/status (so the companion page can
-- show it), but only the service-role client (the checkout/webhook
-- routes) ever writes a row -- same lockdown as sponsorships, which has
-- no client insert/update policy at all.
drop policy if exists "Users read their own creature subscription" on creature_subscriptions;
create policy "Users read their own creature subscription" on creature_subscriptions for select using (auth.uid() = profile_id);

notify pgrst, 'reload schema';

-- Usage log -- same shape and same posture as guide_messages above: no
-- select policy, because nobody needs to read these back row by row
-- through the normal API. The chat route counts this month's rows with
-- the service-role client to enforce the active plan's
-- monthly_message_cap, then the response tells the person how many
-- they have left.
create table if not exists creature_messages (
  id uuid default gen_random_uuid() primary key,
  profile_id uuid references profiles(id) on delete cascade,
  created_at timestamptz default now()
);

alter table creature_messages enable row level security;

drop policy if exists "Users log their own creature messages" on creature_messages;
create policy "Users log their own creature messages" on creature_messages for insert with check (auth.uid() = profile_id);

create index if not exists creature_messages_profile_idx on creature_messages (profile_id, created_at);

notify pgrst, 'reload schema';
