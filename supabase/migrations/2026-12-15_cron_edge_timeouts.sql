-- The four cron jobs that call an edge function wait up to 60s for the answer, not pg_net's 5s.
--
-- edge_timeouts_24h (nightly_numbers) counts pg_net requests that got no answer in time. It sat at
-- 9 to 57 a day through December and the weekly memo kept flagging it, but the edge function logs
-- for 2026-12-14/15 show every one of those runs finished with a 200: send-social-push runs every
-- two minutes at a 2.3s median and a 5.0s p95, and 36 of 701 runs that day took 5 to 8.6s. pg_net
-- stopped waiting at its 5s default and logged a timeout while the function carried on and sent
-- its pushes. The number measured the function's speed against an arbitrary 5s, not failures.
--
-- With 60s, a timeout means a run that really hung. The functions hold their own locks
-- (acquire_push_lock leases 240s), so a longer wait never overlaps two runs.
--
-- Edits each job's command in place (same jobid, same history, secrets untouched): the closing
-- `) );` of net.http_post(...) gains `, timeout_milliseconds := 60000`. Rerunnable: a command that
-- already names a timeout is skipped.

SELECT jobname,
       cron.alter_job(jobid, command := regexp_replace(
           command, '\)\s*\)\s*;\s*$', '), timeout_milliseconds := 60000);'))
FROM cron.job
WHERE jobname IN ('flim-social-push', 'flim-develop-push', 'flim-daily-digest', 'flim-storage-sweep')
  AND command !~ 'timeout_milliseconds';

-- Check: four rows, every one true.
SELECT jobname, command ~ 'timeout_milliseconds := 60000\);\s*$' AS has_timeout
FROM cron.job
WHERE jobname IN ('flim-social-push', 'flim-develop-push', 'flim-daily-digest', 'flim-storage-sweep')
ORDER BY jobname;
