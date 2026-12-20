-- 1.7.15 diagnostics: what the app did just before a crash, hang or freeze, and freezes as their
-- own kind.
--
-- recent_events: the app's recent-events log (EventTrail) around the moment, as
-- [{"at": "<ISO 8601>", "e": "open post"}, ...]. Screen names and states only. Capped in size so
-- an insert from a client cannot store an arbitrarily large blob.
--
-- kind 'freeze': the app's own freeze detector (FreezeWatch), a main thread that stopped
-- answering for two seconds or more, or one the app was closed in.
--
-- Has to be applied BEFORE a build that sends recent_events reaches anyone: until then such an
-- insert fails and stays pending on the phone (it is retried on later launches).

alter table public.crash_diagnostics add column if not exists recent_events jsonb;

alter table public.crash_diagnostics drop constraint if exists crash_diagnostics_recent_events_size;
alter table public.crash_diagnostics add constraint crash_diagnostics_recent_events_size
    check (recent_events is null or (jsonb_typeof(recent_events) = 'array' and pg_column_size(recent_events) <= 65536));

-- Inserts are granted column by column.
grant insert (recent_events) on public.crash_diagnostics to anon, authenticated;

alter table public.crash_diagnostics drop constraint if exists crash_diagnostics_kind_check;
alter table public.crash_diagnostics add constraint crash_diagnostics_kind_check
    check (kind = any (array['crash', 'hang', 'cpuException', 'breadcrumb', 'freeze']));
