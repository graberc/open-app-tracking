-- Open App Tracking: privacy-first usage events in your own Supabase project.
--
-- What this creates
--   tracking.events          every event, keyed by a random install ID (no names, no emails)
--   tracking.bug_reports     reports people choose to send; only a report links an install ID to an account,
--                            so admins can look into that person's recent events for that bug
--   tracking.admins          who may open the dashboard (add your own auth user id)
--   public.tracking_send()   the one function apps call to send a batch
--   public.tracking_*()      dashboard functions, admins only
--
-- The tables live in a private schema that the REST API does not expose, and row level security is on
-- with no policies, so nobody (not even signed-in users) can read them except through these functions.
--
-- Run it once in the SQL editor (or as a migration), then:
--   insert into tracking.admins (user_id) values ('<your auth user id>');

create schema if not exists tracking;
revoke all on schema tracking from public, anon, authenticated;

create table if not exists tracking.events (
  id           bigint generated always as identity primary key,
  install_id   uuid not null,
  name         text not null check (name ~ '^[a-z][a-z0-9_]{0,47}$'),
  screen       text check (length(screen) <= 48),
  value        double precision,
  props        jsonb not null default '{}'::jsonb check (pg_column_size(props) <= 2048),
  app_version  text check (length(app_version) <= 24),
  os           text check (length(os) <= 24),
  happened_at  timestamptz not null,
  received_at  timestamptz not null default now()
);
create index if not exists events_happened_idx on tracking.events (happened_at);
create index if not exists events_install_idx on tracking.events (install_id, received_at);
create index if not exists events_name_idx on tracking.events (name, happened_at);

-- Bug reports are opt-in: an install is linked to an account only when its user sends a report.
create table if not exists tracking.bug_reports (
  id           bigint generated always as identity primary key,
  install_id   uuid not null,
  user_id      uuid not null,
  message      text not null check (length(message) between 1 and 2000),
  app_version  text check (length(app_version) <= 24),
  os           text check (length(os) <= 24),
  created_at   timestamptz not null default now()
);
create index if not exists bug_reports_created_idx on tracking.bug_reports (created_at);
create index if not exists bug_reports_user_idx on tracking.bug_reports (user_id);

create table if not exists tracking.admins (
  user_id uuid primary key
);

alter table tracking.events enable row level security;
alter table tracking.bug_reports enable row level security;
alter table tracking.admins enable row level security;

-- Apps send batches here. Anyone with the publishable key may call it, so it checks everything it is given:
-- at most 100 events a call, at most 5,000 events an install a day, names and sizes as in the table checks,
-- and times within the last 7 days (anything else is stamped with now()).
create or replace function public.tracking_send(install uuid, events jsonb, app_version text default null, os text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if install is null or jsonb_typeof(events) <> 'array' or jsonb_array_length(events) = 0 then return; end if;
  if jsonb_array_length(events) > 100 then raise exception 'too many events in one batch'; end if;
  if (select count(*) from tracking.events e
        where e.install_id = install and e.received_at > now() - interval '1 day') > 5000 then
    return;
  end if;

  insert into tracking.events (install_id, name, screen, value, props, app_version, os, happened_at)
  select install,
         x.name,
         left(x.screen, 48),
         x.value,
         case when jsonb_typeof(x.props) = 'object' and pg_column_size(x.props) <= 2048 then x.props else '{}'::jsonb end,
         left(tracking_send.app_version, 24),
         left(tracking_send.os, 24),
         case when x.at between now() - interval '7 days' and now() + interval '1 hour' then x.at else now() end
  from jsonb_to_recordset(events) as x(name text, screen text, value double precision, props jsonb, at timestamptz)
  where x.name ~ '^[a-z][a-z0-9_]{0,47}$';
  -- Events are never linked to an account here, even when the caller is signed in. Only a bug report links them.
end;
$$;

revoke all on function public.tracking_send(uuid, jsonb, text, text) from public;
grant execute on function public.tracking_send(uuid, jsonb, text, text) to anon, authenticated;

-- A signed-in person sends a bug report. This, and only this, links their install ID to their account, so an
-- admin can look at what happened on that install around the bug. At most 20 reports an account a day.
create or replace function public.tracking_bug_report(install uuid, message text, app_version text default null, os text default null)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare new_id bigint;
begin
  if auth.uid() is null then raise exception 'sign in to send a bug report'; end if;
  if install is null or coalesce(length(trim(message)), 0) = 0 then raise exception 'say what went wrong'; end if;
  if (select count(*) from tracking.bug_reports b
        where b.user_id = auth.uid() and b.created_at > now() - interval '1 day') >= 20 then
    raise exception 'too many reports today';
  end if;
  insert into tracking.bug_reports (install_id, user_id, message, app_version, os)
  values (install, auth.uid(), left(trim(message), 2000), left(tracking_bug_report.app_version, 24), left(tracking_bug_report.os, 24))
  returning id into new_id;
  return new_id;
end;
$$;

revoke all on function public.tracking_bug_report(uuid, text, text, text) from public;
grant execute on function public.tracking_bug_report(uuid, text, text, text) to authenticated;

create or replace function public.tracking_is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select exists (select 1 from tracking.admins a where a.user_id = auth.uid()) $$;

-- The dashboard's numbers for the last `days` days. Counts only; no install IDs, no accounts.
create or replace function public.tracking_summary(days int default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  since timestamptz := now() - make_interval(days => greatest(1, least(days, 400)));
  out jsonb;
begin
  if not public.tracking_is_admin() then raise exception 'not allowed'; end if;
  with ev as (select * from tracking.events e where e.happened_at >= since)
  select jsonb_build_object(
    'since', since,
    'installs', (select count(distinct install_id) from ev),
    'events', (select count(*) from ev),
    'bug_reports', (select count(*) from tracking.bug_reports b where b.created_at >= since),
    'daily', coalesce((select jsonb_agg(d order by d.day) from (
        select date_trunc('day', happened_at)::date as day, count(distinct install_id) as installs, count(*) as events
        from ev group by 1) d), '[]'::jsonb),
    'top_events', coalesce((select jsonb_agg(t order by t.count desc) from (
        select name, count(*) as count, count(distinct install_id) as installs
        from ev group by name order by count(*) desc limit 40) t), '[]'::jsonb),
    'screens', coalesce((select jsonb_agg(s order by s.opens desc) from (
        select screen, count(*) filter (where name = 'tab_open') as opens,
               count(distinct install_id) filter (where name = 'tab_open') as installs
        from ev where screen is not null group by screen) s), '[]'::jsonb),
    'timings', coalesce((select jsonb_agg(m order by m.name, m.screen) from (
        select name, coalesce(screen, '') as screen, count(*) as n,
               round(percentile_cont(0.5) within group (order by value)::numeric) as p50,
               round(percentile_cont(0.9) within group (order by value)::numeric) as p90
        from ev where value is not null and name in ('app_ready', 'screen_ready') group by name, screen) m), '[]'::jsonb),
    'versions', coalesce((select jsonb_agg(v order by v.installs desc) from (
        select coalesce(app_version, '?') as app_version, count(distinct install_id) as installs
        from ev group by 1) v), '[]'::jsonb)
  ) into out;
  return out;
end;
$$;

-- Bug reports people sent, newest first, with who sent them. Admins only.
create or replace function public.tracking_bug_reports(days int default 90)
returns table (id bigint, created_at timestamptz, email text, message text, install_id uuid, app_version text, os text)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.tracking_is_admin() then raise exception 'not allowed'; end if;
  return query
    select b.id, b.created_at, u.email::text, b.message, b.install_id, b.app_version, b.os
    from tracking.bug_reports b left join auth.users u on u.id = b.user_id
    where b.created_at >= now() - make_interval(days => greatest(1, least(days, 400)))
    order by b.created_at desc limit 500;
end;
$$;

-- One install's events, newest first. Admins only. Only installs that sent a bug report can be looked up, so the
-- dashboard can't be used to follow anyone who didn't ask for help.
create or replace function public.tracking_install_events(install uuid, max_rows int default 300)
returns table (happened_at timestamptz, name text, screen text, value double precision, props jsonb,
               app_version text, os text)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.tracking_is_admin() then raise exception 'not allowed'; end if;
  if not exists (select 1 from tracking.bug_reports b where b.install_id = install) then
    raise exception 'this install has not sent a bug report';
  end if;
  return query
    select e.happened_at, e.name, e.screen, e.value, e.props, e.app_version, e.os
    from tracking.events e where e.install_id = install
    order by e.happened_at desc limit greatest(1, least(max_rows, 2000));
end;
$$;

-- Deletes events older than `keep_days` (run it by hand now and then). Admins only.
create or replace function public.tracking_prune(keep_days int default 400)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare n bigint;
begin
  if not public.tracking_is_admin() then raise exception 'not allowed'; end if;
  delete from tracking.events e where e.happened_at < now() - make_interval(days => greatest(30, keep_days));
  get diagnostics n = row_count;
  return n;
end;
$$;

revoke all on function public.tracking_is_admin() from public;
revoke all on function public.tracking_summary(int) from public;
revoke all on function public.tracking_bug_reports(int) from public;
revoke all on function public.tracking_install_events(uuid, int) from public;
revoke all on function public.tracking_prune(int) from public;
grant execute on function public.tracking_is_admin() to authenticated;
grant execute on function public.tracking_summary(int) to authenticated;
grant execute on function public.tracking_bug_reports(int) to authenticated;
grant execute on function public.tracking_install_events(uuid, int) to authenticated;
grant execute on function public.tracking_prune(int) to authenticated;
