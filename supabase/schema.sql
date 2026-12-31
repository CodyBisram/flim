-- ============================================================
-- FLIM, Supabase schema
-- Run this in the Supabase SQL editor (Dashboard → SQL Editor).
-- Safe to re-run: policies/functions are dropped & recreated.
-- ============================================================

-- Users (mirrors auth.users)
CREATE TABLE IF NOT EXISTS public.users (
    id          UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    email       TEXT NOT NULL,
    username    TEXT UNIQUE,
    invite_code TEXT UNIQUE NOT NULL,
    created_at  TIMESTAMPTZ DEFAULT NOW()
);

-- Rolls (friend groups)
CREATE TABLE IF NOT EXISTS public.rolls (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name        TEXT NOT NULL,
    invite_code TEXT UNIQUE NOT NULL,
    created_by  UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    created_at  TIMESTAMPTZ DEFAULT NOW()
);

-- Roll membership (max 50 enforced in the join function, keep in sync with Roll.memberCap)
CREATE TABLE IF NOT EXISTS public.roll_members (
    roll_id     UUID NOT NULL REFERENCES public.rolls(id) ON DELETE CASCADE,
    user_id     UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    joined_at   TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (roll_id, user_id)
);

-- Invite allowlist (FLIM is invite-only)
-- Only emails listed here can request a sign-in code. Add people with:
--   INSERT INTO public.allowed_emails (email) VALUES ('friend@example.com');
-- Emails are stored/compared lower-cased.
CREATE TABLE IF NOT EXISTS public.allowed_emails (
    email      TEXT PRIMARY KEY,
    note       TEXT,
    added_at   TIMESTAMPTZ DEFAULT NOW()
);

-- Photos
CREATE TABLE IF NOT EXISTS public.photos (
    id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id      UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    roll_id      UUID REFERENCES public.rolls(id) ON DELETE SET NULL,
    storage_path TEXT NOT NULL,
    taken_at     TIMESTAMPTZ DEFAULT NOW(),
    develops_at  TIMESTAMPTZ NOT NULL,
    is_developed BOOLEAN DEFAULT FALSE
);
-- Small thumbnail uploaded alongside the full image (grids/feeds load ~30KB not MBs). Added
-- here, before the storage policies that reference it, so a fresh run has the column ready.
ALTER TABLE public.photos ADD COLUMN IF NOT EXISTS thumb_path TEXT;
-- Mid-size feed rendition (see the "Feed-size rendition" section below for why). Added here too,
-- not just at that section, because "photos: roll members can read shared" (storage policy,
-- defined shortly after this table) already reads p.feed_path — a fresh run errored with
-- "column p.feed_path does not exist" until this line moved up to precede it.
ALTER TABLE public.photos ADD COLUMN IF NOT EXISTS feed_path TEXT;
-- Moderation flag (see the "Auto-moderation" section below for why). Added here too, not just
-- there, because "posts: create own" (defined shortly after the posts table) already reads
-- p.hidden — a fresh run errored with "column p.hidden does not exist" until this line moved up
-- to precede it.
ALTER TABLE public.photos ADD COLUMN IF NOT EXISTS hidden BOOLEAN NOT NULL DEFAULT FALSE;

-- Burst grouping metadata, computed entirely on device at capture (nothing about
-- the image itself leaves the phone to produce either value). burst_group is a
-- UUID shared by every photo the phone's on-device Vision feature-print match
-- put in the same burst; NULL means "not part of a detected burst" (the common
-- case). sharpness is a relative [0, 1] score used to pick the sharpest frame of
-- a burst for the reveal/grid; NULL means "not scored". The first frame of a
-- burst starts with burst_group NULL and gets it filled in by an UPDATE once a
-- second, similar-enough frame arrives close enough in time -- see
-- 2026-09-04_photo_bursts.sql for why that UPDATE needs no new grant: photos
-- INSERT/UPDATE are table-wide (not column-scoped) for `authenticated`, so
-- "photos: can update own" already reaches these columns on the row's own owner.
ALTER TABLE public.photos ADD COLUMN IF NOT EXISTS burst_group UUID NULL;
ALTER TABLE public.photos ADD COLUMN IF NOT EXISTS sharpness REAL NULL;
ALTER TABLE public.photos
    DROP CONSTRAINT IF EXISTS photos_sharpness_range,
    ADD CONSTRAINT photos_sharpness_range
        CHECK (sharpness IS NULL OR (sharpness >= 0 AND sharpness <= 1));
-- Partial: only burst members are ever looked up by burst_group, and burst_group
-- IS NULL is the overwhelming majority of rows.
CREATE INDEX IF NOT EXISTS photos_burst_group_idx
    ON public.photos (burst_group) WHERE burst_group IS NOT NULL;

-- ============================================================
-- Invite gate: is this email allowed to sign in?
-- Called from the client BEFORE auth (the user has no session yet), so it
-- must be reachable by the `anon` role. SECURITY DEFINER lets it read the
-- allowlist table while RLS keeps that table otherwise unreadable. Returns
-- TRUE/FALSE only, it never reveals the list itself.
-- ============================================================
CREATE OR REPLACE FUNCTION public.is_email_allowed(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.allowed_emails
        WHERE email = LOWER(TRIM(p_email))
    );
$$;

GRANT EXECUTE ON FUNCTION public.is_email_allowed(TEXT) TO anon, authenticated;

-- ============================================================
-- Invite-code redemption: turns a friend's invite_code + your email into an
-- allowed_emails row so is_email_allowed() (above) then lets you request an
-- OTP. Called pre-sign-in, same class as is_email_allowed, so it must also be
-- reachable by `anon`.
--
-- Singleton rate-gate table backing a GLOBAL (not per-actor) limit: 30
-- attempts per rolling hour, period, no matter who or how many IPs/emails are
-- behind them. Per-IP or per-email keying would defeat nothing here, since an
-- attacker guessing codes rotates both trivially, and it would add a table
-- that DOES need per-key indexing/cleanup for no real benefit. A flat global
-- gate is simpler, cannot be bypassed by rotating identity, and 30/hour is
-- far above any real invite flow while still crushing the 36^6 code
-- keyspace's brute-force math. `id BOOLEAN PK CHECK (id)` is a standard
-- singleton-row trick: id can only ever be TRUE, and TRUE is already the
-- primary key, so a second row is structurally impossible.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.redeem_invite_rate (
    id           BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),
    window_start TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    attempts     INT NOT NULL DEFAULT 0
);
INSERT INTO public.redeem_invite_rate (id) VALUES (TRUE) ON CONFLICT DO NOTHING;
ALTER TABLE public.redeem_invite_rate ENABLE ROW LEVEL SECURITY;
-- No policies, and every role's implicit table privileges are stripped below, 
-- this row is readable/writable only from inside redeem_invite()'s definer body.
REVOKE ALL ON public.redeem_invite_rate FROM PUBLIC, anon, authenticated;

-- Invite quota (wired 2026-08-29, supabase/migrations/2026-08-29_invite_quota.sql).
-- Every existing row was backfilled to 3 (the design's "You have 3 invites
-- left" number) and new rows default to 3. NULL's meaning CHANGED here: it no
-- longer means "everyone, because nothing reads this column" (that was true
-- only before this wiring landed); it is now reclaimed as a deliberate,
-- manually-set "this account has unlimited invites" marker an operator sets
-- by hand (e.g. the owner's own account), never something redeem_invite()
-- itself produces. The decrement logic below treats NULL as unlimited: never
-- decremented, never blocks. A CHECK floor keeps the column from ever going
-- negative while still allowing the NULL/unlimited state.
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS invite_uses_remaining INT;
ALTER TABLE public.users ALTER COLUMN invite_uses_remaining SET DEFAULT 3;
ALTER TABLE public.users
    DROP CONSTRAINT IF EXISTS users_invite_uses_remaining_nonneg,
    ADD CONSTRAINT users_invite_uses_remaining_nonneg
        CHECK (invite_uses_remaining IS NULL OR invite_uses_remaining >= 0);

CREATE OR REPLACE FUNCTION public.redeem_invite(p_code TEXT, p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_email      TEXT := LOWER(TRIM(p_email));
    v_code       TEXT := UPPER(TRIM(p_code));
    v_inviter    UUID;
    v_remaining  INT;
    v_did_insert BOOLEAN;
    v_window     TIMESTAMPTZ;
    v_attempts   INT;
BEGIN
    -- Global rate gate. FOR UPDATE serializes concurrent callers on the single
    -- row so two requests can't both read attempts=29 and both slip through.
    SELECT window_start, attempts INTO v_window, v_attempts
    FROM public.redeem_invite_rate
    WHERE id = TRUE
    FOR UPDATE;

    IF v_window < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.redeem_invite_rate SET window_start = NOW(), attempts = 1 WHERE id = TRUE;
    ELSIF v_attempts >= 30 THEN
        RAISE EXCEPTION 'rate_limited' USING ERRCODE = 'P0003';
    ELSE
        UPDATE public.redeem_invite_rate SET attempts = attempts + 1 WHERE id = TRUE;
    END IF;

    -- Case/whitespace-insensitive match against the inviting user's own code.
    -- FOR UPDATE locks the inviter's row for the rest of this call: a second,
    -- concurrent redemption of the same code blocks here until this one
    -- commits, then re-reads the post-decrement remaining count instead of a
    -- stale one. Same discipline as the rate gate above.
    SELECT id, invite_uses_remaining INTO v_inviter, v_remaining
    FROM public.users
    WHERE invite_code = v_code
    FOR UPDATE;

    IF v_inviter IS NULL THEN
        RETURN FALSE;
    END IF;

    -- Exhausted (0, not NULL/unlimited). Still must be a free, TRUE-returning
    -- no-op for a replay of an email that already got through -- either from
    -- this inviter earlier or from someone else entirely -- so check for that
    -- before treating this as a spend attempt. Only a genuinely NEW email
    -- against a genuinely exhausted inviter comes back FALSE, identical to a
    -- bad code, so exhaustion can never be distinguished from a wrong code.
    IF v_remaining IS NOT NULL AND v_remaining <= 0 THEN
        IF EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email) THEN
            RETURN TRUE;
        ELSE
            RETURN FALSE;
        END IF;
    END IF;

    -- note stores the inviter's UUID, not their username: usernames are
    -- nullable and can change later, so a username snapshot would go stale or
    -- be missing entirely. The UUID is a stable, permanent audit trail back to
    -- `users.id` no matter what the inviter later renames themselves to.
    --
    -- RETURNING TRUE INTO v_did_insert is the load-bearing idempotency check:
    -- it is only non-NULL/true when this call actually added a NEW row. A
    -- repeat call for an email already on the allowlist hits ON CONFLICT DO
    -- NOTHING, returns zero rows, leaves v_did_insert NULL, and costs nothing.
    -- This is what makes the RPC idempotent AND makes the decrement below
    -- exact: redeeming the same valid code for the same email twice
    -- (double-tap, client retry) is always safe, never errors, never writes a
    -- second row, and never burns a second invite, while also closing an
    -- email-enumeration side channel: "already allowed" and "freshly allowed"
    -- still look identical to the caller.
    v_did_insert := FALSE;
    INSERT INTO public.allowed_emails (email, note)
    VALUES (v_email, 'invited_by:' || v_inviter::text)
    ON CONFLICT (email) DO NOTHING
    RETURNING TRUE INTO v_did_insert;

    -- Decrement only on a genuine new admission, and only for a finite
    -- allowance. NULL (unlimited, manually granted -- see column comment
    -- above) is never decremented and never blocks.
    IF v_did_insert IS TRUE AND v_remaining IS NOT NULL THEN
        UPDATE public.users SET invite_uses_remaining = invite_uses_remaining - 1 WHERE id = v_inviter;
    END IF;

    RETURN TRUE;
END;
$$;

-- Explicit REVOKE-then-GRANT-to-both, not just one role: the outage lesson
-- documented at is_blocked_either_way below is that a client-callable
-- function's EXECUTE grants must be spelled out for every role that calls it,
-- because SECURITY DEFINER only changes whose privileges the BODY runs with,
-- it does not substitute for the caller needing EXECUTE. redeem_invite is
-- called pre-sign-in (anon) and is harmless to also allow post-sign-in
-- (authenticated), same shape as is_email_allowed.
REVOKE ALL ON FUNCTION public.redeem_invite(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.redeem_invite(TEXT, TEXT) TO anon, authenticated;

-- ============================================================
-- Invite earn-back (wired 2026-08-29, supabase/migrations/2026-08-29_invite_earnback.sql
-- -- read that file's header for the full reasoning behind every choice
-- below). When an invitee takes their FIRST PHOTO (not "shoots a roll" --
-- a roll is a shared container others can shoot into, a photo's user_id is
-- unambiguous and RLS-enforced), their INVITER gets one invite back. Only
-- the inviter is credited, never the invitee (every new account already
-- starts with 3 unspent invites; see the migration header for why crediting
-- both sides would mint supply from nothing).
--
-- invite_earnbacks is keyed on invitee_id alone (PRIMARY KEY) -- that is the
-- entire exactly-once-per-invitee guarantee, leaned on directly by the
-- trigger's `INSERT ... ON CONFLICT (invitee_id) DO NOTHING RETURNING`,
-- never a separate count-then-act check (racy) or a count query (slow,
-- forever, on every photo). inviter_id carries NO foreign key on purpose,
-- same shape as allowed_emails.note: a later-deleted inviter can never
-- block or cascade away the invitee's ledger row, they just silently stop
-- being creditable (WHERE id = v_credited matches zero rows).
-- ============================================================
CREATE TABLE IF NOT EXISTS public.invite_earnbacks (
    invitee_id  UUID PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
    inviter_id  UUID NOT NULL,
    credited_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS invite_earnbacks_inviter_idx
    ON public.invite_earnbacks (inviter_id);
ALTER TABLE public.invite_earnbacks ENABLE ROW LEVEL SECURITY;
-- No policies; every role's implicit table privileges are stripped below,
-- same shape as redeem_invite_rate -- reachable only from inside the
-- trigger's SECURITY DEFINER body.
REVOKE ALL ON public.invite_earnbacks FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.credit_invite_earnback()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_note     TEXT;
    v_inviter  UUID;
    v_credited UUID;
BEGIN
    -- FAST PATH 1: already credited. Single PRIMARY KEY probe.
    IF EXISTS (SELECT 1 FROM public.invite_earnbacks WHERE invitee_id = NEW.user_id) THEN
        RETURN NEW;
    END IF;

    -- FAST PATH 2: was this photo's owner ever admitted via an invite code,
    -- and if so whose? One statement, two PRIMARY KEY-indexed point lookups
    -- (users.id, then allowed_emails.email) in a nested loop -- the OPPOSITE
    -- direction from the badge system's inviter-to-invitees join, which
    -- filters allowed_emails by note (unindexed) and would be wrong to run
    -- on every photo insert forever.
    SELECT ae.note INTO v_note
    FROM public.users u
    LEFT JOIN public.allowed_emails ae ON ae.email = lower(u.email)
    WHERE u.id = NEW.user_id;

    -- No allowed_emails row at all (admitted some other way), or a note
    -- that doesn't match the exact 'invited_by:<uuid>' shape redeem_invite()
    -- writes. Both are silent no-ops.
    IF v_note IS NULL OR v_note !~ '^invited_by:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
        RETURN NEW;
    END IF;

    v_inviter := substring(v_note FROM 12)::UUID; -- strip the 11-char 'invited_by:' prefix

    -- The ledger insert IS the exactly-once guard: whichever concurrent
    -- photo insert for this invitee wins the PRIMARY KEY conflict is the
    -- only one that gets a non-NULL v_credited back.
    INSERT INTO public.invite_earnbacks (invitee_id, inviter_id)
    VALUES (NEW.user_id, v_inviter)
    ON CONFLICT (invitee_id) DO NOTHING
    RETURNING inviter_id INTO v_credited;

    IF v_credited IS NULL THEN
        RETURN NEW;
    END IF;

    -- WHERE id = v_credited silently matches zero rows if the inviter's
    -- account was since deleted. AND invite_uses_remaining IS NOT NULL keeps
    -- NULL ("unlimited") from ever becoming finite by way of an increment.
    UPDATE public.users
    SET invite_uses_remaining = invite_uses_remaining + 1
    WHERE id = v_credited
      AND invite_uses_remaining IS NOT NULL;

    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    -- Fires on every photo insert, forever. Must never be the reason a
    -- photo upload fails. Same discipline as auto_follow_owner().
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.credit_invite_earnback() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS credit_invite_earnback_trigger ON public.photos;
CREATE TRIGGER credit_invite_earnback_trigger
    AFTER INSERT ON public.photos
    FOR EACH ROW EXECUTE FUNCTION public.credit_invite_earnback();

-- The one-time backfill (crediting invitees who already had a first photo
-- before this trigger existed) is deliberately NOT mirrored here -- it is a
-- data migration against production's existing rows, not bootstrap DDL, and
-- would be a no-op on any fresh environment anyway. See
-- supabase/migrations/2026-08-29_invite_earnback.sql section 3 if you need
-- to re-run it.

-- ============================================================
-- Helper: membership check as SECURITY DEFINER.
-- This is the key to avoiding "infinite recursion detected in policy"
-- (42P17): policies on roll_members must NOT sub-select roll_members
-- directly. Because this function is SECURITY DEFINER it runs with the
-- owner's rights and bypasses RLS internally, so it's safe to call from
-- the very policies that protect these tables.
-- ============================================================
CREATE OR REPLACE FUNCTION public.is_roll_member(p_roll UUID)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.roll_members
        WHERE roll_id = p_roll AND user_id = auth.uid()
    );
$$;

-- ============================================================
-- Join-by-code RPC. Looks up a roll by invite code, enforces the
-- 50-member cap, and inserts membership atomically, all with definer
-- rights so a not-yet-member can join without being able to read every
-- roll in the table. Call from the client via supabase.rpc("join_roll").
-- ============================================================
CREATE OR REPLACE FUNCTION public.join_roll(p_code TEXT)
RETURNS public.rolls
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    r public.rolls;
    member_count INT;
    already_member BOOLEAN;
BEGIN
    SELECT * INTO r FROM public.rolls WHERE invite_code = UPPER(p_code) LIMIT 1;
    IF r.id IS NULL THEN
        RAISE EXCEPTION 'roll_not_found' USING ERRCODE = 'P0002';
    END IF;

    SELECT EXISTS (
        SELECT 1 FROM public.roll_members WHERE roll_id = r.id AND user_id = auth.uid()
    ) INTO already_member;

    -- Invites end when a roll develops (2026-08-26 confirmations redesign,
    -- server-enforced 2026-09-04). Only blocks a caller who is not already a
    -- member, so re-fetching a roll you already joined keeps working after
    -- it develops. Reuses is_roll_developed(uuid) so this cannot drift from
    -- the same check the photos INSERT policy already applies.
    IF NOT already_member AND public.is_roll_developed(r.id) THEN
        RAISE EXCEPTION 'roll_developed' USING ERRCODE = 'P0004';
    END IF;

    IF NOT already_member THEN
        SELECT COUNT(*) INTO member_count FROM public.roll_members WHERE roll_id = r.id;
        IF member_count >= 50 THEN
            RAISE EXCEPTION 'roll_full' USING ERRCODE = 'P0001';
        END IF;
        INSERT INTO public.roll_members (roll_id, user_id)
        VALUES (r.id, auth.uid())
        ON CONFLICT DO NOTHING;
    END IF;

    RETURN r;
END;
$$;

-- ============================================================
-- Row Level Security
-- ============================================================

ALTER TABLE public.users          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rolls          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.roll_members   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.photos         ENABLE ROW LEVEL SECURITY;
-- No policies on allowed_emails → unreadable/unwritable from the client.
-- Managed via the SQL editor / service role only; checked via is_email_allowed().
ALTER TABLE public.allowed_emails ENABLE ROW LEVEL SECURITY;

-- USERS ------------------------------------------------------
DROP POLICY IF EXISTS "users: own row" ON public.users;
CREATE POLICY "users: own row"
    ON public.users FOR ALL
    USING (auth.uid() = id)
    WITH CHECK (auth.uid() = id);

-- Members of a shared roll need to read each other's profiles (username, etc.)
DROP POLICY IF EXISTS "users: visible to co-members" ON public.users;
CREATE POLICY "users: visible to co-members"
    ON public.users FOR SELECT
    USING (
        id IN (
            SELECT rm.user_id FROM public.roll_members rm
            WHERE public.is_roll_member(rm.roll_id)
        )
    );

-- Defence in depth, added by 2026-08-29_close_users_privilege_escalation.sql:
-- "users: own row" above is ROW-level only (auth.uid() = id) and cannot by
-- itself stop a signed-in user from rewriting a COLUMN of their own row that
-- a future grant mistake accidentally opens up — which is exactly how that
-- migration's hole existed (Supabase's default table-wide grants, never
-- taken back for INSERT/UPDATE/DELETE the way they now are just above).
-- This trigger pins id/email/invite_code unconditionally (no legitimate
-- UPDATE path exists for any of the three anywhere in this codebase) and
-- invite_uses_remaining conditionally, via current_user, so redeem_invite()
-- and credit_invite_earnback() (both SECURITY DEFINER) keep working. Full
-- reasoning, including why this function must stay SECURITY INVOKER, lives
-- in that migration file and is repeated in the function body below.
CREATE OR REPLACE FUNCTION public.lock_users_privileged_columns()
RETURNS TRIGGER
-- Deliberately SECURITY INVOKER (the default — no SECURITY DEFINER clause).
-- Do NOT add SECURITY DEFINER here "for consistency" with
-- lock_signup_ordinal_trigger. SECURITY DEFINER would swap current_user to
-- THIS function's own owner for the whole of its execution, permanently
-- masking who actually issued the firing UPDATE, and silently turning the
-- invite_uses_remaining branch below into a no-op that never pins it again.
LANGUAGE plpgsql
AS $$
BEGIN
    -- id, email, invite_code: no legitimate UPDATE path exists anywhere in
    -- this codebase for any of the three. id is the auth.users-FK'd primary
    -- key. email and invite_code are written exactly once, at signup (the
    -- INSERT grant just above), and never touched again by any RPC or
    -- trigger. Pinned UNCONDITIONALLY — current_user does not matter for
    -- these three, because no role, trusted or not, has a live reason to
    -- change them via a normal UPDATE. A genuine one-off correction follows
    -- the same convention as lock_signup_ordinal_trigger: disable this
    -- trigger by hand, make the edit, re-enable it.
    NEW.id          := OLD.id;
    NEW.email       := OLD.email;
    NEW.invite_code := OLD.invite_code;

    -- invite_uses_remaining IS legitimately mutated today, by two live
    -- SECURITY DEFINER functions — redeem_invite() (decrement) and
    -- credit_invite_earnback() (increment) — so it cannot be pinned
    -- unconditionally without breaking both on every call. Because this
    -- function is SECURITY INVOKER, current_user here is whoever is truly
    -- driving the firing UPDATE: `authenticated`/`anon` for a direct client
    -- PostgREST write, or that SECURITY DEFINER function's owner (not
    -- authenticated/anon) when the write happens inside redeem_invite() or
    -- credit_invite_earnback() — SECURITY DEFINER holds that identity for
    -- its entire execution, including statements and triggers it fires
    -- internally. So this distinguishes "a client updated their own row
    -- directly" from "a trusted definer function did this on the client's
    -- behalf", independent of table/column GRANTs entirely — the actual
    -- point of this layer.
    IF current_user IN ('anon', 'authenticated') THEN
        NEW.invite_uses_remaining := OLD.invite_uses_remaining;
    END IF;

    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_users_privileged_columns() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS lock_users_privileged_columns_trigger ON public.users;
CREATE TRIGGER lock_users_privileged_columns_trigger
    BEFORE UPDATE ON public.users
    FOR EACH ROW EXECUTE FUNCTION public.lock_users_privileged_columns();

-- ROLLS ------------------------------------------------------
DROP POLICY IF EXISTS "rolls: members can read" ON public.rolls;
CREATE POLICY "rolls: members can read"
    ON public.rolls FOR SELECT
    USING (public.is_roll_member(id));

-- Creator can read their roll immediately (needed for INSERT ... RETURNING).
DROP POLICY IF EXISTS "rolls: creator can read" ON public.rolls;
CREATE POLICY "rolls: creator can read"
    ON public.rolls FOR SELECT
    USING (created_by = auth.uid());

DROP POLICY IF EXISTS "rolls: authenticated can create" ON public.rolls;
CREATE POLICY "rolls: authenticated can create"
    ON public.rolls FOR INSERT
    WITH CHECK (auth.uid() = created_by);

-- Creator-chosen roll cover (a photo's storage_path); falls back to the latest developed shot.
ALTER TABLE public.rolls ADD COLUMN IF NOT EXISTS cover_path TEXT;

-- reveal_at: the ONE source of truth for when a roll develops (2026-09-04 rolls audit,
-- recommendation 2 in docs/PENDING.md's "the rolls audit, and what it changed"). Before this,
-- the same 12h deadline was computed in three places -- a client constant, is_roll_developed()'s
-- own created_at + 12h math, and each roll photo's develops_at written by the client at capture
-- -- which is why extending a roll needed two hand edits and a straggler sweep, and why a phone
-- that cached the old time could show a stale reveal on the lock screen. Every reader below
-- (is_roll_developed, the develop push, the is_developed cron, RollService) now reads this one
-- column; nothing computes created_at + 12h except the backfill/default below and
-- set_roll_reveal_at's range check.
ALTER TABLE public.rolls ADD COLUMN IF NOT EXISTS reveal_at TIMESTAMPTZ;
UPDATE public.rolls SET reveal_at = created_at + interval '12 hours' WHERE reveal_at IS NULL;
ALTER TABLE public.rolls ALTER COLUMN reveal_at SET NOT NULL;

-- Default-fills reveal_at on INSERT when a caller (old client, or any insert that doesn't know
-- about this column) leaves it NULL, so the 12h-from-creation default stays the only creation
-- semantics without every insert site needing to compute it. Does NOT override a caller-supplied
-- value, so this cannot be used to widen what creating a roll can do beyond today's behavior.
CREATE OR REPLACE FUNCTION public.default_roll_reveal_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.reveal_at IS NULL THEN
        NEW.reveal_at := NEW.created_at + interval '12 hours';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.default_roll_reveal_at() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS default_roll_reveal_at_trigger ON public.rolls;
CREATE TRIGGER default_roll_reveal_at_trigger
    BEFORE INSERT ON public.rolls
    FOR EACH ROW EXECUTE FUNCTION public.default_roll_reveal_at();

-- Cascades any change to a roll's reveal_at (the RPC below, or a hand SQL edit -- the two are
-- indistinguishable to this trigger on purpose) onto that roll's still-undeveloped photos, so
-- rolls.reveal_at and photos.develops_at can never drift apart again. Developed photos
-- (is_developed = true) are left alone: their develop moment already happened and is history,
-- not a live deadline.
CREATE OR REPLACE FUNCTION public.cascade_roll_reveal_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE public.photos
    SET develops_at = NEW.reveal_at
    WHERE roll_id = NEW.id AND is_developed = false;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.cascade_roll_reveal_at() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS cascade_roll_reveal_at_trigger ON public.rolls;
CREATE TRIGGER cascade_roll_reveal_at_trigger
    AFTER UPDATE OF reveal_at ON public.rolls
    FOR EACH ROW
    WHEN (OLD.reveal_at IS DISTINCT FROM NEW.reveal_at)
    EXECUTE FUNCTION public.cascade_roll_reveal_at();

-- The creator can rename or delete their roll. Deleting cascades memberships; each
-- photo's roll_id is set NULL (ON DELETE SET NULL) so owners keep their shots personally.
DROP POLICY IF EXISTS "rolls: creator can update" ON public.rolls;
CREATE POLICY "rolls: creator can update"
    ON public.rolls FOR UPDATE
    USING (created_by = auth.uid())
    WITH CHECK (created_by = auth.uid());

DROP POLICY IF EXISTS "rolls: creator can delete" ON public.rolls;
CREATE POLICY "rolls: creator can delete"
    ON public.rolls FOR DELETE
    USING (created_by = auth.uid());

-- ROLL MEMBERS ----------------------------------------------
DROP POLICY IF EXISTS "roll_members: own membership" ON public.roll_members;
CREATE POLICY "roll_members: own membership"
    ON public.roll_members FOR SELECT
    USING (user_id = auth.uid());

-- See fellow members, uses the SECURITY DEFINER helper to avoid recursion.
DROP POLICY IF EXISTS "roll_members: can see fellow members" ON public.roll_members;
CREATE POLICY "roll_members: can see fellow members"
    ON public.roll_members FOR SELECT
    USING (public.is_roll_member(roll_id));

DROP POLICY IF EXISTS "roll_members: can join" ON public.roll_members;
CREATE POLICY "roll_members: can join"
    ON public.roll_members FOR INSERT
    WITH CHECK (auth.uid() = user_id);

-- Leave a roll (delete own membership), and the roll's creator can remove anyone
-- (moderation). The creator check reads public.rolls, not roll_members, so no recursion.
DROP POLICY IF EXISTS "roll_members: leave or creator removes" ON public.roll_members;
CREATE POLICY "roll_members: leave or creator removes"
    ON public.roll_members FOR DELETE
    USING (
        user_id = auth.uid()
        OR EXISTS (
            SELECT 1 FROM public.rolls r
            WHERE r.id = roll_members.roll_id AND r.created_by = auth.uid()
        )
    );

-- PHOTOS -----------------------------------------------------
DROP POLICY IF EXISTS "photos: own photos" ON public.photos;
CREATE POLICY "photos: own photos"
    ON public.photos FOR SELECT
    USING (user_id = auth.uid());

DROP POLICY IF EXISTS "photos: roll members can see" ON public.photos;
CREATE POLICY "photos: roll members can see"
    ON public.photos FOR SELECT
    USING (roll_id IS NOT NULL AND public.is_roll_member(roll_id));

-- A roll is "developed" once rolls.reveal_at, the single source of truth (see the column's
-- comment above), has passed. SECURITY DEFINER so the INSERT policy can check it without
-- recursing on photos' RLS.
CREATE OR REPLACE FUNCTION public.is_roll_developed(p_roll UUID)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.rolls
        WHERE id = p_roll AND reveal_at <= now()
    );
$$;

-- Once a roll has developed, NO ONE (member or creator) can add more shots to it.
DROP POLICY IF EXISTS "photos: can insert own" ON public.photos;
CREATE POLICY "photos: can insert own"
    ON public.photos FOR INSERT
    WITH CHECK (
        auth.uid() = user_id
        AND (roll_id IS NULL OR NOT public.is_roll_developed(roll_id))
    );

-- Pins a roll photo's develops_at to its roll's reveal_at, overriding whatever the client sent,
-- so a phone that cached a stale reveal time (or one that never learned about an extension) can
-- no longer write a wrong develop time into the row that the develop push and the is_developed
-- cron both read. Personal shots (roll_id IS NULL) are untouched -- those keep the client's own
-- develops_at, same as before this column existed.
CREATE OR REPLACE FUNCTION public.pin_roll_photo_develops_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.roll_id IS NOT NULL THEN
        SELECT reveal_at INTO NEW.develops_at FROM public.rolls WHERE id = NEW.roll_id;
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.pin_roll_photo_develops_at() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS pin_roll_photo_develops_at_trigger ON public.photos;
CREATE TRIGGER pin_roll_photo_develops_at_trigger
    BEFORE INSERT ON public.photos
    FOR EACH ROW EXECUTE FUNCTION public.pin_roll_photo_develops_at();

DROP POLICY IF EXISTS "photos: can update own" ON public.photos;
CREATE POLICY "photos: can update own"
    ON public.photos FOR UPDATE
    USING (auth.uid() = user_id)
    WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "photos: can delete own" ON public.photos;
CREATE POLICY "photos: can delete own"
    ON public.photos FOR DELETE
    USING (auth.uid() = user_id);

-- ============================================================
-- set_roll_reveal_at(p_roll, p_reveal_at): lets the roll's creator move its reveal, the
-- legitimate feature that a single reveal_at column makes possible (see its comment near the
-- rolls table). Creator-only, refuses once the roll has already developed (matching join_roll's
-- and the photos INSERT policy's own is_roll_developed check, so "developed" cannot drift), and
-- bounds the new time to [now(), created_at + 7 days] so a fat-fingered date can't push a reveal
-- years out or into the past. Truncated to milliseconds on the way in -- same reason every other
-- hand touch of a *_at timestamp in this schema must (see the 2026-09-03 Islands roll incident,
-- docs/PENDING.md): the client's keyset cursor formats to milliseconds, and a value with
-- microsecond residue can silently fail to eq-match it. The photos.develops_at cascade is NOT
-- duplicated here -- cascade_roll_reveal_at_trigger (AFTER UPDATE OF reveal_at, defined above)
-- fires on this function's own UPDATE and does it, the same single code path a hand SQL edit
-- goes through, so the two can never disagree about what "cascade" means.
-- ============================================================
CREATE OR REPLACE FUNCTION public.set_roll_reveal_at(p_roll UUID, p_reveal_at TIMESTAMPTZ)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    r public.rolls;
    v_reveal_at TIMESTAMPTZ;
BEGIN
    SELECT * INTO r FROM public.rolls WHERE id = p_roll;
    IF r.id IS NULL THEN
        RAISE EXCEPTION 'roll_not_found' USING ERRCODE = 'P0002';
    END IF;

    IF r.created_by <> auth.uid() THEN
        RAISE EXCEPTION 'not_creator' USING ERRCODE = 'P0003';
    END IF;

    IF public.is_roll_developed(r.id) THEN
        RAISE EXCEPTION 'roll_developed' USING ERRCODE = 'P0004';
    END IF;

    v_reveal_at := date_trunc('milliseconds', p_reveal_at);

    IF v_reveal_at < now() OR v_reveal_at > r.created_at + interval '7 days' THEN
        RAISE EXCEPTION 'reveal_out_of_range' USING ERRCODE = 'P0005';
    END IF;

    UPDATE public.rolls SET reveal_at = v_reveal_at WHERE id = p_roll;

    RETURN v_reveal_at;
END;
$$;
REVOKE ALL ON FUNCTION public.set_roll_reveal_at(UUID, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_roll_reveal_at(UUID, TIMESTAMPTZ) TO authenticated;

-- ============================================================
-- Storage, private "photos" bucket + per-user RLS policies.
-- Photos are stored under "<owner_uid>/<photo_id>.jpg"; roll-mates read shared
-- photos via short-lived signed URLs minted by the owner's client, so a per-user
-- policy is sufficient. Without these policies, uploads fail with a 403
-- "new row violates row-level security policy", i.e. capture won't work.
-- ============================================================

-- Create the private bucket if it doesn't exist (Public OFF).
INSERT INTO storage.buckets (id, name, public)
VALUES ('photos', 'photos', false)
ON CONFLICT (id) DO NOTHING;

-- JPEG only. HEIC was measured against the look-regression pin on 2026-08-07 and
-- rejected: at every quality that saves bytes it smooths our grain away, moving
-- localContrast on all 11 fixtures by up to 3.9x the pin's tolerance, and the only
-- qualities that mostly clear the pin produce files larger than the JPEG they
-- replace. Do not widen this without re-running that sweep.
--
-- The size limit matches production. Without it a fresh project accepts uploads of
-- any size, which is both a storage-cost and an abuse problem on a private beta.
UPDATE storage.buckets
SET allowed_mime_types = ARRAY['image/jpeg'],
    file_size_limit = 26214400   -- 25 MB
WHERE id = 'photos';

-- Authenticated users may upload only into their own "<auth.uid()>/…" folder.
DROP POLICY IF EXISTS "photos: insert own folder" ON storage.objects;
CREATE POLICY "photos: insert own folder"
    ON storage.objects FOR INSERT TO authenticated
    WITH CHECK (
        bucket_id = 'photos'
        AND (storage.foldername(name))[1] = auth.uid()::text
    );

-- …and read their own objects.
DROP POLICY IF EXISTS "photos: read own folder" ON storage.objects;
CREATE POLICY "photos: read own folder"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND (storage.foldername(name))[1] = auth.uid()::text
    );

-- …and delete their own objects (used when a user deletes a photo).
DROP POLICY IF EXISTS "photos: delete own folder" ON storage.objects;
CREATE POLICY "photos: delete own folder"
    ON storage.objects FOR DELETE TO authenticated
    USING (
        bucket_id = 'photos'
        AND (storage.foldername(name))[1] = auth.uid()::text
    );

-- Roll members can read a photo that belongs to a roll they're in, this is what
-- lets shared-roll photos (and roll cover thumbnails) load for everyone, not just
-- the photo's owner. Joins the storage object back to its photos row by path.
DROP POLICY IF EXISTS "photos: roll members can read shared" ON storage.objects;
CREATE POLICY "photos: roll members can read shared"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (
            SELECT 1 FROM public.photos p
            WHERE storage.objects.name IN (p.storage_path, p.thumb_path, p.feed_path)
              AND p.roll_id IS NOT NULL
              AND public.is_roll_member(p.roll_id)
        )
    );

-- ============================================================
-- Account deletion (App Store Guideline 5.1.1(v) requires in-app account deletion).
-- Deleting the auth.users row cascades to public.users (ON DELETE CASCADE), which
-- cascades to that user's rolls, memberships, photos, and reports. SECURITY DEFINER
-- runs as the function owner (postgres), which can delete from the auth schema.
-- The client calls supabase.rpc("delete_account") then signs out.
-- ============================================================
CREATE OR REPLACE FUNCTION public.delete_account()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
    DELETE FROM auth.users WHERE id = auth.uid();
END;
$$;

GRANT EXECUTE ON FUNCTION public.delete_account() TO authenticated;

-- ============================================================
-- Content reports (UGC safety, Guideline 1.2). A user can report a photo they can
-- see; the row is write-only from the client (no SELECT policy) and reviewed out-of-band.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.photo_reports (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    photo_id    UUID NOT NULL REFERENCES public.photos(id) ON DELETE CASCADE,
    reporter_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    reason      TEXT,
    created_at  TIMESTAMPTZ DEFAULT NOW()
);

ALTER TABLE public.photo_reports ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "photo_reports: can file own" ON public.photo_reports;
CREATE POLICY "photo_reports: can file own"
    ON public.photo_reports FOR INSERT
    WITH CHECK (auth.uid() = reporter_id);

-- ============================================================
-- Personalization: photo captions, profile bio/avatar, and reactions.
-- ============================================================

-- A caption on your own photo (owner-editable via the existing "photos: can update own").
ALTER TABLE public.photos ADD COLUMN IF NOT EXISTS caption TEXT;

-- (photos.thumb_path is added right under the photos table, above the storage policies.)

-- Sort/triage state: new personal "instants" land unsorted (is_sorted = false) and are
-- swiped into the Darkroom (archive) or Feed (publish) via the sort deck. Roll shots skip
-- the deck (inserted sorted). Existing photos are treated as already sorted.
ALTER TABLE public.photos ADD COLUMN IF NOT EXISTS is_sorted BOOLEAN NOT NULL DEFAULT FALSE;
-- One-time backfill (run once when the column was added; NOT here, so re-running schema.sql
-- doesn't clear photos currently waiting in the sort deck):
--   UPDATE public.photos SET is_sorted = TRUE WHERE is_sorted = FALSE;

-- Profile bio + avatar (avatar_path points at one of the user's own photos in Storage).
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS bio TEXT;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS avatar_path TEXT;
-- Optional first/display name, used in greetings + shown on the profile (falls back to username).
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS display_name TEXT;
-- Profile cover/header image (its own Storage copy, independent of any photo/post).
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS cover_path TEXT;

-- Reactions to photos (mainly for shared rolls). One row per (photo, user, emoji).
CREATE TABLE IF NOT EXISTS public.photo_reactions (
    id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    photo_id   UUID NOT NULL REFERENCES public.photos(id) ON DELETE CASCADE,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    emoji      TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (photo_id, user_id, emoji)
);

ALTER TABLE public.photo_reactions ENABLE ROW LEVEL SECURITY;

-- See reactions on any photo you can see (your own, or one in a roll you belong to).
DROP POLICY IF EXISTS "reactions: visible on visible photos" ON public.photo_reactions;
CREATE POLICY "reactions: visible on visible photos"
    ON public.photo_reactions FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM public.photos p
            WHERE p.id = photo_reactions.photo_id
              AND (p.user_id = auth.uid()
                   OR (p.roll_id IS NOT NULL AND public.is_roll_member(p.roll_id)))
        )
    );

DROP POLICY IF EXISTS "reactions: add own" ON public.photo_reactions;
CREATE POLICY "reactions: add own"
    ON public.photo_reactions FOR INSERT
    WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "reactions: remove own" ON public.photo_reactions;
CREATE POLICY "reactions: remove own"
    ON public.photo_reactions FOR DELETE
    USING (auth.uid() = user_id);

-- ============================================================
-- Social layer: public profiles, a follow graph, shared posts (photos a user
-- publishes to their page/feed), and reactions + comments on those posts.
-- ============================================================

-- Public profile view, exposes only safe fields (NO email / invite code), readable
-- by any signed-in user so you can browse pages, follow people, and see comment authors.
-- New columns must be appended at the END for CREATE OR REPLACE VIEW (Postgres can't
-- reorder/rename existing view columns), decode is by name in the app, so order is irrelevant.
-- hidden_from_discovery keeps an account out of Discover's suggestions. Added as
-- supabase/migrations/2026-08-04_hidden_from_discovery.sql for the App Store Review account,
-- which must be a fully functional real account without being offered to users as someone to
-- follow. A general flag rather than a hardcoded id, so a support or demo account later needs no
-- code change.
--
-- It is a SUGGESTION FILTER, NOT A PRIVACY BOUNDARY, and the client filters on it. The account
-- stays visible in followers and roll member lists (hiding it there would mean lying about who is
-- in a roll), and its profile is still reachable by anyone who knows the username, because
-- "users: profiles readable" is USING (true) on purpose: that is what makes mentions resolve,
-- tags render names, and profiles open from a post.
ALTER TABLE public.users
    ADD COLUMN IF NOT EXISTS hidden_from_discovery boolean NOT NULL DEFAULT false;
CREATE INDEX IF NOT EXISTS users_hidden_from_discovery_idx
    ON public.users (id) WHERE hidden_from_discovery;

-- chapter_public_stats: the profile owner's own allow-list of which Chapters
-- "month in numbers" stat_key values everyone ELSE may see on their card,
-- folded in from supabase/migrations/2026-09-04_chapter_stats.sql. The column
-- (and its CHECK) live here, ahead of the users column-level SELECT GRANT
-- further down that must cover it, and ahead of the profiles view, for the
-- same load-ordering reason hidden_from_discovery/signup_ordinal do: a
-- from-scratch run reads top to bottom and the GRANT below would fail with
-- "column does not exist" otherwise. The chapter_stats() and
-- set_chapter_public_stats() functions that read/write it live later, in the
-- Chapters section, alongside profile_chapters/chapter_photos -- see that
-- section's own comment for the full visibility contract. EMPTY ARRAY means
-- "everything public" (the default, and every existing account's current
-- value), so this column changes nothing for anyone who has never opened the
-- picker; the CHECK constraint pins the array to the exact same fixed key
-- list set_chapter_public_stats() validates against, so a typo can neither
-- silently hide a real stat nor silently grant visibility to one
-- chapter_stats() does not know how to filter by.
ALTER TABLE public.users
    ADD COLUMN IF NOT EXISTS chapter_public_stats TEXT[] NOT NULL DEFAULT '{}';
-- Folded in from supabase/migrations/2026-09-05_chapter_stats_more.sql: five
-- more stat_key values (biggest_fan, top_given_reaction, golden_hour,
-- roll_mvp, longest_gap) -- see that migration and chapter_stats() below for
-- what each means. Kept byte-for-byte identical to the list
-- set_chapter_public_stats() validates against, same reasoning as before.
ALTER TABLE public.users
    DROP CONSTRAINT IF EXISTS users_chapter_public_stats_keys_check,
    ADD CONSTRAINT users_chapter_public_stats_keys_check
        CHECK (chapter_public_stats <@ ARRAY[
            'most_reacted', 'most_commented', 'reactions_received', 'comments_received',
            'top_reaction', 'busiest_day', 'night_shots', 'streak_days', 'rolls_count',
            'people_shot_with', 'first_shot', 'last_shot', 'shots',
            'biggest_fan', 'top_given_reaction', 'golden_hour', 'roll_mvp', 'longest_gap'
        ]::text[]);

-- signup_ordinal: a permanent "you are the Nth member" number, folded in from
-- supabase/migrations/2026-08-17_profile_identity.sql. Production has carried this column, its
-- backfill, both triggers below, and its GRANT since that migration ran; this file did not, until
-- now (see the NOTE this replaces, near the users column-level SELECT GRANT further down).
--
-- Nullable at first, same reason every other folded ADD COLUMN in this file is: the backfill
-- immediately below needs real NULL rows to target before NOT NULL is enforced. On a from-scratch
-- load the table is empty, so the backfill matches zero rows and the NOT NULL step is a trivial
-- no-op; both are safe to run every time this file re-runs.
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS signup_ordinal INT;

-- One-time backfill for EXISTING users, folded here as executable SQL (unlike the is_sorted
-- backfill above, which is commented out) because this one already only touches rows where
-- signup_ordinal IS NULL: re-running it against a fully-backfilled production database, or
-- running it against a brand-new empty table, both match zero rows and change nothing. Ordered by
-- created_at ascending, id as a deterministic tiebreaker for any exact-same-timestamp rows, and
-- must run before the assignment trigger below exists: that trigger derives its next number from
-- MAX(signup_ordinal), so if it started assigning to brand-new signups while older rows were still
-- NULL, a new signup could grab "#1" out from under the actual first member.
--
-- 2026-09-29: review accounts are skipped. Since 2026-09-29_review_account_takes_no_seat.sql (folded
-- at the end of this file) the App Review login holds NULL on purpose, so on a re-run it is the one
-- row this WHERE would find; it must stay NULL. (The lock trigger would also pin it on a re-run,
-- but the backfill should not depend on that.)
-- 2026-10-06 (2026-10-06_review_account_by_identity.sql): the review login is also skipped by
-- identity, its auth email, so a rename cannot make this number it on a rerun. The old name test
-- stays beside it: both only ever make this pass do less.
WITH ranked AS (
    SELECT id, ROW_NUMBER() OVER (ORDER BY created_at ASC, id ASC) AS rn
    FROM public.users
    WHERE signup_ordinal IS NULL
      AND lower(COALESCE(username, '')) !~ '^applereview[0-9]*$'
      AND NOT EXISTS (
          SELECT 1 FROM auth.users a
          WHERE a.id = public.users.id AND lower(a.email) = 'review@flim-app.com'
      )
)
UPDATE public.users u
SET signup_ordinal = ranked.rn
FROM ranked
WHERE u.id = ranked.id;

-- Was "ALTER COLUMN signup_ordinal SET NOT NULL" until 2026-09-29. Removed, not left to be undone
-- later: 2026-09-29_review_account_takes_no_seat.sql (folded at the end of this file) makes NULL
-- the review account's value, so on a production re-run SET NOT NULL would fail on that row and
-- stop the file here. The column stays nullable; the folded migration also DROPs NOT NULL.
CREATE UNIQUE INDEX IF NOT EXISTS users_signup_ordinal_unique_idx ON public.users (signup_ordinal);

-- Assignment, BEFORE INSERT. Overwrites NEW.signup_ordinal unconditionally, even if a caller
-- supplied one, so the server is the only source of truth regardless of what a crafted INSERT
-- body contains. pg_advisory_xact_lock is transaction-scoped (acquired here, released
-- automatically at COMMIT or ROLLBACK of the inserting transaction), so a second concurrent
-- signup's trigger blocks on the SAME lock until the first finishes before it can read
-- MAX(signup_ordinal), which is what makes two simultaneous signups structurally unable to
-- observe the same MAX and hand out the same number. Full sequence-vs-lock tradeoff (why a plain
-- SEQUENCE was rejected: nextval() is not transactional, so a rolled-back signup would burn a
-- number forever) lives in 2026-08-17_profile_identity.sql.
CREATE OR REPLACE FUNCTION public.assign_signup_ordinal()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_next INT;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('public.users.signup_ordinal'));
    SELECT COALESCE(MAX(signup_ordinal), 0) + 1 INTO v_next FROM public.users;
    NEW.signup_ordinal := v_next;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.assign_signup_ordinal() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS assign_signup_ordinal_trigger ON public.users;
CREATE TRIGGER assign_signup_ordinal_trigger
    BEFORE INSERT ON public.users
    FOR EACH ROW EXECUTE FUNCTION public.assign_signup_ordinal();

-- Immutability, BEFORE UPDATE. Pins signup_ordinal to its OLD value on every UPDATE,
-- unconditionally: table-level UPDATE on `users` is granted to `authenticated` (see the GRANT
-- UPDATE further down) and RLS is row-level, not column-level, so nothing else in this schema
-- stops a signed-in user from rewriting their own number without this trigger. This is a
-- SEPARATE BEFORE UPDATE trigger from lock_users_privileged_columns_trigger above (that one pins
-- id/email/invite_code/invite_uses_remaining; this one pins only signup_ordinal); Postgres runs
-- both on every UPDATE with no ordering hazard between them since they touch disjoint columns.
-- Manual correction (owner only, SQL editor):
--   ALTER TABLE public.users DISABLE TRIGGER lock_signup_ordinal_trigger;
--   UPDATE public.users SET signup_ordinal = <n> WHERE id = '<uuid>';
--   ALTER TABLE public.users ENABLE TRIGGER lock_signup_ordinal_trigger;
CREATE OR REPLACE FUNCTION public.lock_signup_ordinal()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    NEW.signup_ordinal := OLD.signup_ordinal;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_signup_ordinal() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS lock_signup_ordinal_trigger ON public.users;
CREATE TRIGGER lock_signup_ordinal_trigger
    BEFORE UPDATE ON public.users
    FOR EACH ROW EXECUTE FUNCTION public.lock_signup_ordinal();

CREATE OR REPLACE VIEW public.profiles AS
    SELECT id, username, avatar_path, bio, created_at, display_name, cover_path,
           hidden_from_discovery, signup_ordinal
    FROM public.users;

-- security_invoker = on as of 2026-09-02 (supabase/migrations/2026-09-02_profiles_security_invoker.sql).
-- The view now runs with the CALLING role's own privileges, not the view owner's. That is safe
-- because every column profiles selects is also directly readable by `authenticated` on
-- public.users, via the column-scoped SELECT grant immediately below in the
-- "Security-advisor hardening" block (id, username, avatar_path, bio, created_at, display_name,
-- cover_path, hidden_from_discovery). email and invite_code stay unreachable through profiles for
-- a reason that has nothing to do with invoker vs definer: they are simply never in that grant and
-- never in this view's SELECT list, in either mode.
--
-- READ ONLY, and the REVOKE is the part that matters, independent of invoker mode.
--
-- A single-table view like this one is AUTO-UPDATABLE, so a write through it runs with whatever
-- privileges are in force for the read (the caller's, now) and could otherwise bypass the
-- intended write path entirely. Supabase's default privileges grant INSERT/UPDATE/DELETE to anon
-- and authenticated on every new object in `public`, and a bare `GRANT SELECT` does not take those
-- away. That combination meant anyone holding the publishable key (which ships inside the app
-- binary) could PATCH or DELETE any user's row through this view, bypassing the "users: own row"
-- policy entirely. Verified against production on 2026-08-05: an unauthenticated PATCH returned
-- 200, not 403.
--
-- Nothing reads or writes profiles except SELECTs (the app writes profile fields to `users`,
-- where RLS gates them), so the view is revoked down to SELECT, for `authenticated` only. `anon`
-- held SELECT here from 2026-08-05 until 2026-09-02; nothing ever depended on it (no SQL function
-- or view reachable pre-session selects from profiles, and every app read already carries a
-- session), and under invoker mode it would only fail anyway, since anon has no SELECT grant on
-- `users` at all. Keep the REVOKE ahead of the GRANT: this file is re-run in production as the
-- standing workflow, and a re-created view picks the default privileges back up.
REVOKE ALL ON public.profiles FROM anon, authenticated;
GRANT SELECT ON public.profiles TO authenticated;

-- TRUNCATE is not subject to row level security, so the "users: own row" policy does not contain
-- it. PostgREST cannot issue one, which is the only reason this was not reachable, and that is
-- too thin a thing to rely on.
REVOKE TRUNCATE ON public.users FROM anon, authenticated;

-- FOLLOWS ----------------------------------------------------
CREATE TABLE IF NOT EXISTS public.follows (
    follower_id  UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    following_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    created_at   TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (follower_id, following_id),
    CHECK (follower_id <> following_id)
);
ALTER TABLE public.follows ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "follows: readable by authenticated" ON public.follows;
CREATE POLICY "follows: readable by authenticated"
    ON public.follows FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "follows: create own" ON public.follows;
CREATE POLICY "follows: create own"
    ON public.follows FOR INSERT WITH CHECK (auth.uid() = follower_id);

DROP POLICY IF EXISTS "follows: delete own" ON public.follows;
CREATE POLICY "follows: delete own"
    ON public.follows FOR DELETE USING (auth.uid() = follower_id);

-- ============================================================
-- Auto-follow the owner at signup.
--
-- Every new account should follow the owner from the moment it exists, at
-- his request. This fires on public.users, not auth.users / a Supabase Auth
-- hook: public.users is the row the app actually inserts on first login
-- (AuthService.completeOnboarding's `INSERT INTO users`). Defined here
-- (right after the follows table it targets) because, unlike
-- is_blocked_either_way's consumers, nothing about this function needs
-- anything defined later in this file.
--
-- Resolved by public.owner_user_id() (defined near is_owner(uuid) further
-- down this file) since 2026-09-01_pin_owner_identity_everywhere.sql. Before
-- that it matched lower(email) = lower('codyysb@gmail.com') directly: left
-- alone by 2026-08-29_close_users_privilege_escalation.sql because, unlike
-- is_owner(), this trigger grants no privilege, only an auto-follow row, so
-- a forged email here produced at worst a wrong follow target, not an
-- escalation, but three copies of "trust email" already proved to be one
-- too many, so this one was finished too.
--
-- Resilience, each one deliberate:
--   1. No owner row yet (fresh database, or the owner hasn't completed
--      onboarding on this environment) -> the EXISTS check below is FALSE ->
--      RETURN NEW immediately, no INSERT attempted. A signup must NEVER fail
--      because this could not find someone to follow. (owner_user_id()
--      always returns the same constant regardless of whether that row
--      exists here yet, unlike the old lower(email) lookup which naturally
--      returned NULL in that case, hence the explicit EXISTS check now,
--      to keep this exact early-return behaviour.)
--   2. The row being inserted IS the owner's own account -> skip before
--      attempting the INSERT. follows already has CHECK (follower_id <>
--      following_id), which would abort the very transaction that creates
--      the owner's own account if this relied on the constraint alone
--      instead of checking first — the constraint is a backstop, not the
--      mechanism.
--   3. ON CONFLICT DO NOTHING against the (follower_id, following_id) PK:
--      idempotent if this ever runs twice for the same pair.
--   4. EXCEPTION WHEN OTHERS swallows anything else unforeseen (some future
--      constraint, etc.) and still returns NEW. The one job this trigger is
--      not allowed to do is take down account creation.
--
-- push_sent is deliberately left at its column default (FALSE): a freshly
-- signed-up user auto-following the owner is a real "someone joined" event,
-- and at signup volume this is one push per new account, not a burst. That
-- is a genuine judgment call (arguably useful, arguably noise) — landed on
-- "useful" because it is low-volume by construction and mirrors what would
-- happen if that same person had tapped Follow by hand. The BACKFILL for
-- existing accounts is the actual burst case; it lives in its own one-time
-- migration (supabase/migrations/2026-08-14_auto_follow_owner_backfill.sql,
-- NOT mirrored here — see that file for why) and marks its rows
-- push_sent = TRUE up front so send-social-push's poll never fires on them.
--
-- Trigger function, not called by any client role, so no role needs
-- EXECUTE — same shape as block_severs_follows/auto_hide_reported above.
-- ============================================================
CREATE OR REPLACE FUNCTION public.auto_follow_owner()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_owner_id UUID := public.owner_user_id();
BEGIN
    IF NEW.id = v_owner_id THEN
        RETURN NEW;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.users WHERE id = v_owner_id) THEN
        RETURN NEW;
    END IF;

    INSERT INTO public.follows (follower_id, following_id)
    VALUES (NEW.id, v_owner_id)
    ON CONFLICT (follower_id, following_id) DO NOTHING;

    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.auto_follow_owner() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS auto_follow_owner_trigger ON public.users;
CREATE TRIGGER auto_follow_owner_trigger
    AFTER INSERT ON public.users
    FOR EACH ROW EXECUTE FUNCTION public.auto_follow_owner();

-- To undo (two statements):
--   1. DROP TRIGGER IF EXISTS auto_follow_owner_trigger ON public.users;
--      -- stops future signups from auto-following the owner.
--   2. See supabase/migrations/2026-08-14_auto_follow_owner_backfill.sql
--      for the matching DELETE that removes exactly the rows the backfill
--      created (nothing this trigger created — those are ordinary follows
--      indistinguishable from, and as reversible as, any user tapping
--      Follow themselves, i.e. by that user unfollowing in the app).

-- POSTS ------------------------------------------------------
-- storage_path + taken_at are denormalized from the photo so the feed needs no
-- cross-user access to the photos table; posts themselves are public to signed-in users.
CREATE TABLE IF NOT EXISTS public.posts (
    id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id      UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    photo_id     UUID NOT NULL REFERENCES public.photos(id) ON DELETE CASCADE,
    storage_path TEXT NOT NULL,
    taken_at     TIMESTAMPTZ NOT NULL,
    caption      TEXT,
    created_at   TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (user_id, photo_id)
);
ALTER TABLE public.posts ENABLE ROW LEVEL SECURITY;
-- Thumbnail denormalized from the photo (see photos.thumb_path), so the feed loads small.
ALTER TABLE public.posts ADD COLUMN IF NOT EXISTS thumb_path TEXT;
-- Mid-size feed rendition denormalized from the photo (see photos.feed_path above, and the
-- "Feed-size rendition" section below). Moved up for the same reason as photos.feed_path: the
-- "posts: readable when shared to a post" storage policy defined shortly after this table
-- already reads po.feed_path.
ALTER TABLE public.posts ADD COLUMN IF NOT EXISTS feed_path TEXT;
-- Marked once the push scanner has processed this post (tag + caption-mention notifications).
ALTER TABLE public.posts ADD COLUMN IF NOT EXISTS push_sent BOOLEAN DEFAULT FALSE;

-- Transitional, author-only. Production's reads were first USING (true); this name is dropped
-- for good further down ("posts: readable by followers", folded in from
-- 2026-09-13_followers_only_reads.sql), so the final state is unaffected. It is narrow here so a
-- run of this file that stops partway (or a re-run against production) never leaves every post
-- readable by every signed-in user in between.
DROP POLICY IF EXISTS "posts: readable by authenticated" ON public.posts;
CREATE POLICY "posts: readable by authenticated"
    ON public.posts FOR SELECT TO authenticated USING (auth.uid() = user_id);

-- A post must be attributed to the caller (unchanged) AND reference a photo the caller can
-- actually see: their own, or any photo in a roll they're a member of, sharing a roll-mate's
-- shot to your own page is a real feature (anyone in the roll can share anything in it), not a
-- gap. Before this, the WITH CHECK only verified the former: nothing tied photo_id to something
-- the poster was actually allowed to see, so a forged INSERT (bypassing the app's UI, which only
-- ever offers photo_ids it legitimately fetched) could have turned ANY photo in the database, 
-- including someone else's private, non-roll shot, into a public post, since "posts: readable
-- by authenticated" and the storage read policy both key off the post existing, not off the
-- underlying photo's own visibility. `NOT p.hidden` is explicit here rather than assumed via
-- `photos`' own SELECT policies (own-photo visibility deliberately ignores hidden, so a reported
-- photo could otherwise still be freshly shared by its owner even after auto-hiding).
DROP POLICY IF EXISTS "posts: create own" ON public.posts;
CREATE POLICY "posts: create own"
    ON public.posts FOR INSERT WITH CHECK (
        auth.uid() = user_id
        AND EXISTS (
            SELECT 1 FROM public.photos p
            WHERE p.id = photo_id
              AND NOT p.hidden
              AND (p.user_id = auth.uid() OR (p.roll_id IS NOT NULL AND public.is_roll_member(p.roll_id)))
        )
    );

DROP POLICY IF EXISTS "posts: update own" ON public.posts;
CREATE POLICY "posts: update own"
    ON public.posts FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "posts: delete own" ON public.posts;
CREATE POLICY "posts: delete own"
    ON public.posts FOR DELETE USING (auth.uid() = user_id);

-- A photo shared to a post is readable in Storage by any signed-in user.
-- ⚠️ Every rendition column must be listed here. When a new rendition path is
-- added to posts (thumb_path, feed_path, …), it MUST be added to this IN list, 
-- feed_path was missed for 2 days and no one could load anyone else's feed
-- images (sign → 400; authors unaffected via the own-folder policy, so it
-- only surfaces cross-account).
DROP POLICY IF EXISTS "photos: readable when shared to a post" ON storage.objects;
CREATE POLICY "photos: readable when shared to a post"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (SELECT 1 FROM public.posts po
                    WHERE storage.objects.name IN (po.storage_path, po.thumb_path, po.feed_path))
    );

-- A photo used as someone's avatar is readable by any signed-in user (so avatars load
-- on pages, feed cards, etc. even when that photo was never shared as a post).
DROP POLICY IF EXISTS "photos: readable when set as avatar" ON storage.objects;
CREATE POLICY "photos: readable when set as avatar"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (SELECT 1 FROM public.users u WHERE u.avatar_path = storage.objects.name)
    );

-- A profile cover image is readable by any signed-in user.
DROP POLICY IF EXISTS "photos: readable when set as cover" ON storage.objects;
CREATE POLICY "photos: readable when set as cover"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (SELECT 1 FROM public.users u WHERE u.cover_path = storage.objects.name)
    );

-- POST REACTIONS ---------------------------------------------
CREATE TABLE IF NOT EXISTS public.post_reactions (
    id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    post_id    UUID NOT NULL REFERENCES public.posts(id) ON DELETE CASCADE,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    emoji      TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (post_id, user_id, emoji)
);
ALTER TABLE public.post_reactions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "post_reactions: readable" ON public.post_reactions;
CREATE POLICY "post_reactions: readable"
    ON public.post_reactions FOR SELECT TO authenticated USING (true);
DROP POLICY IF EXISTS "post_reactions: add own" ON public.post_reactions;
CREATE POLICY "post_reactions: add own"
    ON public.post_reactions FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "post_reactions: remove own" ON public.post_reactions;
CREATE POLICY "post_reactions: remove own"
    ON public.post_reactions FOR DELETE USING (auth.uid() = user_id);

-- POST TAGS (people tagged on the photo, Instagram-style) -----
CREATE TABLE IF NOT EXISTS public.post_tags (
    id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    post_id        UUID NOT NULL REFERENCES public.posts(id) ON DELETE CASCADE,
    tagged_user_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    x              DOUBLE PRECISION NOT NULL,   -- 0..1 normalized position on the photo
    y              DOUBLE PRECISION NOT NULL,
    created_at     TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (post_id, tagged_user_id)
);
ALTER TABLE public.post_tags ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "post_tags: readable" ON public.post_tags;
CREATE POLICY "post_tags: readable"
    ON public.post_tags FOR SELECT TO authenticated USING (true);
-- Only the post's owner can add/remove tags on it.
DROP POLICY IF EXISTS "post_tags: owner adds" ON public.post_tags;
CREATE POLICY "post_tags: owner adds"
    ON public.post_tags FOR INSERT WITH CHECK (
        EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_id AND p.user_id = auth.uid())
    );
DROP POLICY IF EXISTS "post_tags: owner removes" ON public.post_tags;
CREATE POLICY "post_tags: owner removes"
    ON public.post_tags FOR DELETE USING (
        EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_id AND p.user_id = auth.uid())
    );

-- Push notifications for a tag added AFTER its post was already announced ("Edit tags",
-- FeedService.setTags): the "New posts" block in send-social-push only scans posts where
-- push_sent = false, so a tag added once that flips true would otherwise never be picked up by
-- anything. post_tags already has its own `id` primary key (unlike comment_likes, which needed a
-- surrogate added in 2026-08-12_comment_likes_push_sent.sql), so only push_sent itself is needed
-- here, no id column. The one-time backfill that marks every PRE-EXISTING tag row
-- push_sent = TRUE (so the first poll after this column exists doesn't blast a push for every tag
-- ever created) deliberately does NOT live here; see
-- supabase/migrations/2026-08-17_post_tags_push_sent.sql for why and run it before this file is
-- re-applied against a database that already has this column.
ALTER TABLE public.post_tags ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
CREATE INDEX IF NOT EXISTS post_tags_unpushed_idx ON public.post_tags (push_sent) WHERE push_sent = FALSE;

-- POST COMMENTS ----------------------------------------------
CREATE TABLE IF NOT EXISTS public.post_comments (
    id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    post_id    UUID NOT NULL REFERENCES public.posts(id) ON DELETE CASCADE,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    body       TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.post_comments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "post_comments: readable" ON public.post_comments;
CREATE POLICY "post_comments: readable"
    ON public.post_comments FOR SELECT TO authenticated USING (true);
DROP POLICY IF EXISTS "post_comments: add own" ON public.post_comments;
CREATE POLICY "post_comments: add own"
    ON public.post_comments FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "post_comments: delete own" ON public.post_comments;
CREATE POLICY "post_comments: delete own"
    ON public.post_comments FOR DELETE USING (auth.uid() = user_id);

-- Likes on comments (so comments can be hearted + ranked "most relevant").
CREATE TABLE IF NOT EXISTS public.comment_likes (
    comment_id UUID NOT NULL REFERENCES public.post_comments(id) ON DELETE CASCADE,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (comment_id, user_id)
);
ALTER TABLE public.comment_likes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "comment_likes: readable" ON public.comment_likes;
CREATE POLICY "comment_likes: readable"
    ON public.comment_likes FOR SELECT TO authenticated USING (true);
DROP POLICY IF EXISTS "comment_likes: add own" ON public.comment_likes;
CREATE POLICY "comment_likes: add own"
    ON public.comment_likes FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "comment_likes: remove own" ON public.comment_likes;
CREATE POLICY "comment_likes: remove own"
    ON public.comment_likes FOR DELETE USING (auth.uid() = user_id);

-- Push notifications for comment likes ("<name> liked your comment"), same poll +
-- push_sent-flag pattern as every other table send-social-push scans. comment_likes'
-- primary key is the composite (comment_id, user_id) above and stays that way; `id` is a
-- surrogate added ONLY so a batch of likes can be marked done with `.in("id", ids)`, the
-- same shape post_reactions/photo_reactions/post_comments/photo_comments already use,
-- instead of one UPDATE per (comment_id, user_id) pair. gen_random_uuid() is volatile, so
-- backfilling this column assigns a genuinely distinct id to every existing row.
-- The one-time backfill that marks every PRE-EXISTING like push_sent = TRUE (so the first
-- poll after deploy doesn't blast a push for the entire historical table) deliberately does
-- NOT live here; see supabase/migrations/2026-08-12_comment_likes_push_sent.sql for why and
-- run it before this file is re-applied against a database that already has that column.
ALTER TABLE public.comment_likes ADD COLUMN IF NOT EXISTS id UUID NOT NULL DEFAULT gen_random_uuid();
ALTER TABLE public.comment_likes ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
CREATE UNIQUE INDEX IF NOT EXISTS comment_likes_id_idx ON public.comment_likes (id);
CREATE INDEX IF NOT EXISTS comment_likes_unpushed_idx ON public.comment_likes (push_sent) WHERE push_sent = FALSE;

-- ROLL PHOTO COMMENTS -----------------------------------------
-- Comments on a shared roll's photos. Visible to roll members; notifications go only to the
-- photo's owner + people already in that photo's thread (see send-social-push), never the
-- whole roll.
CREATE TABLE IF NOT EXISTS public.photo_comments (
    id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    photo_id   UUID NOT NULL REFERENCES public.photos(id) ON DELETE CASCADE,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    body       TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
ALTER TABLE public.photo_comments ENABLE ROW LEVEL SECURITY;
CREATE INDEX IF NOT EXISTS photo_comments_photo_idx ON public.photo_comments (photo_id);

DROP POLICY IF EXISTS "photo_comments: readable by roll members" ON public.photo_comments;
CREATE POLICY "photo_comments: readable by roll members"
    ON public.photo_comments FOR SELECT TO authenticated
    USING (EXISTS (SELECT 1 FROM public.photos p WHERE p.id = photo_id
                   AND (p.user_id = auth.uid() OR public.is_roll_member(p.roll_id))));
DROP POLICY IF EXISTS "photo_comments: insert as roll member" ON public.photo_comments;
CREATE POLICY "photo_comments: insert as roll member"
    ON public.photo_comments FOR INSERT TO authenticated
    WITH CHECK (user_id = auth.uid()
                AND EXISTS (SELECT 1 FROM public.photos p WHERE p.id = photo_id
                            AND public.is_roll_member(p.roll_id)));
DROP POLICY IF EXISTS "photo_comments: delete own" ON public.photo_comments;
CREATE POLICY "photo_comments: delete own"
    ON public.photo_comments FOR DELETE USING (user_id = auth.uid());

-- Per-user, per-roll notification mute (so a busy roll can be silenced without leaving it).
CREATE TABLE IF NOT EXISTS public.roll_notification_mutes (
    roll_id UUID NOT NULL REFERENCES public.rolls(id) ON DELETE CASCADE,
    user_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    PRIMARY KEY (roll_id, user_id)
);
ALTER TABLE public.roll_notification_mutes ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "roll_mutes: own" ON public.roll_notification_mutes;
CREATE POLICY "roll_mutes: own"
    ON public.roll_notification_mutes FOR ALL
    USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

-- BLOCKS + USER REPORTS (UGC safety) --------------------------
CREATE TABLE IF NOT EXISTS public.blocks (
    blocker_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    blocked_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (blocker_id, blocked_id),
    CHECK (blocker_id <> blocked_id)
);
ALTER TABLE public.blocks ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "blocks: readable own" ON public.blocks;
CREATE POLICY "blocks: readable own"
    ON public.blocks FOR SELECT TO authenticated USING (auth.uid() = blocker_id);
DROP POLICY IF EXISTS "blocks: create own" ON public.blocks;
CREATE POLICY "blocks: create own"
    ON public.blocks FOR INSERT WITH CHECK (auth.uid() = blocker_id);
DROP POLICY IF EXISTS "blocks: delete own" ON public.blocks;
CREATE POLICY "blocks: delete own"
    ON public.blocks FOR DELETE USING (auth.uid() = blocker_id);

CREATE TABLE IF NOT EXISTS public.user_reports (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    reporter_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    reported_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    reason      TEXT,
    created_at  TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.user_reports ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "user_reports: file own" ON public.user_reports;
CREATE POLICY "user_reports: file own"
    ON public.user_reports FOR INSERT WITH CHECK (auth.uid() = reporter_id);

-- ============================================================
-- Optional cron: auto-mark developed photos server-side.
-- Supabase Dashboard → Database → Functions (or schedule via pg_cron).
-- ============================================================
CREATE OR REPLACE FUNCTION public.mark_developed_photos()
RETURNS void
LANGUAGE sql
AS $$
    UPDATE public.photos
    SET is_developed = TRUE
    WHERE is_developed = FALSE
      AND develops_at <= NOW();
$$;

-- ============================================================
-- Invite allowlist seed
-- Add the owner up-front so you can't lock yourself out. Add friends the
-- same way (email is lower-cased on check, so case here doesn't matter):
--   INSERT INTO public.allowed_emails (email, note) VALUES ('them@x.com', 'Jamie');
-- ============================================================
INSERT INTO public.allowed_emails (email, note)
VALUES ('codyysb@gmail.com', 'owner')
ON CONFLICT (email) DO NOTHING;

-- ============================================================
-- Auto-moderation (Guideline 1.2)
-- Once a photo is reported by >= 2 DISTINCT users, hide it (and any feed posts of it) pending
-- review. The client filters hidden content out of feeds + shared rolls. Review/restore from the
-- dashboard: SELECT * FROM photos WHERE hidden;  then UPDATE ... SET hidden = FALSE (or delete).
--
-- photos.hidden itself is added earlier now (right after the photos table, near line 65), for
-- the same "a policy defined before this section already reads it" reason as photos.feed_path.
-- posts.hidden's first read (the "readable when shared to a post" storage policy) comes after
-- this point, so it can stay here.
-- ============================================================
ALTER TABLE public.posts ADD COLUMN IF NOT EXISTS hidden BOOLEAN NOT NULL DEFAULT FALSE;

CREATE OR REPLACE FUNCTION public.auto_hide_reported()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF (SELECT COUNT(DISTINCT reporter_id) FROM public.photo_reports WHERE photo_id = NEW.photo_id) >= 2 THEN
        UPDATE public.photos SET hidden = TRUE WHERE id = NEW.photo_id;
        UPDATE public.posts  SET hidden = TRUE WHERE photo_id = NEW.photo_id;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS auto_hide_reported_trigger ON public.photo_reports;
CREATE TRIGGER auto_hide_reported_trigger
    AFTER INSERT ON public.photo_reports
    FOR EACH ROW EXECUTE FUNCTION public.auto_hide_reported();

-- ============================================================
-- Auto-moderation, enforced at RLS (not just client-side).
-- The four policies this section touches gate "can you see this content" (rows AND storage
-- bytes) and were defined before `hidden` existed on this table, so `NOT hidden` couldn't be
-- added inline back then without breaking a from-scratch run of this file. Without this, "the
-- client filters hidden content out" was the ONLY enforcement: a reported-and-hidden photo or
-- post was still fully readable by calling the Supabase REST/Storage API directly, bypassing the
-- app UI entirely, RLS is the actual security boundary, a client query filter is not. Owners
-- keep seeing their own hidden photo ("photos: own photos" is untouched), hiding is about
-- hiding FROM OTHERS, not from yourself, and the dashboard review/restore flow above still needs
-- a way for that to make sense.
--
-- "photos: roll members can see" and "posts: readable by authenticated" are NOT redefined here:
-- both are redefined again, further down, by the block-enforcement section (search
-- "READ policies: drop the blocked party's content from every shared surface"), and since this
-- file runs top to bottom with DROP POLICY IF EXISTS + CREATE POLICY, whichever definition runs
-- last wins, a `NOT hidden` predicate added here would be silently discarded the moment the
-- block-enforcement section's own CREATE POLICY for the same two names runs after it. The
-- `NOT hidden` check for those two lives on the block-enforcement versions instead, alongside
-- the block check, so it actually survives a full run of this file.
-- ============================================================
-- ⚠️ These two are redefined AGAIN, further down, by the block-enforcement
-- section (search "READ policies: drop the blocked party's content from every
-- shared surface"), which is where the block predicate actually gets added.
-- It cannot be added here: public.is_blocked_either_way is not created until
-- that later section, and CREATE POLICY resolves function calls in its USING
-- clause at creation time, so referencing it here would fail on a from-scratch
-- run of this file (function does not exist yet). Same reasoning the comment
-- above already documents for NOT hidden on the two table-level policies.
DROP POLICY IF EXISTS "photos: roll members can read shared" ON storage.objects;
CREATE POLICY "photos: roll members can read shared"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (
            SELECT 1 FROM public.photos p
            WHERE storage.objects.name IN (p.storage_path, p.thumb_path, p.feed_path)
              AND p.roll_id IS NOT NULL
              AND NOT p.hidden
              AND public.is_roll_member(p.roll_id)
        )
    );

DROP POLICY IF EXISTS "photos: readable when shared to a post" ON storage.objects;
CREATE POLICY "photos: readable when shared to a post"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (SELECT 1 FROM public.posts po
                    WHERE storage.objects.name IN (po.storage_path, po.thumb_path, po.feed_path)
                      AND NOT po.hidden)
    );

-- ============================================================
-- Indexes on hot query paths (Postgres does NOT auto-index foreign keys).
-- Cheap now, and they keep the feed / rolls / activity queries index-backed as data grows.
-- ============================================================
CREATE INDEX IF NOT EXISTS posts_user_created_idx      ON public.posts (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS posts_photo_idx             ON public.posts (photo_id);
CREATE INDEX IF NOT EXISTS photos_user_idx             ON public.photos (user_id, taken_at DESC);
CREATE INDEX IF NOT EXISTS photos_roll_idx             ON public.photos (roll_id, develops_at DESC);
-- photos_roll_user_idx: folded in from supabase/migrations/2026-08-17_profile_identity.sql
-- alongside the badge system further down this file (see "Badges" below). Neither
-- photos_user_idx nor photos_roll_idx above serves "this user's photos within this
-- specific roll" well, which is the shape the full_roll/cover_to_cover badge predicates
-- run on every profile view. Partial on roll_id IS NOT NULL since that's the only case
-- either predicate ever hits.
CREATE INDEX IF NOT EXISTS photos_roll_user_idx
    ON public.photos (roll_id, user_id)
    WHERE roll_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS post_comments_post_idx      ON public.post_comments (post_id);
CREATE INDEX IF NOT EXISTS post_reactions_post_idx     ON public.post_reactions (post_id);
-- post_reactions_user_idx: folded in from supabase/migrations/2026-09-05_chapter_stats_more.sql.
-- chapter_stats()'s top_given_reaction key filters post_reactions directly by reactor
-- (pr.user_id = p_profile_id), with no post_id to lean on the index above.
CREATE INDEX IF NOT EXISTS post_reactions_user_idx     ON public.post_reactions (user_id);
CREATE INDEX IF NOT EXISTS follows_follower_idx        ON public.follows (follower_id);
CREATE INDEX IF NOT EXISTS follows_following_idx       ON public.follows (following_id);
CREATE INDEX IF NOT EXISTS post_tags_tagged_idx        ON public.post_tags (tagged_user_id);
CREATE INDEX IF NOT EXISTS roll_members_user_idx       ON public.roll_members (user_id);
CREATE INDEX IF NOT EXISTS photo_reports_photo_idx     ON public.photo_reports (photo_id);
CREATE INDEX IF NOT EXISTS blocks_blocker_idx          ON public.blocks (blocker_id);

-- ============================================================
-- Feed-size rendition (egress): a ~1400px mid-size JPEG uploaded alongside the full image.
-- The feed downloads this (~250KB) instead of the full 2048px file (~700KB), pixel-identical
-- at feed-card width. Full image still used for full-screen / zoom / save. Older photos have
-- NULL and fall back to storage_path.
--
-- The two ADD COLUMN statements that used to live here now run right after the photos/posts
-- CREATE TABLE blocks (near lines 44 and 632) instead: the storage policies defined shortly
-- after each table already SELECT feed_path, and a fresh top-to-bottom run errored with
-- "column p.feed_path does not exist" before that column existed. Left as a marker so the
-- column's purpose stays documented at the point it was originally introduced.
-- ============================================================

-- ============================================================
-- Security-advisor hardening (2026-07). All applied live; kept here as source of truth.
-- ============================================================
-- profiles ran with the VIEW OWNER's rights, not the querying user's, from when this view was
-- introduced through 2026-09-01. That was load-bearing at the time: the column-level grants on
-- `users` below did not yet cover every column the view selected, so a caller running as itself
-- (security_invoker) could not have read them directly, and turning it on would have made every
-- profile read fail with "permission denied for table users" -- no handles, no avatars, no
-- mentions, no profile pages, app-wide. (Verified against production 2026-08-08:
-- pg_class.reloptions for this view was NULL, i.e. security_invoker was OFF and always had been,
-- despite once being listed under a header claiming "all applied live".)
--
-- As of 2026-09-02 (supabase/migrations/2026-09-02_profiles_security_invoker.sql), that premise no
-- longer holds: the GRANT immediately below now covers every column public.profiles selects,
-- hidden_from_discovery and signup_ordinal included, so the view is safe to run as invoker and
-- now does. The reason
-- it is now SAFE is exactly this GRANT plus the "users: profiles readable" USING (true) policy
-- below -- not anything about the view itself. What still keeps `email` and `invite_code` out of
-- reach is unrelated to invoker vs definer in either direction: they are simply never listed in
-- this GRANT and never in the view's SELECT list. `anon` has no profile access at all now, by
-- design (see the view's own comment above): it never had a SELECT grant on `users`, so an anon
-- profiles read fails immediately under invoker mode instead of silently running as the owner.
ALTER VIEW public.profiles SET (security_invoker = on);

-- users: any signed-in user may read rows, but ONLY the safe profile columns.
-- email + invite_code are excluded from the grant → unreadable via the API for OTHER users
-- (this also closed a leak where roll co-members could select each other's email).
DROP POLICY IF EXISTS "users: visible to co-members" ON public.users;
DROP POLICY IF EXISTS "users: profiles readable" ON public.users;
CREATE POLICY "users: profiles readable" ON public.users FOR SELECT TO authenticated USING (true);
REVOKE SELECT ON public.users FROM anon, authenticated;
-- hidden_from_discovery: added 2026-09-02 so this list covers every column public.profiles
-- selects, matching the view's own security_invoker note above.
--
-- signup_ordinal: folded in here (found 2026-09-03) alongside its column, backfill, and both
-- triggers, added earlier in this file next to the `profiles` view definition -- see the block
-- starting "signup_ordinal: a permanent 'you are the Nth member' number" above. Production has
-- carried this exact GRANT since 2026-08-17_profile_identity.sql; this file previously did not,
-- so a from-scratch load used to diverge from production on this one column. It no longer does.
GRANT SELECT (id, username, avatar_path, bio, created_at, display_name, cover_path,
              hidden_from_discovery, signup_ordinal) ON public.users TO authenticated;

-- chapter_public_stats: a SEPARATE grant, not folded into the list above,
-- because it is NOT one of the columns public.profiles selects (see the
-- Chapters section's own comment on this column for why -- no client
-- surface needs another profile's pick list, only a caller reading their
-- OWN row for the settings screen does). Still column-scoped, same
-- REVOKE-then-GRANT discipline: the REVOKE SELECT above already covers
-- this column too since it runs table-wide.
GRANT SELECT (chapter_public_stats) ON public.users TO authenticated;

-- INSERT/UPDATE/DELETE: column-scoped, same discipline as SELECT above.
-- Supabase's default privileges hand INSERT/UPDATE/DELETE to anon AND
-- authenticated on every new table in public, TABLE-WIDE (every column,
-- including email/invite_code/invite_uses_remaining/id) unless explicitly
-- taken back — this REVOKE + re-GRANT is that takeback. Closed as
-- 2026-08-29_close_users_privilege_escalation.sql: the table-wide UPDATE
-- combined with the row-level-only "users: own row" policy let any signed-in
-- user PATCH their own row's `email` to the owner's, which is the sole input
-- is_owner() used to trust (see that function below). REVOKE must run before
-- each GRANT, every time this file re-runs, for the same reason the SELECT
-- REVOKE above does: a bare GRANT does not remove the wider default.
REVOKE INSERT, UPDATE, DELETE ON public.users FROM anon, authenticated;
-- Signup only (AuthService.setUsername's InsertUser). The caller already
-- holds a session before this INSERT runs, so `anon` never needs it.
GRANT INSERT (id, email, username, invite_code, display_name) ON public.users TO authenticated;
-- Every column the client legitimately updates directly. displayed_badges
-- goes through set_displayed_badges() (SECURITY DEFINER); signup_ordinal,
-- invite_uses_remaining, email, invite_code and id have no direct-UPDATE
-- client path at all, by design, and are deliberately not listed here.
GRANT UPDATE (username, display_name, bio, avatar_path, cover_path) ON public.users TO authenticated;
-- No DELETE grant to anyone: account deletion runs through the SECURITY
-- DEFINER public.delete_account() RPC, whose `DELETE FROM auth.users`
-- cascades to this table via the id column's own FK, with the function
-- OWNER's privileges — independent of what authenticated/anon hold here.

-- Your OWN full row (incl. email + invite_code) via a locked-down RPC.
CREATE OR REPLACE FUNCTION public.get_own_profile()
RETURNS public.users
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$ SELECT * FROM public.users WHERE id = auth.uid() $$;
REVOKE ALL ON FUNCTION public.get_own_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_own_profile() TO authenticated;

-- Your OWN remaining invite count, and nothing else's. Zero parameters and
-- auth.uid() pinned inside the SECURITY DEFINER body, so there is no argument
-- a caller could pass to read someone else's row. An RPC rather than a
-- `profiles` column because that view deliberately excludes every invite
-- field, same leak class the view already closed for email/invite_code.
-- NULL return means unlimited (see the invite_uses_remaining column comment
-- above); any other value, including 0, is the caller's real remaining count.
CREATE OR REPLACE FUNCTION public.get_own_invite_quota()
RETURNS INT
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$ SELECT invite_uses_remaining FROM public.users WHERE id = auth.uid() $$;
REVOKE ALL ON FUNCTION public.get_own_invite_quota() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_own_invite_quota() TO authenticated;

-- Your OWN invite history: who you've invited (handle, or NULL if they have
-- not signed up yet), when, and whether they've taken a photo since. Full
-- reasoning (the note-match regex, why allowed_emails.email never leaves this
-- function, the account-deletion behavior, and why blocking is deliberately
-- NOT applied here) lives in
-- supabase/migrations/2026-08-29_get_own_invites_sent.sql -- read that before
-- touching this function.
CREATE OR REPLACE FUNCTION public.get_own_invites_sent()
RETURNS TABLE (
    handle    TEXT,
    sent_at   TIMESTAMPTZ,
    activated BOOLEAN
)
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
    SELECT
        u.username AS handle,
        ae.added_at AS sent_at,
        EXISTS (
            SELECT 1 FROM public.photos p WHERE p.user_id = u.id
        ) AS activated
    FROM public.allowed_emails ae
    LEFT JOIN public.users u ON lower(u.email) = ae.email
    WHERE auth.uid() IS NOT NULL
      AND ae.note ~ ('^invited_by:' || auth.uid()::text || '$')
    ORDER BY ae.added_at ASC;
$$;
REVOKE ALL ON FUNCTION public.get_own_invites_sent() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_own_invites_sent() TO authenticated;

-- Function hygiene: pin the one mutable search_path; internal functions unreachable via RPC;
-- signed-in-only actions closed to anon. is_email_allowed stays anon-callable BY DESIGN
-- (the invite gate runs before sign-in; it returns only a boolean).
ALTER FUNCTION public.mark_developed_photos() SET search_path = public;
REVOKE EXECUTE ON FUNCTION public.auto_hide_reported() FROM PUBLIC, anon, authenticated;
-- rls_auto_enable() exists only in the live DB (event-trigger helper, never mirrored here);
-- guard the REVOKE so a fresh run of this file doesn't abort on the missing function.
DO $$
BEGIN
  IF to_regprocedure('public.rls_auto_enable()') IS NOT NULL THEN
    REVOKE EXECUTE ON FUNCTION public.rls_auto_enable() FROM PUBLIC, anon, authenticated;
  END IF;
END $$;
REVOKE EXECUTE ON FUNCTION public.mark_developed_photos() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.delete_account() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.join_roll(text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_roll_member(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_roll_developed(uuid) FROM PUBLIC, anon;
-- These three were the only functions in the file revoked without being granted back, relying
-- silently on Supabase's default privileges having handed `authenticated` execute when they were
-- first created. Production is fine, because that grant has never been disturbed. A genuine
-- rebuild from this file was not: `authenticated` came out with no execute on any of them, which
-- breaks join_roll outright and, worse, breaks every RLS policy that calls is_roll_member or
-- is_roll_developed inside USING or WITH CHECK, across photos, rolls, roll_members,
-- photo_comments, photo_reactions, post_tags and roll_notification_mutes, for every signed-in
-- user at once. Relying on a platform default is not the same as stating the grant.
GRANT EXECUTE ON FUNCTION public.join_roll(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_roll_member(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_roll_developed(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.is_email_allowed(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_email_allowed(text) TO anon, authenticated;

-- Accepted advisor remainders (intentional):
--  * allowed_emails: RLS on, no policies = deny-all to clients (read via is_email_allowed only).
--  * pg_net in public: the extension does not support SET SCHEMA; its callable API lives in `net`.
--  * leaked-password protection (HIBP): Pro-plan feature, enable in dashboard after upgrading.

-- ============================================================
-- Covered posts: a bounded set of POSTS hidden from everyone except their
-- authors and the owner. Applied separately as
-- supabase/migrations/2026-08-12_covered_posts.sql (that file also carries
-- the one-time username-keyed seed, deliberately NOT mirrored here; this
-- file is re-run in production as the standing workflow, and re-seeding on
-- every run is not what a schema source of truth should do).
--
-- This restricts who can SEE a bounded set of posts. It does not touch
-- accounts, follows, comments, reactions, Discover, or search, and it does
-- not restrict what the covered authors themselves can see — their own
-- feeds, search, and everyone else's non-covered posts are all unaffected.
--
-- Membership AND the window are DATA (public.covered_post_windows), not
-- literals in a policy body. The window is compared only against a POST's
-- OWN created_at, never against now() — this is a permanent restriction on
-- WHICH posts are covered, not a timer, and it must never be turned into
-- one: adding any now()-relative clause here would silently republish these
-- posts on a schedule nobody asked for. Flip every row's `active` to FALSE
-- and both predicates below evaluate back to their pre-covered-posts value
-- (unconditionally TRUE) with no other change, because post_is_covered
-- short-circuits to FALSE the moment no matching row is active.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.covered_post_windows (
    user_id      UUID PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
    window_start TIMESTAMPTZ NOT NULL,
    window_end   TIMESTAMPTZ NOT NULL,
    active       BOOLEAN NOT NULL DEFAULT TRUE,
    created_at   TIMESTAMPTZ DEFAULT NOW(),
    CHECK (window_end > window_start)
);
ALTER TABLE public.covered_post_windows ENABLE ROW LEVEL SECURITY;
-- No policies -> deny-all to every client role, same shape as
-- allowed_emails above. Readable only through the SECURITY DEFINER helpers
-- below; writable only via the SQL editor / service role.

-- The single pinned owner constant, added by
-- 2026-09-01_pin_owner_identity_everywhere.sql. Same UUID
-- 2026-08-29_close_users_privilege_escalation.sql pinned directly into
-- is_owner()/is_owner(uuid); f43287d4-f239-415b-af45-650bbee62e83, signup_ordinal
-- 1, per the owner. Both is_owner() and is_owner(uuid) below read it from
-- here instead of repeating the literal, and so do the auto-follow trigger
-- further down this file and send-social-push/send-daily-digest (via RPC,
-- since those run under the service role, not `authenticated`): one place
-- spells out the UUID, everything else calls this. It carries no privilege
-- by itself (it returns an identifier, not a boolean gate), and that
-- identifier is already discoverable by any authenticated client today:
-- every account auto-follows the owner at signup, and "follows: readable by
-- authenticated" already exposes every row of public.follows. Even so, anon
-- is revoked, same as every other signed-in-only RPC in this schema: nothing
-- needs it (no unauthenticated Swift call path exists, and both edge
-- functions run as service_role), so it stays narrow on general
-- least-privilege grounds rather than because holding it back is load
-- bearing. Plain SECURITY INVOKER SQL: it touches no table, so there is
-- nothing for a caller's privileges to matter to.
CREATE OR REPLACE FUNCTION public.owner_user_id()
RETURNS UUID
LANGUAGE sql
STABLE
AS $$
    SELECT 'f43287d4-f239-415b-af45-650bbee62e83'::uuid;
$$;
REVOKE ALL ON FUNCTION public.owner_user_id() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.owner_user_id() FROM anon;
GRANT EXECUTE ON FUNCTION public.owner_user_id() TO authenticated, service_role;

-- Owner exemption, tested by uuid so it composes inside a two-argument
-- visibility predicate the same way is_blocked_either_way(a, b) does. This
-- is a NEW OVERLOAD of is_owner() (no args, defined further down this file
-- for the admin dashboard's RPCs); that function is untouched, its calls are
-- unaffected. Created here defensively with CREATE OR REPLACE rather than
-- assumed to already exist, so this file has no ordering dependency on any
-- other migration having run first.
--
-- Re-pointed at the owner's immutable auth id by
-- 2026-08-29_close_users_privilege_escalation.sql, replacing a
-- lower(email) = lower('codyysb@gmail.com') comparison: email was a plain
-- client-writable column (AuthService.setUsername's signup INSERT accepts
-- an arbitrary email), so any signed-in account could make this TRUE for
-- itself with one write. id is the primary key, is pinned to auth.uid() by
-- the "users: own row" RLS policy, and is what every foreign key in this
-- schema actually references — it cannot be claimed by another account the
-- way email could. Body updated by
-- 2026-09-01_pin_owner_identity_everywhere.sql to read the constant from
-- owner_user_id() instead of repeating the literal; behaviour unchanged.
CREATE OR REPLACE FUNCTION public.is_owner(p_user UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_user = public.owner_user_id();
$$;
REVOKE ALL ON FUNCTION public.is_owner(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.is_owner(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.is_owner(uuid) TO authenticated;

-- TRUE only when p_author has an ACTIVE covered_post_windows row whose
-- [window_start, window_end) contains p_created_at. STABLE, SECURITY
-- DEFINER so it can bypass covered_post_windows' own deny-all RLS to be
-- callable from the posts/storage policies at all, same reason
-- is_blocked_either_way and is_roll_member are definer functions.
CREATE OR REPLACE FUNCTION public.post_is_covered(p_author UUID, p_created_at TIMESTAMPTZ)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.covered_post_windows w
        WHERE w.user_id = p_author
          AND w.active
          AND p_created_at >= w.window_start
          AND p_created_at <  w.window_end
    );
$$;
REVOKE ALL ON FUNCTION public.post_is_covered(uuid, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_is_covered(uuid, timestamptz) TO authenticated;

-- The predicate "posts: readable by authenticated" and "photos: readable
-- when shared to a post" (storage.objects) both add below. FALSE only when
-- the post IS covered AND the viewer is neither the owner nor one of the
-- covered authors (symmetric: any active row in covered_post_windows is
-- enough to see any covered post, regardless of whose post it is — this is
-- deliberately NOT a mutual seal: it grants extra visibility into a bounded
-- set of posts, it never removes visibility the viewer already had).
CREATE OR REPLACE FUNCTION public.covered_post_visible(p_viewer UUID, p_author UUID, p_created_at TIMESTAMPTZ)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT
        NOT public.post_is_covered(p_author, p_created_at)
        OR public.is_owner(p_viewer)
        OR EXISTS (
            SELECT 1 FROM public.covered_post_windows w
            WHERE w.user_id = p_viewer AND w.active
        );
$$;
REVOKE ALL ON FUNCTION public.covered_post_visible(uuid, uuid, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.covered_post_visible(uuid, uuid, timestamptz) TO authenticated;

-- ============================================================
-- Block enforcement at the RLS level (App Store Guideline 1.2).
-- Blocking used to be a client-only filter, so a blocked user's comments,
-- reactions, tags, and roll photos still surfaced (and the block was one-way).
-- We now push blocking into the read/write policies so it is bidirectional and
-- holds regardless of client: if A blocked B (or B blocked A) neither sees the
-- other's UGC, and neither can act on the other's content going forward.
--
-- `blocks` has an owner-only SELECT policy, so a policy on some OTHER table
-- (posts, comments, …) can't read it directly. This SECURITY DEFINER helper
-- runs with owner rights (bypassing blocks' RLS internally) and returns only a
-- boolean, the same pattern as is_roll_member. STABLE + pinned search_path.
--
-- ⚠️ Grants: `authenticated` MUST keep EXECUTE. SECURITY DEFINER only controls
-- whose privileges the function BODY runs with, the querying role still needs
-- EXECUTE to call it, and RLS policies evaluate as the querying role. Revoking
-- authenticated here took production down ("permission denied for function
-- is_blocked_either_way" on every read/write). Same grant shape as
-- is_roll_member: revoke PUBLIC + anon only. Accepted remainder: a signed-in
-- user can probe block relationships between two arbitrary user ids via RPC
-- (same exposure class as probing roll membership via is_roll_member).
-- ============================================================
CREATE OR REPLACE FUNCTION public.is_blocked_either_way(a UUID, b UUID)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.blocks
        WHERE (blocker_id = a AND blocked_id = b)
           OR (blocker_id = b AND blocked_id = a)
    );
$$;
REVOKE EXECUTE ON FUNCTION public.is_blocked_either_way(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_blocked_either_way(uuid, uuid) TO authenticated;

-- Reverse-direction index so the OR-branch (blocker=b AND blocked=a) is index-backed.
-- The blocks PK (blocker_id, blocked_id) already covers the forward lookup.
CREATE INDEX IF NOT EXISTS blocks_blocked_idx ON public.blocks (blocked_id, blocker_id);

-- --- READ policies: drop the blocked party's content from every shared surface ---

-- Feed posts: hide posts authored by anyone in a block relationship with the viewer, and
-- anything auto-hidden by moderation (see "Auto-moderation, enforced at RLS" above). Also
-- adds public.covered_post_visible (see "Covered posts" above): a covered post is readable
-- only by its author, the other covered authors, or the owner. This name no longer survives a
-- full run: 2026-09-13_followers_only_reads.sql (folded in below) drops it for "posts: readable
-- by followers". Until then it is kept author-only (auth.uid() = user_id), for the same
-- stopped-partway reason as its first definition above; the final state is unaffected.
DROP POLICY IF EXISTS "posts: readable by authenticated" ON public.posts;
CREATE POLICY "posts: readable by authenticated"
    ON public.posts FOR SELECT TO authenticated
    USING (
        NOT hidden
        AND NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND public.covered_post_visible(auth.uid(), user_id, created_at)
        AND auth.uid() = user_id
    );

-- Post comments: hide comments authored by a blocked party (even on posts you can see).
DROP POLICY IF EXISTS "post_comments: readable" ON public.post_comments;
CREATE POLICY "post_comments: readable"
    ON public.post_comments FOR SELECT TO authenticated
    USING (NOT public.is_blocked_either_way(auth.uid(), user_id));

-- Post reactions: hide reactions from a blocked party (feed cards + Activity).
DROP POLICY IF EXISTS "post_reactions: readable" ON public.post_reactions;
CREATE POLICY "post_reactions: readable"
    ON public.post_reactions FOR SELECT TO authenticated
    USING (NOT public.is_blocked_either_way(auth.uid(), user_id));

-- Post tags: hide tags that point at a blocked party.
DROP POLICY IF EXISTS "post_tags: readable" ON public.post_tags;
CREATE POLICY "post_tags: readable"
    ON public.post_tags FOR SELECT TO authenticated
    USING (NOT public.is_blocked_either_way(auth.uid(), tagged_user_id));

-- Comment likes: hide likes from a blocked party (comment ranking + counts).
DROP POLICY IF EXISTS "comment_likes: readable" ON public.comment_likes;
CREATE POLICY "comment_likes: readable"
    ON public.comment_likes FOR SELECT TO authenticated
    USING (NOT public.is_blocked_either_way(auth.uid(), user_id));

-- Shared-roll photos: hide a blocked party's photos from the roll surface, and anything
-- auto-hidden by moderation (see "Auto-moderation, enforced at RLS" above, this is the
-- definition of this policy name that actually survives a full run of this file). Preserves
-- the existing membership check; adds the block predicate. (Own photos policy is
-- unchanged, you can never block yourself, CHECK (blocker_id <> blocked_id).)
DROP POLICY IF EXISTS "photos: roll members can see" ON public.photos;
CREATE POLICY "photos: roll members can see"
    ON public.photos FOR SELECT
    USING (
        roll_id IS NOT NULL
        AND NOT hidden
        AND public.is_roll_member(roll_id)
        AND NOT public.is_blocked_either_way(auth.uid(), user_id)
    );

-- Shared-roll photo BYTES (storage.objects): the row policy above already hides a blocked
-- party's photo row, but blocking never touches roll_members, so a blocked user still passes
-- is_roll_member(roll_id) at the storage layer. Without this, a storage path cached on-device
-- (SignedURLStore.ttl, up to 7 days) could still mint a fresh signed URL for a roll-mate's bytes
-- after the block, even though every row-level surface had already hidden it. This is the
-- definition of this policy name that actually survives a full run of this file (the storage
-- bootstrap section above only has bucket/rendition-path/roll-membership/hidden; it predates
-- is_blocked_either_way, which isn't created until further up in this file, so the block
-- predicate has to live in this later redefinition, same reasoning as "NOT hidden" above).
DROP POLICY IF EXISTS "photos: roll members can read shared" ON storage.objects;
CREATE POLICY "photos: roll members can read shared"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (
            SELECT 1 FROM public.photos p
            WHERE storage.objects.name IN (p.storage_path, p.thumb_path, p.feed_path)
              AND p.roll_id IS NOT NULL
              AND NOT p.hidden
              AND public.is_roll_member(p.roll_id)
              AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)
        )
    );

-- Posted photo BYTES (storage.objects): mirrors "posts: readable by authenticated" above,
-- which already keys NOT hidden and the block check off po.user_id. Same cached-path risk as
-- the roll-photo policy just above; this closes it for photos shared to a post. Also mirrors
-- the covered_post_visible check: verified in Docker that a plain (non-SECURITY-DEFINER)
-- EXISTS subquery against public.posts is already subject to posts' own RLS for the querying
-- role, so a covered post's bytes were already unreachable through this subquery even before
-- this line existed; it's added anyway for the same "don't rely on implicit RLS propagation
-- across a subquery" reasoning the NOT hidden / block checks just above it were already added
-- for, not because a leak was found.
DROP POLICY IF EXISTS "photos: readable when shared to a post" ON storage.objects;
CREATE POLICY "photos: readable when shared to a post"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (SELECT 1 FROM public.posts po
                    WHERE storage.objects.name IN (po.storage_path, po.thumb_path, po.feed_path)
                      AND NOT po.hidden
                      AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
                      AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at))
    );

-- Roll photo comments: keep the membership/ownership check, drop the blocked author's.
DROP POLICY IF EXISTS "photo_comments: readable by roll members" ON public.photo_comments;
CREATE POLICY "photo_comments: readable by roll members"
    ON public.photo_comments FOR SELECT TO authenticated
    USING (
        NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND EXISTS (SELECT 1 FROM public.photos p WHERE p.id = photo_id
                    AND (p.user_id = auth.uid() OR public.is_roll_member(p.roll_id)))
    );

-- Roll photo reactions: keep the visible-photo check, drop the blocked reactor's.
DROP POLICY IF EXISTS "reactions: visible on visible photos" ON public.photo_reactions;
CREATE POLICY "reactions: visible on visible photos"
    ON public.photo_reactions FOR SELECT
    USING (
        NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND EXISTS (
            SELECT 1 FROM public.photos p
            WHERE p.id = photo_reactions.photo_id
              AND (p.user_id = auth.uid()
                   OR (p.roll_id IS NOT NULL AND public.is_roll_member(p.roll_id)))
        )
    );

-- --- WRITE policies: a blocked party can't act on the blocker's content going forward ---
-- (Closes the one-directional gap: previously the blocked user could still comment/
-- react on the blocker. Reads are already hidden above; these stop new interactions.)

-- Can't comment on a post whose author is in a block relationship with you.
DROP POLICY IF EXISTS "post_comments: add own" ON public.post_comments;
CREATE POLICY "post_comments: add own"
    ON public.post_comments FOR INSERT WITH CHECK (
        auth.uid() = user_id
        AND EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_id
                    AND NOT public.is_blocked_either_way(auth.uid(), p.user_id))
    );

-- Can't react on a post whose author is in a block relationship with you.
DROP POLICY IF EXISTS "post_reactions: add own" ON public.post_reactions;
CREATE POLICY "post_reactions: add own"
    ON public.post_reactions FOR INSERT WITH CHECK (
        auth.uid() = user_id
        AND EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_id
                    AND NOT public.is_blocked_either_way(auth.uid(), p.user_id))
    );

-- Can't like a comment authored by a block-related party.
DROP POLICY IF EXISTS "comment_likes: add own" ON public.comment_likes;
CREATE POLICY "comment_likes: add own"
    ON public.comment_likes FOR INSERT WITH CHECK (
        auth.uid() = user_id
        AND EXISTS (SELECT 1 FROM public.post_comments c WHERE c.id = comment_id
                    AND NOT public.is_blocked_either_way(auth.uid(), c.user_id))
    );

-- Can't comment on a roll photo whose owner is a block-related party (keeps membership check).
DROP POLICY IF EXISTS "photo_comments: insert as roll member" ON public.photo_comments;
CREATE POLICY "photo_comments: insert as roll member"
    ON public.photo_comments FOR INSERT TO authenticated
    WITH CHECK (user_id = auth.uid()
                AND EXISTS (SELECT 1 FROM public.photos p WHERE p.id = photo_id
                            AND public.is_roll_member(p.roll_id)
                            AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)));

-- Can't react on a roll photo whose owner is a block-related party. (photo_reactions'
-- INSERT was CHECK (auth.uid() = user_id) only; we now also verify the photo owner.)
DROP POLICY IF EXISTS "reactions: add own" ON public.photo_reactions;
CREATE POLICY "reactions: add own"
    ON public.photo_reactions FOR INSERT WITH CHECK (
        auth.uid() = user_id
        AND EXISTS (SELECT 1 FROM public.photos p WHERE p.id = photo_id
                    AND NOT public.is_blocked_either_way(auth.uid(), p.user_id))
    );

-- Can't follow a block-related party.
DROP POLICY IF EXISTS "follows: create own" ON public.follows;
CREATE POLICY "follows: create own"
    ON public.follows FOR INSERT WITH CHECK (
        auth.uid() = follower_id
        AND NOT public.is_blocked_either_way(auth.uid(), following_id)
    );

-- What RLS deliberately does NOT cover (must stay a client-side filter), see the
-- report handed to the Swift agent:
--  * public.profiles / public.users rows: readable by every signed-in user by design
--    (comment authors, page browsing). Hiding a blocked user's whole profile row would
--    break unrelated joins; the client hides the profile surface instead.
--  * roll member lists (roll_members): membership stays visible so counts/avatars render;
--    the client greys/omits a blocked co-member in the roster.
--  * follows READ: the graph stays readable (follower/following counts); the client
--    filters blocked users out of follower/following LISTS.
--  * Activity aggregation: assembled client-side from now-block-filtered reaction/comment/
--    tag rows, but any purely client-derived activity items must also be filtered there.
--  * Storage objects: a signed URL ALREADY handed out to a client before a block still
--    works for the rest of its short TTL; Storage has no revocation-on-block mechanism,
--    and this schema doesn't attempt one. What IS covered: "photos: roll members can read
--    shared" and "photos: readable when shared to a post" (storage.objects, both further
--    above) now carry the same is_blocked_either_way predicate as their public.photos /
--    public.posts row counterparts, so minting a NEW signed URL for a blocked party's
--    bytes fails at RLS even if the client still holds the raw path (e.g. from
--    SignedURLStore's on-device cache, which persists a path for up to 7 days). Before
--    2026-08-07 this bullet incorrectly assumed the row-level block filter alone protected
--    Storage; it does not, storage.objects has its own independent RLS policies that must
--    carry the predicate themselves. That gap is what closed on 2026-08-07.

-- ============================================================
-- Block severs the follow graph (fixes a follower-count asymmetry).
--
-- When A blocks B, the client optimistically deletes A→B (unfollow). But the
-- follows DELETE policy is `follower_id = auth.uid()`, A can delete only its
-- OWN follower_id row, never B's B→A row. So B→A survived every block:
--   - the blocker vanished from the blocked user's follower LIST (the client
--     filters blockedIds out of the list), but
--   - the follower COUNT stayed unchanged (count queries count raw rows), while
--     the following count dropped correctly.
-- Observed live after Sabirah blocked Cody: confusing, looked broken.
--
-- Fix it server-side and BIDIRECTIONALLY: an AFTER INSERT trigger on blocks
-- deletes BOTH follow edges between the pair (follower/following either way).
-- SECURITY DEFINER so it runs with owner rights and bypasses the follows DELETE
-- policy, the client role could never delete the counterparty's row. Pinned
-- search_path = public, same as the other definer/trigger functions.
--
-- Grants: a trigger function is invoked by the trigger mechanism, NOT called by
-- a client role via RPC, so no role needs EXECUTE on it. We still revoke from
-- PUBLIC/anon/authenticated to match the auto_hide_reported convention above, 
-- nothing can call it directly. The blocks INSERT policy (blocker_id =
-- auth.uid()) is unchanged; the trigger just fires after a legit block lands.
-- All blocks come from the client table INSERT (FeedService.block); there is no
-- block-creating RPC or edge function, so this trigger covers every path.
-- ============================================================
CREATE OR REPLACE FUNCTION public.block_severs_follows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    DELETE FROM public.follows
    WHERE (follower_id = NEW.blocker_id AND following_id = NEW.blocked_id)
       OR (follower_id = NEW.blocked_id AND following_id = NEW.blocker_id);
    RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.block_severs_follows() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS block_severs_follows_trigger ON public.blocks;
CREATE TRIGGER block_severs_follows_trigger
    AFTER INSERT ON public.blocks
    FOR EACH ROW EXECUTE FUNCTION public.block_severs_follows();

-- ============================================================
-- Report notifications (App Store Guideline 1.2, act on UGC reports within 24h).
-- The auto_hide_reported trigger above hides content at >= 2 distinct reporters,
-- but nothing told the owner a report happened. Rather than add a pg_net trigger
-- (which would need the service key + function URL in the DB, deliberately not
-- how push works here), we reuse the existing scheduled poll + push_sent pattern:
-- the every-1-minute send-social-push Edge Function scans photo_reports and
-- user_reports for push_sent = FALSE and pushes to the OWNER's device_tokens
-- (owner resolved by the note='owner' allowed_emails / OWNER_EMAIL constant in
-- that function), then flips the flag. Every report notifies, not just the
-- auto-hide threshold. Daily-check backstop (for when the owner has no device on
-- file) lives in the 2026-07-10_report_notifications.sql migration header.
-- ============================================================
ALTER TABLE public.photo_reports ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.user_reports  ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
CREATE INDEX IF NOT EXISTS photo_reports_unpushed_idx ON public.photo_reports (push_sent) WHERE push_sent = FALSE;
CREATE INDEX IF NOT EXISTS user_reports_unpushed_idx  ON public.user_reports  (push_sent) WHERE push_sent = FALSE;

-- ============================================================
-- Crash/hang/CPU-exception diagnostics (MetricKit, on-device, see CrashReporter.swift).
-- Before this, the only way to see a hang or CPU-exception diagnostic (Xcode Organizer's
-- Crashes tab doesn't show either) was physically connecting the exact device it happened on
-- to Xcode and pulling its container, meaning in practice, only the owner's own test device
-- was ever actually visible. This makes every diagnostic reach a place the owner can query.
--
-- Write-only from the client, deliberately: any signed-in user can log their own device's
-- diagnostics, and a not-yet-signed-in device can log one with no user_id, but there is no
-- SELECT policy for authenticated or anon at all. Reading this table means the Supabase
-- Dashboard or the Management API with an owner-supplied token, both of which use the service
-- role and bypass RLS entirely, never the app itself.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.crash_diagnostics (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
    kind text NOT NULL CHECK (kind IN ('crash', 'hang', 'cpuException')),
    detail text NOT NULL,
    app_version text,
    call_stack_tree text,
    created_at timestamptz NOT NULL DEFAULT now(),
    -- Context needed to act on a row, added as
    -- supabase/migrations/2026-08-03_crash_diagnostics_context.sql.
    --
    -- app_build: every CI build of 1.2 has its own dSYM, and a MetricKit stack is raw binary
    --   offsets that only the exact matching dSYM resolves. Without this you cannot tell which
    --   artifact to symbolicate against.
    -- occurred_at: created_at is when the row was UPLOADED. MetricKit only hands diagnostics over
    --   on a later launch, so several rows arriving at once are a flush at app start, not several
    --   crashes at that instant.
    -- os_version / device_model: separate "everyone" from "one person on one old phone".
    --
    -- All nullable: existing rows predate them, and a diagnostic retried from a pre-update
    -- on-device queue legitimately has none of them. Missing means unknown, never a dropped row.
    app_build text,
    os_version text,
    device_model text,
    occurred_at timestamptz
);

CREATE INDEX IF NOT EXISTS crash_diagnostics_created_at_idx ON public.crash_diagnostics (created_at DESC);
CREATE INDEX IF NOT EXISTS crash_diagnostics_kind_idx ON public.crash_diagnostics (kind);
-- Triage reads newest-first by when the crash HAPPENED, and almost always filters to one build.
CREATE INDEX IF NOT EXISTS crash_diagnostics_occurred_at_idx
    ON public.crash_diagnostics (occurred_at DESC NULLS LAST);
CREATE INDEX IF NOT EXISTS crash_diagnostics_build_idx
    ON public.crash_diagnostics (app_version, app_build);

ALTER TABLE public.crash_diagnostics ENABLE ROW LEVEL SECURITY;

-- Ties an authenticated insert to the caller's own uid (can't attribute a diagnostic to
-- someone else) and only allows a claimed-anonymous insert (no session) to carry a null
-- user_id (can't claim to be a specific user without a valid JWT either).
DROP POLICY IF EXISTS "crash_diagnostics: insert" ON public.crash_diagnostics;
CREATE POLICY "crash_diagnostics: insert"
    ON public.crash_diagnostics FOR INSERT TO anon, authenticated
    WITH CHECK (
        (auth.uid() IS NOT NULL AND auth.uid() = user_id)
        OR (auth.uid() IS NULL AND user_id IS NULL)
    );

-- ============================================================
-- Roll-photo reaction pushes (the reveal's "communal" pull-back loop).
-- When someone reacts to a roll photo, notify the photo's OWNER (never self), so a reaction
-- left during the reveal pulls its owner back even if they revealed early and saw it thin.
-- Same poll + push_sent-flag pattern as post reactions and reports: send-social-push scans
-- unpushed rows every minute, batches per reactor, respects roll_notification_mutes, flips
-- the flag. push_sent defaults FALSE, which is also the normal in-flight state for a brand
-- new reaction awaiting its push, so the one-time backfill that marks pre-existing reactions
-- as already handled is NOT run here (an unconditional `UPDATE ... WHERE push_sent = FALSE`
-- in this always-safe-to-re-run file would permanently drop the push for every reaction
-- currently pending send). That backfill lives once, guarded, in
-- supabase/migrations/2026-07-31_photo_reactions_push_backfill.sql.
-- ============================================================
ALTER TABLE public.photo_reactions ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;

-- ============================================================
-- Follow notifications
--
-- A new follower was the one social event that showed up in the in-app Activity
-- feed (ActivityFeedView renders `.follow` rows, with a follow-back control) but
-- never reached the phone. Someone could follow you and nothing would tell you
-- unless you happened to open Activity.
--
-- Same poll + push_sent-flag pattern as posts, reactions, comments and reports:
-- send-social-push scans follows for push_sent = FALSE every minute, pushes to
-- the followed user, then flips the flag. Blocks are enforced by that function's
-- `notify` helper, which every user-to-user push goes through.
--
-- As with photo_reactions, the one-time backfill marking pre-existing follows as
-- already handled is NOT here: this file is re-run in production as the standing
-- workflow, and an unconditional UPDATE would permanently swallow the push for
-- any follow mid-flight at that moment. It lives once, with a fixed cutoff, in
-- supabase/migrations/2026-08-05_follow_push_backfill.sql.
-- ============================================================
ALTER TABLE public.follows ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;

-- The partial index every other push_sent table already has, and this one was missing.
--
-- send-social-push asks `where push_sent = false` every sixty seconds, forever. Without this it
-- is a sequential scan, and `follows` is the table that grows fastest with the user base: n users
-- can produce up to n² edges, while the rows the scan actually wants stay near zero because they
-- are flipped within a minute of being written. A partial index is the right shape precisely
-- because the interesting set is tiny and the table is not.
CREATE INDEX IF NOT EXISTS follows_unpushed_idx
    ON public.follows (push_sent) WHERE (push_sent = false);
CREATE INDEX IF NOT EXISTS photo_reactions_unpushed_idx ON public.photo_reactions (push_sent) WHERE push_sent = FALSE;

-- ============================================================
-- Roll reveal views (the async "communal" presence: "you're the Nth of M to open this roll").
-- One row per member who has opened a roll's reveal. Lets the reveal show how many of the group
-- have seen it yet, so it feels shared even though everyone arrives at their own time, without
-- any realtime infra. A member records their own view; any member can read the roster's views
-- for a roll they belong to (is_roll_member gates both). PK makes re-opening idempotent.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.roll_reveal_views (
    roll_id   uuid NOT NULL REFERENCES public.rolls(id) ON DELETE CASCADE,
    user_id   uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    viewed_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (roll_id, user_id)
);

ALTER TABLE public.roll_reveal_views ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "reveal_views: record own" ON public.roll_reveal_views;
CREATE POLICY "reveal_views: record own"
    ON public.roll_reveal_views FOR INSERT TO authenticated
    WITH CHECK (auth.uid() = user_id AND public.is_roll_member(roll_id));

DROP POLICY IF EXISTS "reveal_views: read for member rolls" ON public.roll_reveal_views;
CREATE POLICY "reveal_views: read for member rolls"
    ON public.roll_reveal_views FOR SELECT TO authenticated
    USING (public.is_roll_member(roll_id));

-- ============================================================
-- Tag self-removal. Being tagged used to be one-way: post_tags allowed DELETE only to the post's
-- owner, so the only person who could untag you was the person who tagged you. Postgres ORs
-- permissive policies, so this adds to the owner policy rather than replacing it, and is scoped
-- to your own row only: it grants no ability to remove anyone else's tag, and INSERT is untouched
-- so it cannot be used to ADD a tag. Applied separately as
-- supabase/migrations/2026-08-01_tag_self_removal.sql.
-- ============================================================
DROP POLICY IF EXISTS "post_tags: tagged user removes self" ON public.post_tags;
CREATE POLICY "post_tags: tagged user removes self"
    ON public.post_tags FOR DELETE TO authenticated
    USING (tagged_user_id = auth.uid());

-- ============================================================
-- Daily digest state. One row per user, recording the last time they were sent a "your friends
-- posted" digest, so the hourly job is idempotent and a missed run rolls into the next one rather
-- than dropping a day's posts. RLS is ON with NO policies: only the service role (which bypasses
-- RLS) ever touches this, and no client has any business reading delivery bookkeeping. Applied
-- separately as supabase/migrations/2026-08-03_daily_digest_state.sql.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.digest_state (
    user_id      uuid PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
    last_sent_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.digest_state ENABLE ROW LEVEL SECURITY;

-- ============================================================
-- Owner gate. Everything owner-gated below (the invite queue, the report
-- queue, feedback, every admin_* analytics RPC) calls this, so it must be
-- defined first. Applied separately as
-- supabase/migrations/2026-08-07_admin_dashboard.sql.
--
-- Re-pointed at the owner's immutable auth id by
-- 2026-08-29_close_users_privilege_escalation.sql. This used to resolve
-- against lower(public.users.email) = lower('codyysb@gmail.com') (same
-- identity check send-social-push's OWNER_EMAIL constant still uses,
-- unrelated to this function) "rather than pinning a UUID that would go
-- stale if the owner's row is ever recreated" — that rationale did not
-- account for `email` being an ordinary client-writable column: with
-- public.users' table-wide UPDATE grant (also closed by that migration),
-- any signed-in user could PATCH their own row's email to the owner's and
-- make this function return TRUE for them, unlocking the entire admin
-- surface. id is the primary key, is pinned to auth.uid() by the
-- "users: own row" RLS policy, and is what every foreign key in this schema
-- actually references — accept a manual update to this constant on the
-- rare, owner-initiated event of the owner's auth row being recreated, in
-- exchange for removing a live, universally-reachable escalation.
-- auth.uid() with no session is NULL, which does not equal the pinned uuid
-- and returns FALSE, not an error.
--
-- Body updated by 2026-09-01_pin_owner_identity_everywhere.sql to read the
-- constant from public.owner_user_id() (defined earlier in this file, next
-- to is_owner(uuid)) instead of repeating the literal a second time;
-- behaviour unchanged. That same migration also finished the job this
-- comment describes: send-social-push's OWNER_EMAIL constant, referenced two
-- paragraphs up, no longer exists: it and send-daily-digest's copy both
-- resolve the owner via RPC to owner_user_id() now, and the auto-follow
-- trigger further down this file no longer resolves by email either.
-- ============================================================
CREATE OR REPLACE FUNCTION public.is_owner()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT auth.uid() = public.owner_user_id();
$$;
REVOKE ALL ON FUNCTION public.is_owner() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.is_owner() FROM anon;
GRANT EXECUTE ON FUNCTION public.is_owner() TO authenticated;

-- ============================================================
-- Usage events: day-bucketed, privacy-preserving instrumentation.
-- Folded in from supabase/migrations/2026-08-17_usage_events.sql, CHECK widened by
-- 2026-08-31_invite_source_events.sql. Production has carried this table since
-- 2026-08-17; this file did not, until now -- found while folding the badge system
-- below (2026-09-03), whose 'regular' badge (see _ratchet_badges) reads usage_events
-- directly and would fail at call time on a fresh load without it.
--
-- Day buckets (user_id, event, day) with a counter, never a timestamped row per
-- occurrence: a stamped stream would reconstruct a behavioural timeline (when someone
-- opens the app, down to the minute), which is exactly what FLIM's "no algorithm, no
-- strangers" posture is about. ON CONFLICT DO UPDATE lets the client fire this
-- carelessly on every occurrence; the database is what keeps it to one row per user
-- per event per day.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.usage_events (
    user_id     UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE DEFAULT auth.uid(),
    event       TEXT NOT NULL,
    -- UTC, not the user's local day -- FLIM has no timezone column, and inventing one
    -- to make buckets prettier would collect location-adjacent data to improve a chart.
    day         DATE NOT NULL DEFAULT (now() AT TIME ZONE 'utc')::date,
    occurrences INT  NOT NULL DEFAULT 1,
    PRIMARY KEY (user_id, event, day),
    CONSTRAINT usage_events_event_check CHECK (event IN (
        'app_open', 'photo_captured', 'post_shared', 'feed_viewed', 'reveal_watched',
        -- invite_shared_*: which surface an invite share came from, added by
        -- 2026-08-31_invite_source_events.sql. invite_sent (activation_events) still
        -- fires the once-ever funnel milestone; these carry the per-surface volume.
        'invite_shared_profile', 'invite_shared_feed', 'invite_shared_reveal',
        -- spotlight_*: the four Spotlight counters, added by 2026-09-25_spotlight.sql, which
        -- also drops and re-adds this CHECK so a database that already has the table gets them.
        'spotlight_put_up', 'spotlight_withdraw', 'spotlight_strip_open', 'spotlight_weeks_open',
        -- review_asked_*: the rating prompt's moments, added by 2026-09-29_three_silver_badges.sql.
    'review_asked_spotlight', 'review_asked_reveal', 'review_asked_tenth_post', 'review_asked_reactions'
    ))
);
CREATE INDEX IF NOT EXISTS usage_events_day_event_idx ON public.usage_events (day, event);

-- RLS: owner-only SELECT, and deliberately NO INSERT/UPDATE/DELETE policy for anyone --
-- RLS default-denies any command with no matching policy, so the increment inside
-- log_usage_event() below is the only way this table ever moves, even though this
-- project's stock default privileges also grant table-level INSERT/UPDATE/DELETE to
-- anon/authenticated (as they do on every new table in public).
ALTER TABLE public.usage_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "usage_events: owner reads" ON public.usage_events;
CREATE POLICY "usage_events: owner reads"
    ON public.usage_events FOR SELECT TO authenticated
    USING (public.is_owner());

CREATE OR REPLACE FUNCTION public.log_usage_event(p_event TEXT)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN;
    END IF;

    -- Unqualified `usage_events` here: ON CONFLICT DO UPDATE binds the target by the
    -- name used in the INSERT, and schema-qualifying it is a syntax error.
    INSERT INTO public.usage_events (user_id, event, occurrences)
    VALUES (auth.uid(), p_event, 1)
    ON CONFLICT (user_id, event, day)
    DO UPDATE SET occurrences = usage_events.occurrences + 1;
END;
$$;
REVOKE ALL ON FUNCTION public.log_usage_event(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.log_usage_event(TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.log_usage_event(TEXT) TO authenticated;

-- ============================================================
-- Badges: a permanent, earned-only achievement ledger, plus the four-slot profile
-- display picker built on top of it.
--
-- Folded in from the migration chain dated 2026-08-17/2026-08-18 --
-- profile_identity.sql (signup_ordinal is folded separately, above; this is PARTS 2&3),
-- earned_badges.sql, five_more_badges.sql, displayed_badges.sql,
-- own_effective_displayed_badges.sql, nine_more_badges.sql, retire_test_roll.sql,
-- medal_ladder_seven_more.sql, good_company_five.sql, good_company_ten.sql,
-- full_set_twenty.sql, one_year_still_shooting.sql, earned_badges_push_sent.sql --
-- roughly a dozen files that each amended the one before by CREATE OR REPLACE, three
-- of them (full_set_twenty, good_company_five, good_company_ten) with a narrow,
-- explicitly-reasoned DELETE against rows the ledger itself had just written, when a
-- threshold changed under badges less than a day old that nobody had been notified
-- about yet. Production has carried the FINAL shape below since 2026-08-18; this file
-- did not, until now -- found 2026-09-03 alongside signup_ordinal, which
-- profile_badges also depends on for the founding_100 predicate.
--
-- This block lands the CURRENT shape only, verified directly against production
-- (pg_get_functiondef / pg_get_constraintdef), not a replay of that file-by-file
-- history -- a fresh load gets the twenty-nine-badge catalog production actually
-- serves today, never an intermediate rung like the original ten-badge full_set or
-- the one-follower good_company.
--
-- THE RATCHET. earned_badges is append-only: a predicate-earned row, once inserted,
-- is never deleted or re-evaluated on the strength of its predicate going false
-- later. PRIMARY KEY (user_id, badge_id) is what makes every INSERT below an
-- "ON CONFLICT DO NOTHING" no-op after the first time it fires. The one documented
-- exception is revoke_badge, an owner-only admin undo scoped to granted_by IS NOT
-- NULL -- it can undo a MISTAKEN GRANT, never touch a predicate-earned row.
--
-- WHO CAN SEE WHAT. profile_badges(uuid) is SECURITY DEFINER, callable about ANY
-- profile by any authenticated caller, and deliberately bypasses the normal
-- roll-membership RLS boundary -- badges are identity elements, the same posture
-- signup_ordinal already takes. The profile's OWNER always sees every badge they
-- hold. Anyone else sees that profile's chosen four (set_displayed_badges) or, if
-- nothing has been chosen, an automatic default: founder, then founding_crew, then
-- founding_100 (whichever of the three the profile actually holds, in that order --
-- see _resolve_effective_displayed_badges' slot_rank), then its rarest remaining
-- badges by holder count. Both branches omit a 'shared' row a covered-post viewer is
-- not allowed to know about (public.covered_post_visible, 2026-08-12_covered_posts.sql)
-- -- filtered inside the same WHERE that feeds the LIMIT 4, never after it, so an
-- invisible badge can never crowd out a visible one from the four slots.
--
-- two_up (a two-CONTRIBUTOR roll badge) shipped in the original design and was CUT
-- before the ledger existed: an exact "=" contributor-count predicate cannot be a
-- ratchet (a later third contributor makes it re-evaluate false), which is exactly
-- why every threshold badge below (full_house, packed_house, front_row, patron,
-- open_door, cover_to_cover, kept_one, regular, ten_frames, good_company, full_set)
-- is written as "rank the Nth qualifying event, ON CONFLICT DO NOTHING" instead --
-- once the Nth thing happens, a later N+1th can never un-rank it. Do not reintroduce
-- an exact-count predicate.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.earned_badges (
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    badge_id   TEXT NOT NULL,
    earned_at  TIMESTAMPTZ NOT NULL,
    -- NULL = earned by a predicate in _ratchet_badges below; a uuid = hand-granted by
    -- that owner via grant_badge. Must never surface to any other reader -- every
    -- function below selects only (badge_id, earned_at), and this table carries no
    -- policies at all (see the RLS note further down), so there is no direct grant to
    -- leak it through even from a typo.
    granted_by UUID REFERENCES public.users(id) ON DELETE SET NULL,
    -- NULL = earned but never shown to its owner. Only mark_own_badges_seen() moves
    -- this, and only for auth.uid()'s own rows.
    seen_at    TIMESTAMPTZ,
    -- push_sent: added by 2026-08-18_earned_badges_push_sent.sql so send-social-push
    -- can notify a newly-earned badge, the same way it already does posts/tags/
    -- reactions/follows. No backfill runs here -- a fresh table starts empty, so
    -- there is no pre-existing row that would otherwise fire a burst of pushes for
    -- badges "earned" before this column existed (that migration's own backfill was
    -- the one-time fix for production's already-populated table; it has no
    -- equivalent needed on a from-scratch load).
    push_sent  BOOLEAN NOT NULL DEFAULT FALSE,
    PRIMARY KEY (user_id, badge_id),
    -- The full automatic + grantable catalog, verified against production's live
    -- constraint 2026-09-03. test_roll is NOT in this list: it was retired into
    -- founding_crew by 2026-08-18_retire_test_roll.sql and no longer exists anywhere.
    CONSTRAINT earned_badges_badge_id_check CHECK (badge_id IN (
        'brought_someone', 'chimed_in', 'chipped_in', 'cover_to_cover', 'darkroom',
        'first_in', 'first_light', 'founder', 'founding_100', 'founding_crew',
        'front_row', 'full_house', 'full_roll', 'full_set', 'good_company', 'in_frame',
        'joined_in', 'kept_one', 'one_year', 'open_door', 'packed_house', 'patron',
        'regular', 'roll_maker', 'said_it', 'shared', 'spotter', 'ten_frames', 'well_met',
        -- spotlight: added by 2026-09-25_spotlight.sql (which also drops and re-adds this
        -- CHECK for databases that already have the table).
        'spotlight',
        -- recruiter, feedback, bug_catcher: added by 2026-09-29_three_silver_badges.sql (which
        -- also drops and re-adds this CHECK and the grantable one below).
        'recruiter', 'feedback', 'bug_catcher'
    )),
    -- The table-level backstop for grant_badge: a granted row (granted_by IS NOT
    -- NULL) may only ever carry one of these hand-given ids, enforced here so even a
    -- future rewrite of grant_badge that forgets its own early check cannot mint one of
    -- the predicate-only ids. feedback and bug_catcher joined founding_crew and founder
    -- in 2026-09-29_three_silver_badges.sql.
    CONSTRAINT earned_badges_grantable_check CHECK (
        granted_by IS NULL OR badge_id IN ('founding_crew', 'founder', 'feedback', 'bug_catcher')
    )
);

-- granted_by is the one foreign key here without index coverage from the primary key
-- (user_id, badge_id) -- partial, since it is only ever non-NULL for the small
-- minority of hand-granted rows.
CREATE INDEX IF NOT EXISTS earned_badges_granted_by_idx
    ON public.earned_badges (granted_by)
    WHERE granted_by IS NOT NULL;

-- Supports the rarity subquery inside _resolve_effective_displayed_badges below
-- (GROUP BY badge_id) -- the primary key leads with user_id and does not serve that
-- scan, which runs on every non-owner profile view with no explicit selection set.
CREATE INDEX IF NOT EXISTS earned_badges_badge_id_idx
    ON public.earned_badges (badge_id);

-- RLS ON, deliberately NO policies -- same shape as allowed_emails and usage_events
-- above: a table that must never be readable or writable directly by any client
-- role, only through the SECURITY DEFINER functions below.
ALTER TABLE public.earned_badges ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.earned_badges FROM PUBLIC, anon, authenticated;

-- users.displayed_badges: the profile owner's chosen four badge ids, in their own
-- chosen order. NULL ("no choice made, fall back to the automatic default computed
-- in _resolve_effective_displayed_badges") and '{}' ("chose to show nothing") are
-- distinct, persisted states -- see set_displayed_badges below for how a caller moves
-- between all three. Readable through get_own_profile() (SELECT * FROM users) for
-- the caller's own row automatically; deliberately NOT added to public.profiles or to
-- any column-level grant on users for OTHER people's rows -- profile_badges /
-- own_effective_displayed_badges below are the only sanctioned way anyone else ever
-- learns what a selection resolves to.
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS displayed_badges TEXT[];
ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_displayed_badges_check;
ALTER TABLE public.users ADD CONSTRAINT users_displayed_badges_check
    CHECK (displayed_badges IS NULL OR COALESCE(array_length(displayed_badges, 1), 0) <= 4);

-- _ratchet_badges(p_user_id): the one and only place every predicate lives. Both
-- profile_badges and refresh_own_badges call this, then each does its own read
-- afterward -- see PART header above for why this must never be reproduced a second
-- time inline. INTERNAL ONLY: EXECUTE is revoked from PUBLIC, anon, AND authenticated,
-- since a SECURITY DEFINER function always retains implicit EXECUTE on another
-- function owned by the same role regardless of that REVOKE -- the REVOKE only ever
-- stops a different role from calling it directly.
CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id UUID)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id AND u.signup_ordinal <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) --
    -- reactions can happen long before a photo is ever posted, so
    -- post_reactions would carry no reliable correlation to whether a post
    -- was covered.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. >= not =, and ranked by the 5th contributor's own
    -- first-shot time, so a later 6th contributor can never un-earn it --
    -- this exact shape is why two_up (an exact-count predicate) was cut.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row: first to open the reveal, on FIVE separate qualifying rolls
    -- (first_in above is the same race, once).
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house: identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron: identical lineage join to brought_someone above, rn = 5 over
    -- this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls shot into before they developed, counted
    -- cumulatively (not "every developed roll ever been a member of" --
    -- that version had a floor of one roll and was unearnable forever after
    -- a single miss). Ranked so a later eleventh roll can never displace
    -- the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one: let TEN developed photos go unshared. develops_at <= now(),
    -- not is_developed (a cron-maintained cache that can lag the real
    -- deadline). No covered-post gate needed: a kept photo was never posted,
    -- so it can never be a covered post.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular: seven distinct app_open days (public.usage_events, above).
    -- Not retroactive before usage_events began collecting app_open.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting -- needs a frame taken ON OR
    -- AFTER the first anniversary, not pure tenure (which would have made
    -- this the only badge in the catalog reachable by doing nothing at all).
    -- Monotonic and never blocked: miss the anniversary week and any later
    -- frame still earns it. earned_at is that qualifying frame, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door: same lineage join as patron/brought_someone, rn = 10.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in: reacted to SOMEBODY ELSE'S photo -- the mirror of well_met.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame: somebody tagged you in a photo. Nothing you can do to cause
    -- it, by design -- it marks being part of someone else's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter: you tagged someone else in one of your own posts. Self-tags
    -- excluded, or this would fire for anyone who tapped their own face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it: wrote a caption. Reads posts.caption, NOT photos.caption -- a
    -- caption is typed when a frame is posted, so photos.caption is unused.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames: the tenth frame ever shot, ranked so a later eleventh can
    -- never move the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN people follow you. Ranked by the tenth follow so an
    -- eleventh can never move it. (Started as "somebody followed you", which
    -- every account held on arrival via the auto-follow-the-owner backfill;
    -- ten is where the holder curve actually flattens.)
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked_follows AS (
        SELECT f.created_at,
               ROW_NUMBER() OVER (ORDER BY f.created_at ASC, f.follower_id ASC) AS rn
        FROM public.follows f
        WHERE f.following_id = p_user_id
    )
    SELECT p_user_id, 'good_company', created_at
    FROM ranked_follows
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST -- the only predicate that reads
    -- the ledger it writes to, so it must run after every predicate above in
    -- this same pass. WHERE badge_id <> 'full_set' is the explicit
    -- cannot-count-itself guarantee. Twenty (not the original ten) is 80% of
    -- the twenty-five a normal account can actually obtain (founder/
    -- founding_crew are hand-granted, founding_100's window is shut).
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id AND eb.badge_id <> 'full_set'
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$$;
REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM anon;
REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM authenticated;

-- _resolve_effective_displayed_badges(p_profile_id, p_viewer): the shared
-- non-owner resolution -- "stored selection, else the automatic default, gated on
-- covered-shared" lives in exactly this one place, called by profile_badges'
-- non-owner branch (with p_viewer = the real caller) and by
-- own_effective_displayed_badges (with p_viewer = NULL, standing in for "a
-- stranger" -- see that function's own comment for why NULL, specifically, is what
-- makes that true). INTERNAL ONLY, same REVOKE posture as _ratchet_badges: p_viewer
-- is a trusted argument only because both callers pin it themselves.
--
-- slot_rank pins founder, then founding_crew, then founding_100 (whichever the
-- profile holds) ahead of the ordinary rarity sort in the automatic default -- the
-- two hand-granted badges exist because someone decided this account mattered, which
-- says more about the specific profile than founding_100 does once most accounts
-- hold it. When none of the three is held, every row gets the same slot_rank and the
-- ORDER BY reduces to the plain rarity sort, so this is a superset of the original
-- behaviour, not a divergent rewrite.
CREATE OR REPLACE FUNCTION public._resolve_effective_displayed_badges(p_profile_id UUID, p_viewer UUID)
RETURNS TABLE (badge_id TEXT, earned_at TIMESTAMPTZ)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_selection TEXT[];
BEGIN
    SELECT u.displayed_badges INTO v_selection
    FROM public.users u
    WHERE u.id = p_profile_id;

    IF v_selection IS NULL THEN
        RETURN QUERY
        SELECT c.badge_id, c.earned_at
        FROM (
            SELECT eb.badge_id, eb.earned_at,
                   CASE eb.badge_id
                       WHEN 'founder'       THEN 0
                       WHEN 'founding_crew' THEN 1
                       WHEN 'founding_100'  THEN 2
                       ELSE 3
                   END AS slot_rank,
                   rarity.holder_count
            FROM public.earned_badges eb
            JOIN (
                SELECT eb2.badge_id, COUNT(DISTINCT eb2.user_id) AS holder_count
                FROM public.earned_badges eb2
                GROUP BY eb2.badge_id
            ) rarity ON rarity.badge_id = eb.badge_id
            WHERE eb.user_id = p_profile_id
              AND (
                  eb.badge_id <> 'shared'
                  OR public.covered_post_visible(p_viewer, p_profile_id, eb.earned_at)
              )
        ) c
        ORDER BY c.slot_rank ASC, c.holder_count ASC, c.earned_at ASC, c.badge_id ASC
        LIMIT 4;
        RETURN;
    END IF;

    -- Explicit selection, possibly '{}' (show none). Never reordered.
    RETURN QUERY
    SELECT eb.badge_id, eb.earned_at
    FROM unnest(v_selection) WITH ORDINALITY AS sel(badge_id, ord)
    JOIN public.earned_badges eb
        ON eb.user_id = p_profile_id AND eb.badge_id = sel.badge_id
    WHERE eb.badge_id <> 'shared'
       OR public.covered_post_visible(p_viewer, p_profile_id, eb.earned_at)
    ORDER BY sel.ord ASC;
END;
$$;
REVOKE ALL ON FUNCTION public._resolve_effective_displayed_badges(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public._resolve_effective_displayed_badges(UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public._resolve_effective_displayed_badges(UUID, UUID) FROM authenticated;

-- profile_badges(p_profile_id): the earned-badge list, callable about ANY profile by
-- any authenticated caller (see the "Badges" header above for why). The profile's
-- own owner sees every earned badge unfiltered (still covered-post gated on
-- 'shared', which is always a no-op for a self-view -- covered_post_visible is TRUE
-- whenever the viewer equals the covered account itself). Anyone else gets
-- _resolve_effective_displayed_badges' resolved four.
CREATE OR REPLACE FUNCTION public.profile_badges(p_profile_id UUID)
RETURNS TABLE (badge_id TEXT, earned_at TIMESTAMPTZ)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM public._ratchet_badges(p_profile_id);

    IF p_profile_id = auth.uid() THEN
        RETURN QUERY
        SELECT eb.badge_id, eb.earned_at
        FROM public.earned_badges eb
        WHERE eb.user_id = p_profile_id
          AND (
              eb.badge_id <> 'shared'
              OR public.covered_post_visible(auth.uid(), p_profile_id, eb.earned_at)
          )
        ORDER BY eb.earned_at ASC;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT r.badge_id, r.earned_at
    FROM public._resolve_effective_displayed_badges(p_profile_id, auth.uid()) r;
END;
$$;
REVOKE ALL ON FUNCTION public.profile_badges(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.profile_badges(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.profile_badges(UUID) TO authenticated;

-- profile_film_stats(p_profile_id): frames shot / rolls developed / shooting since,
-- replacing follower/following counts on the profile by design -- those can only
-- ever look like failure on a new account; these three numbers only ever go up.
-- Same SECURITY DEFINER / callable-about-anyone posture as profile_badges.
-- shooting_since is NULL for an account with zero photos; the client should simply
-- not render the line rather than treating NULL as an error.
CREATE OR REPLACE FUNCTION public.profile_film_stats(p_profile_id UUID)
RETURNS TABLE (
    frames_shot     BIGINT,
    rolls_developed BIGINT,
    shooting_since  TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT
        COUNT(*)::BIGINT AS frames_shot,
        COUNT(DISTINCT p.roll_id) FILTER (
            WHERE p.roll_id IS NOT NULL AND public.is_roll_developed(p.roll_id)
        )::BIGINT AS rolls_developed,
        MIN(p.taken_at) AS shooting_since
    FROM public.photos p
    WHERE p.user_id = p_profile_id;
$$;
REVOKE ALL ON FUNCTION public.profile_film_stats(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.profile_film_stats(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.profile_film_stats(UUID) TO authenticated;

-- ============================================================
-- Chapters: profile_chapters() + chapter_photos(), folded from
-- supabase/migrations/2026-09-03_chapters.sql and rewritten posted-only by
-- supabase/migrations/2026-09-04_chapters_posted_only.sql. The profile's
-- monthly recap -- a shelf of month covers on the profile (design 3a) and
-- a per-month reveal-style playback (design 3b). See the 2026-09-04
-- migration for the full rationale (the self-case proof in particular);
-- summarized here so a fresh run needs no other file.
--
-- MONTHS ARE COMPUTED, NOT STORED: no backfill table, no data migration --
-- a month exists purely because posts rows fall in it, LIVE AND GROWING
-- (the current month included), all the way back to a person's first
-- post.
--
-- VISIBILITY (OWNER DECISION 2026-09-04, one rule for every viewer,
-- including the profile's own owner): a chapter is what you shared. Only
-- POSTED photos count -- unposted developed photos and private roll shots
-- are excluded even from the shooter's own page now -- gated by the exact
-- predicate "posts: readable by authenticated" already enforces (not
-- hidden, not blocked either way, not covered), confirmed live via
-- FeedService.fetchUserPosts (the profile grid's own query), reusing the
-- same covered_post_visible/is_blocked_either_way helpers that policy
-- calls rather than re-deriving the rule. shot_count means posted shots;
-- roll_count means distinct rolls among those posted shots. The viewer
-- looking at their own page needs no special-casing: covered_post_visible
-- resolves to TRUE for viewer = author regardless of is_owner (the
-- covered_post_windows row that makes post_is_covered true for the author
-- is the SAME row the third disjunct's EXISTS checks for viewer = author),
-- and is_blocked_either_way(x, x) is always FALSE because public.blocks
-- carries CHECK (blocker_id <> blocked_id).
--
-- MONTH BOUNDARY: taken_at shifted back 4 hours (FeedUnit.dayBoundaryHour)
-- before truncating to month, same shift darkroom_month_summary applies,
-- fixed at UTC rather than a client-supplied zone -- FLIM stores no
-- per-user timezone column by design (see usage_events above), and this
-- function's signature is the agreed Swift contract with no zone
-- parameter. Accepted deviation: a shot within a few hours of local
-- midnight near a month boundary can land in a different month here than
-- in the Darkroom's own, locally-zoned month view for a user far from UTC.
--
-- COVERS: up to 4, most recent first (NOT the Darkroom's oldest-first
-- filmstrip -- the Chapters contract calls for a preview of the month's
-- latest activity), COALESCE(thumb_path, storage_path) for the same
-- pre-thumb-column fallback every other cover path in this schema uses.
--
-- SECURITY DEFINER on both: required to read public.photos for roll_id
-- (posts does not denormalize it), for a viewer who is not that photo's
-- owner or roll member -- public.photos' own RLS would otherwise hide it.
-- There is no own-page branch anymore, so there is nothing for the
-- elevated rights to leak: every row returned already passed the exact
-- posts-visibility predicate RLS enforces for every caller. chapter_photos
-- is capped at 1000 rows (PostgREST caps a SETOF result anyway; this makes
-- it explicit).
--
-- POST_ID (added by 2026-09-05_chapter_photos_post_id.sql): reactions and
-- comments live on the POST (public.post_reactions / public.post_comments),
-- never on the photo -- chapter_stats below already counts them that way.
-- chapter_photos is posted-only, so post_id is NEVER NULL here; it lets the
-- app open a tapped chapter photo as a post detail view instead of a
-- photo-id lookup against the wrong table. DROP FUNCTION IF EXISTS
-- precedes both CREATE statements below because Postgres will not let
-- CREATE OR REPLACE change a function's RETURNS TABLE column list in
-- place; the DROP+CREATE is safe to re-run and grants are restored
-- immediately after, identical to before.
-- ============================================================

CREATE OR REPLACE FUNCTION public.profile_chapters(p_profile_id UUID)
RETURNS TABLE (
    month_start   DATE,
    shot_count    INTEGER,
    roll_count    INTEGER,
    cover_paths   TEXT[],
    first_shot_at TIMESTAMPTZ,
    last_shot_at  TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH source AS (
        -- Posted photos only, one rule for every viewer including the
        -- profile's own owner -- see the header above for why the self
        -- case needs no special handling. Joined to photos only for
        -- roll_id, which posts does not denormalize; the join is safe
        -- because the row is only reachable once the post itself has
        -- passed the visibility gate below.
        SELECT p.id, po.taken_at, p.roll_id,
               COALESCE(po.thumb_path, po.storage_path) AS display_path
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
    ),
    bucketed AS (
        SELECT
            date_trunc('month', (taken_at - interval '4 hours') AT TIME ZONE 'utc')::date AS bucket_month,
            taken_at, roll_id, display_path
        FROM source
    ),
    ranked_covers AS (
        SELECT bucket_month, display_path,
               row_number() OVER (PARTITION BY bucket_month ORDER BY taken_at DESC) AS rn
        FROM bucketed
    )
    SELECT
        b.bucket_month,
        count(*)::integer,
        count(DISTINCT b.roll_id) FILTER (WHERE b.roll_id IS NOT NULL)::integer,
        COALESCE(
            (SELECT array_agg(rc.display_path ORDER BY rc.rn)
             FROM ranked_covers rc
             WHERE rc.bucket_month = b.bucket_month AND rc.rn <= 4),
            ARRAY[]::text[]
        ),
        min(b.taken_at),
        max(b.taken_at)
    FROM bucketed b
    GROUP BY b.bucket_month
    ORDER BY b.bucket_month DESC;
$$;

REVOKE ALL ON FUNCTION public.profile_chapters(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.profile_chapters(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.profile_chapters(UUID) TO authenticated;

DROP FUNCTION IF EXISTS public.chapter_photos(UUID, DATE);

CREATE FUNCTION public.chapter_photos(p_profile_id UUID, p_month_start DATE)
RETURNS TABLE (
    id           UUID,
    taken_at     TIMESTAMPTZ,
    thumb_path   TEXT,
    feed_path    TEXT,
    storage_path TEXT,
    roll_id      UUID,
    roll_name    TEXT,
    post_id      UUID
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH source AS (
        -- Same posted-only rule as profile_chapters above. post_id is the
        -- same posts row already joined for taken_at/thumb_path/etc, never
        -- NULL here -- see the POST_ID note above this function.
        SELECT p.id, po.taken_at, po.thumb_path, po.feed_path, po.storage_path, p.roll_id,
               po.id AS post_id
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
    )
    SELECT s.id, s.taken_at, s.thumb_path, s.feed_path, s.storage_path, s.roll_id, r.name, s.post_id
    FROM source s
    LEFT JOIN public.rolls r ON r.id = s.roll_id
    WHERE date_trunc('month', (s.taken_at - interval '4 hours') AT TIME ZONE 'utc')::date = p_month_start
    ORDER BY s.taken_at ASC
    LIMIT 1000;
$$;

REVOKE ALL ON FUNCTION public.chapter_photos(UUID, DATE) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.chapter_photos(UUID, DATE) FROM anon;
GRANT EXECUTE ON FUNCTION public.chapter_photos(UUID, DATE) TO authenticated;

-- New hot-path index: both functions above filter posts by user_id and
-- bucket/order by taken_at. posts_user_created_idx (above) covers user_id +
-- created_at, a different column, so this is a genuinely new index.
CREATE INDEX IF NOT EXISTS posts_user_taken_idx ON public.posts (user_id, taken_at DESC);

-- ============================================================
-- chapter_stats(): the "month in numbers" superset, folded from
-- supabase/migrations/2026-09-04_chapter_stats.sql. See that file's header
-- for the full visibility/omission/timezone contract; the block below is
-- the current shape verbatim.
--
-- VISIBILITY OF THE UNDERLYING PHOTOS: computed ONLY over the exact same
-- posted photos chapter_photos(p_profile_id, p_month_start) would return
-- to THIS caller for THIS month -- the "source" CTE below is a
-- byte-for-byte copy of chapter_photos' own source CTE, narrowed to the
-- one month. A stat can never reference a photo the caller could not
-- already see in that profile's grid or Chapters playback.
--
-- REACTIONS/COMMENTS SOURCE: chapter_photos deals only in POSTED photos,
-- each with exactly one row in public.posts. The feed's own reaction/
-- comment batching (FeedService.batchReactions / batchComments) counts a
-- shared post via public.post_reactions / public.post_comments keyed on
-- post_id -- NOT public.photo_reactions / public.photo_comments, which
-- back the separate roll-photo-thread UI and are never joined into a feed
-- card's own counts. This function counts post_reactions / post_comments
-- for the same reason: a chapter stat about "reactions received" must
-- match what the feed itself would have shown on that same shared post.
--
-- NIGHT_SHOTS TIMEZONE ASSUMPTION: "22:00-04:00" is evaluated in
-- America/New_York, FLIM's current user base, not a per-user zone (FLIM
-- has none). Documented known gap, not an oversight.
--
-- OMISSION RULE: a stat row is omitted entirely, never returned as a
-- zero, whenever there is nothing to say for it that month.
-- shots/first_shot/last_shot/streak_days are the only rows guaranteed
-- present whenever the month has any posted shots at all.
--
-- VISIBILITY PICK: users.chapter_public_stats is the profile owner's own
-- allow-list of which stat_key values everyone ELSE may see on their
-- card. The EMPTY array (the default) means "everything public", so this
-- migration changes nothing for anyone who has never opened the picker.
-- The profile owner always sees every row regardless of their own pick.
-- The column itself (and its CHECK, and its authenticated column-level
-- SELECT grant) live earlier in this file, next to
-- hidden_from_discovery/signup_ordinal -- see that block's own comment
-- for why the load-ordering matters.
--
-- POST_ID (added by 2026-09-05_chapter_photos_post_id.sql): most_reacted,
-- most_commented, first_shot, and last_shot are the only stat_key values
-- that already carry a non-null photo_id; each now also carries the post_id
-- of the same posts row (reactions and comments live on the POST, never on
-- the photo -- see the REACTIONS/COMMENTS SOURCE note above). Every other
-- stat_key keeps post_id NULL, same as its existing NULL photo_id. DROP
-- FUNCTION IF EXISTS precedes the CREATE below for the same
-- return-type-change reason documented next to chapter_photos above.
--
-- FIVE MORE KEYS (added by 2026-09-05_chapter_stats_more.sql) -- also carry a
-- new USER_ID column, nullable, NULL on every existing stat_key, set only by
-- biggest_fan and roll_mvp so the app can open that person's profile:
--   * biggest_fan: who reacted to the owner's posted shots most that month,
--     excluding the owner reacting to themself. Grouped over `source` joined
--     to post_reactions by reactor. EXTRA visibility gate beyond the usual
--     source predicate: `source` guarantees the CALLER can see the owner's
--     posts, but not that the caller can see the REACTOR -- a fan blocked
--     either way with the caller is skipped for the next highest, same
--     omission rule if none remain.
--   * top_given_reaction: the emoji the OWNER gave out most that month,
--     across every post they reacted to (their own behaviour, not their
--     posts, so `source` does not apply). Bounded on the reaction's own
--     created_at with the same 04:00 shift. Only visibility rule: exclude
--     reactions on posts by someone blocked either way with the CALLER, so a
--     viewer cannot learn about a relationship they cannot see.
--   * golden_hour: the America/New_York hour (0-23) with the most posted
--     shots, over `source`, same TIMEZONE ASSUMPTION as night_shots.
--     value_text is that hour's shot count as text. Omitted under 3 shots
--     that month.
--   * roll_mvp: among rolls the owner posted into that month, the other
--     member who shot the most into those rolls, from public.photos
--     directly. ROLL VISIBILITY uses the exact predicate from the "photos:
--     roll members can read shared" storage policy (NOT hidden, is_roll_member
--     for the CALLER, not blocked either way with the caller), not
--     people_shot_with's simpler unfiltered count -- roll membership alone
--     does not imply the caller may see a specific member's shots (blocking
--     never touches roll_members).
--   * longest_gap: the largest gap in days between two consecutive distinct
--     posted-shot days that month, via the standard LAG-over-distinct-days
--     calculation. Carries the photo that ended the gap (earliest shot on the
--     day the drought broke). Omitted under 2 distinct shot days or a gap
--     under 3 days.
-- ============================================================

DROP FUNCTION IF EXISTS public.chapter_stats(UUID, DATE);

CREATE FUNCTION public.chapter_stats(p_profile_id UUID, p_month_start DATE)
RETURNS TABLE (
    stat_key         TEXT,
    value_int        INTEGER,
    value_text       TEXT,
    photo_id         UUID,
    photo_thumb_path TEXT,
    post_id          UUID,
    user_id          UUID
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH source AS (
        -- Byte-for-byte the same predicate as chapter_photos' own source CTE,
        -- narrowed to the one month up front so every CTE below it is already
        -- scoped correctly.
        SELECT po.id AS post_id, p.id AS photo_id, po.taken_at, p.roll_id,
               COALESCE(po.thumb_path, po.storage_path) AS display_path
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
          AND date_trunc('month', (po.taken_at - interval '4 hours') AT TIME ZONE 'utc')::date = p_month_start
    ),
    reaction_counts AS (
        SELECT s.post_id, s.photo_id, s.display_path, s.taken_at, count(*) AS cnt
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        GROUP BY s.post_id, s.photo_id, s.display_path, s.taken_at
    ),
    comment_counts AS (
        SELECT s.post_id, s.photo_id, s.display_path, s.taken_at, count(*) AS cnt
        FROM source s
        JOIN public.post_comments pc ON pc.post_id = s.post_id
        GROUP BY s.post_id, s.photo_id, s.display_path, s.taken_at
    ),
    reaction_emoji AS (
        SELECT pr.emoji, count(*) AS cnt
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        GROUP BY pr.emoji
    ),
    day_bucketed AS (
        SELECT s.photo_id, s.post_id, s.display_path, s.taken_at,
               date_trunc('day', (s.taken_at - interval '4 hours') AT TIME ZONE 'utc')::date AS shot_day
        FROM source s
    ),
    day_counts AS (
        SELECT shot_day, count(*) AS cnt FROM day_bucketed GROUP BY shot_day
    ),
    streaks AS (
        -- Classic gaps-and-islands: within a sequence of distinct days, a run of
        -- CONSECUTIVE days shares the same (day - row_number()) value.
        SELECT shot_day, shot_day - (row_number() OVER (ORDER BY shot_day))::int AS grp
        FROM (SELECT DISTINCT shot_day FROM day_bucketed) d
    ),
    streak_lengths AS (
        SELECT grp, count(*) AS len FROM streaks GROUP BY grp
    ),
    roll_ids AS (
        SELECT DISTINCT roll_id FROM source WHERE roll_id IS NOT NULL
    ),
    -- ---- biggest_fan ----
    fan_counts AS (
        SELECT pr.user_id AS reactor_id, count(*) AS cnt, max(pr.created_at) AS last_reacted_at
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        WHERE pr.user_id <> p_profile_id
        GROUP BY pr.user_id
    ),
    -- ---- top_given_reaction (owner's own behaviour, source CTE does not apply) ----
    given_reactions AS (
        SELECT pr.emoji, count(*) AS cnt
        FROM public.post_reactions pr
        JOIN public.posts po ON po.id = pr.post_id
        WHERE pr.user_id = p_profile_id
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND date_trunc('month', (pr.created_at - interval '4 hours') AT TIME ZONE 'utc')::date = p_month_start
        GROUP BY pr.emoji
    ),
    -- ---- golden_hour ----
    hour_counts AS (
        SELECT EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE 'America/New_York'))::int AS hr, count(*) AS cnt
        FROM source s
        GROUP BY hr
    ),
    -- ---- roll_mvp: same visibility predicate as the "photos: roll members can
    -- read shared" storage policy, not the simpler unfiltered people_shot_with
    -- count -- see the header comment above for why. ----
    roll_mvp_counts AS (
        SELECT p.user_id AS shooter_id, count(*) AS cnt
        FROM public.photos p
        WHERE p.roll_id IN (SELECT roll_id FROM roll_ids)
          AND p.user_id <> p_profile_id
          AND NOT p.hidden
          AND public.is_roll_member(p.roll_id)
          AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)
        GROUP BY p.user_id
    ),
    -- ---- longest_gap ----
    distinct_days AS (
        SELECT DISTINCT shot_day FROM day_bucketed
    ),
    day_gaps AS (
        SELECT shot_day, shot_day - LAG(shot_day) OVER (ORDER BY shot_day) AS gap_days
        FROM distinct_days
    ),
    gap_pick AS (
        SELECT shot_day, gap_days
        FROM day_gaps
        WHERE gap_days IS NOT NULL
        ORDER BY gap_days DESC, shot_day ASC
        LIMIT 1
    ),
    gap_ending_photo AS (
        -- The earliest shot on the day that ended the gap (first shot back
        -- after the drought), matched back to day_bucketed rather than
        -- re-deriving shot_day from taken_at a second time.
        SELECT db.photo_id, db.display_path, db.post_id, gp.gap_days
        FROM gap_pick gp
        JOIN day_bucketed db ON db.shot_day = gp.shot_day
        ORDER BY db.taken_at ASC
        LIMIT 1
    ),
    stats (stat_key, value_int, value_text, photo_id, photo_thumb_path, post_id, user_id) AS (
        (SELECT 'shots'::text, count(*)::int, NULL::text, NULL::uuid, NULL::text, NULL::uuid, NULL::uuid
         FROM source
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'reactions_received', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s JOIN public.post_reactions pr ON pr.post_id = s.post_id
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'comments_received', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s JOIN public.post_comments pc ON pc.post_id = s.post_id
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'most_reacted', rc.cnt::int, NULL, rc.photo_id, rc.display_path, rc.post_id, NULL
         FROM reaction_counts rc
         ORDER BY rc.cnt DESC, rc.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'most_commented', cc.cnt::int, NULL, cc.photo_id, cc.display_path, cc.post_id, NULL
         FROM comment_counts cc
         ORDER BY cc.cnt DESC, cc.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'top_reaction', re.cnt::int, re.emoji, NULL, NULL, NULL, NULL
         FROM reaction_emoji re
         ORDER BY re.cnt DESC, re.emoji ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'busiest_day', dc.cnt::int, to_char(dc.shot_day, 'YYYY-MM-DD'), NULL, NULL, NULL, NULL
         FROM day_counts dc
         ORDER BY dc.cnt DESC, dc.shot_day DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'night_shots', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s
         WHERE EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE 'America/New_York')) >= 22
            OR EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE 'America/New_York')) < 4
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'streak_days', max(len)::int, NULL, NULL, NULL, NULL, NULL
         FROM streak_lengths)

        UNION ALL
        (SELECT 'rolls_count', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM roll_ids
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'people_shot_with', count(DISTINCT rm.user_id)::int, NULL, NULL, NULL, NULL, NULL
         FROM public.roll_members rm
         WHERE rm.roll_id IN (SELECT roll_id FROM roll_ids)
           AND rm.user_id <> p_profile_id
         HAVING count(DISTINCT rm.user_id) > 0)

        UNION ALL
        (SELECT 'first_shot', NULL, NULL, s.photo_id, s.display_path, s.post_id, NULL
         FROM source s
         ORDER BY s.taken_at ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'last_shot', NULL, NULL, s.photo_id, s.display_path, s.post_id, NULL
         FROM source s
         ORDER BY s.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'biggest_fan', fc.cnt::int, u.username, NULL, NULL, NULL, fc.reactor_id
         FROM fan_counts fc
         JOIN public.users u ON u.id = fc.reactor_id
         WHERE NOT public.is_blocked_either_way(auth.uid(), fc.reactor_id)
         ORDER BY fc.cnt DESC, fc.last_reacted_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'top_given_reaction', gr.cnt::int, gr.emoji, NULL, NULL, NULL, NULL
         FROM given_reactions gr
         ORDER BY gr.cnt DESC, gr.emoji ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'golden_hour', hc.hr::int, hc.cnt::text, NULL, NULL, NULL, NULL
         FROM hour_counts hc
         WHERE (SELECT count(*) FROM source) >= 3
         ORDER BY hc.cnt DESC, hc.hr ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'roll_mvp', rmc.cnt::int, u.username, NULL, NULL, NULL, rmc.shooter_id
         FROM roll_mvp_counts rmc
         JOIN public.users u ON u.id = rmc.shooter_id
         ORDER BY rmc.cnt DESC, u.username ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'longest_gap', gep.gap_days::int, NULL, gep.photo_id, gep.display_path, gep.post_id, NULL
         FROM gap_ending_photo gep
         WHERE gep.gap_days >= 3)
    ),
    owner_pick AS (
        SELECT chapter_public_stats FROM public.users WHERE id = p_profile_id
    )
    SELECT st.stat_key, st.value_int, st.value_text, st.photo_id, st.photo_thumb_path, st.post_id, st.user_id
    FROM stats st
    WHERE auth.uid() = p_profile_id
       OR EXISTS (
            SELECT 1 FROM owner_pick op
            WHERE COALESCE(array_length(op.chapter_public_stats, 1), 0) = 0
               OR st.stat_key = ANY(op.chapter_public_stats)
          );
$$;

REVOKE ALL ON FUNCTION public.chapter_stats(UUID, DATE) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.chapter_stats(UUID, DATE) FROM anon;
GRANT EXECUTE ON FUNCTION public.chapter_stats(UUID, DATE) TO authenticated;

-- set_chapter_public_stats(p_keys): the only write path for a user's own
-- chapter_public_stats pick. Pattern after set_displayed_badges below:
-- zero-trust on input, pinned to auth.uid() (no p_user_id argument, nothing to
-- spoof), NULL treated the same as '{}' (both mean "show everything" per the
-- empty-array convention above), every element validated against the exact
-- same fixed key list the table CHECK constraint enforces, idempotent, and the
-- saved array is returned so the caller can confirm what stuck without a
-- second round trip.
CREATE OR REPLACE FUNCTION public.set_chapter_public_stats(p_keys TEXT[])
RETURNS TEXT[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_keys TEXT[] := COALESCE(p_keys, ARRAY[]::text[]);
BEGIN
    IF array_position(v_keys, NULL) IS NOT NULL THEN
        RAISE EXCEPTION 'chapter_public_stats: key cannot be null';
    END IF;

    IF NOT (v_keys <@ ARRAY[
        'most_reacted', 'most_commented', 'reactions_received', 'comments_received',
        'top_reaction', 'busiest_day', 'night_shots', 'streak_days', 'rolls_count',
        'people_shot_with', 'first_shot', 'last_shot', 'shots',
        'biggest_fan', 'top_given_reaction', 'golden_hour', 'roll_mvp', 'longest_gap'
    ]::text[]) THEN
        RAISE EXCEPTION 'chapter_public_stats: unknown stat key';
    END IF;

    UPDATE public.users SET chapter_public_stats = v_keys WHERE id = auth.uid();

    RETURN v_keys;
END;
$$;
REVOKE ALL ON FUNCTION public.set_chapter_public_stats(TEXT[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_chapter_public_stats(TEXT[]) FROM anon;
GRANT EXECUTE ON FUNCTION public.set_chapter_public_stats(TEXT[]) TO authenticated;

-- set_displayed_badges(p_badge_ids): the only write path for a user's own
-- displayed_badges selection. Zero-trust on input: pinned to auth.uid() (no
-- p_user_id argument exists, so nothing to spoof), NULL clears back to the
-- automatic default, '{}' is accepted and stored as "show none", at most 4 ids, no
-- NULL element, no duplicates, and every id must already be held in earned_badges --
-- validated against the ledger directly rather than any badge catalog, so this stays
-- correct with no edit needed whenever the catalog above grows. The caller's own
-- given order is preserved exactly as provided.
CREATE OR REPLACE FUNCTION public.set_displayed_badges(p_badge_ids TEXT[])
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_len   INT;
    v_distinct_count INT;
    v_held_count     INT;
BEGIN
    IF p_badge_ids IS NULL THEN
        UPDATE public.users SET displayed_badges = NULL WHERE id = auth.uid();
        RETURN;
    END IF;

    IF array_position(p_badge_ids, NULL) IS NOT NULL THEN
        RAISE EXCEPTION 'displayed_badges: badge id cannot be null';
    END IF;

    v_len := COALESCE(array_length(p_badge_ids, 1), 0);

    IF v_len > 4 THEN
        RAISE EXCEPTION 'displayed_badges: at most 4 badges, got %', v_len;
    END IF;

    SELECT COUNT(DISTINCT x) INTO v_distinct_count FROM unnest(p_badge_ids) AS x;
    IF v_distinct_count <> v_len THEN
        RAISE EXCEPTION 'displayed_badges: duplicate badge id';
    END IF;

    SELECT COUNT(*) INTO v_held_count
    FROM public.earned_badges eb
    WHERE eb.user_id = auth.uid() AND eb.badge_id = ANY(p_badge_ids);
    IF v_held_count <> v_len THEN
        RAISE EXCEPTION 'displayed_badges: caller has not earned every selected badge';
    END IF;

    UPDATE public.users SET displayed_badges = p_badge_ids WHERE id = auth.uid();
END;
$$;
REVOKE ALL ON FUNCTION public.set_displayed_badges(TEXT[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_displayed_badges(TEXT[]) FROM anon;
GRANT EXECUTE ON FUNCTION public.set_displayed_badges(TEXT[]) TO authenticated;

-- own_effective_displayed_badges(): the caller's own resolved "what a stranger sees
-- on my profile right now" list, in display order, own profile only, no argument.
-- Zero arguments, hard-pinned to auth.uid() -- same non-negotiable rule every other
-- "own state" function in this file follows. Calls the shared resolver with
-- p_viewer = NULL (a stranger, never the caller themselves -- see
-- _resolve_effective_displayed_badges' own header) so a profile owner can answer
-- "which four actually show" without the resolver's covered-post gate reading as
-- "can I see my own badge," which is always yes. Does NOT ratchet -- profile_badges
-- and refresh_own_badges already own recording.
CREATE OR REPLACE FUNCTION public.own_effective_displayed_badges()
RETURNS TABLE (badge_id TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    RETURN QUERY
    SELECT r.badge_id
    FROM public._resolve_effective_displayed_badges(auth.uid(), NULL::uuid) WITH ORDINALITY
        AS r(badge_id, earned_at, ord)
    ORDER BY r.ord ASC;
END;
$$;
REVOKE ALL ON FUNCTION public.own_effective_displayed_badges() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.own_effective_displayed_badges() FROM anon;
GRANT EXECUTE ON FUNCTION public.own_effective_displayed_badges() TO authenticated;

-- refresh_own_badges(): ratchets the CALLER's own predicates (profile_badges only
-- ever ratchets the profile being VIEWED, so nothing ever recorded a badge for the
-- person who earned it unless somebody else happened to open their profile first).
-- Zero arguments, hard-pinned to auth.uid(). Returns the caller's own unseen count
-- in the same round trip. Call this right after finishing a reveal, posting to the
-- feed, or on an app-foreground check -- anywhere the client wants to make sure
-- anything just-earned actually gets recorded, not just displayed.
CREATE OR REPLACE FUNCTION public.refresh_own_badges()
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM public._ratchet_badges(auth.uid());

    RETURN (
        SELECT COUNT(*)::BIGINT
        FROM public.earned_badges
        WHERE user_id = auth.uid() AND seen_at IS NULL
    );
END;
$$;
REVOKE ALL ON FUNCTION public.refresh_own_badges() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.refresh_own_badges() FROM anon;
GRANT EXECUTE ON FUNCTION public.refresh_own_badges() TO authenticated;

-- mark_own_badges_seen() / unseen_badge_count() / own_unseen_badges(): all three
-- take NO p_profile_id argument, on purpose, and resolve everything from
-- auth.uid() -- profile_badges can write to ANY profile's earned_badges as a side
-- effect of being viewed, so if any of these three trusted a caller-supplied
-- profile id instead, a caller could mark ANOTHER user's badge seen before that
-- user ever saw it, or read another user's unseen state outright.
CREATE OR REPLACE FUNCTION public.mark_own_badges_seen()
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    UPDATE public.earned_badges
    SET seen_at = now()
    WHERE user_id = auth.uid() AND seen_at IS NULL;
$$;

CREATE OR REPLACE FUNCTION public.unseen_badge_count()
RETURNS BIGINT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT COUNT(*)::BIGINT
    FROM public.earned_badges
    WHERE user_id = auth.uid() AND seen_at IS NULL;
$$;

-- badge_id ONLY -- no earned_at, no seen_at -- because the one thing this answers
-- is "which ids animate" at render time. Do not use earned_at ordering as a proxy
-- for "which are new": it is the date the thing HAPPENED, not when the ratchet
-- recorded it, so a badge inserted today can carry an old earned_at.
CREATE OR REPLACE FUNCTION public.own_unseen_badges()
RETURNS TABLE (badge_id TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT eb.badge_id
    FROM public.earned_badges eb
    WHERE eb.user_id = auth.uid() AND eb.seen_at IS NULL;
$$;

REVOKE ALL ON FUNCTION public.mark_own_badges_seen() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mark_own_badges_seen() FROM anon;
GRANT EXECUTE ON FUNCTION public.mark_own_badges_seen() TO authenticated;

REVOKE ALL ON FUNCTION public.unseen_badge_count() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.unseen_badge_count() FROM anon;
GRANT EXECUTE ON FUNCTION public.unseen_badge_count() TO authenticated;

REVOKE ALL ON FUNCTION public.own_unseen_badges() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.own_unseen_badges() FROM anon;
GRANT EXECUTE ON FUNCTION public.own_unseen_badges() TO authenticated;

-- grant_badge / revoke_badge: owner-only hand-grant and its undo, for the two
-- badges with no predicate at all (founder, founding_crew). Same owner gate as
-- every other admin RPC in this schema: `IF NOT is_owner() THEN RAISE EXCEPTION`,
-- not a REVOKE, so a non-owner's call fails with a clean error rather than a
-- permission-denied at the transport layer. The grantable allow-list is checked
-- here AND enforced independently by earned_badges_grantable_check on the table
-- itself (the real backstop). revoke_badge is scoped to granted_by IS NOT NULL, so
-- it can only ever undo a hand-grant, never strip a predicate-earned badge -- the
-- "a badge, once earned, is never removed" guarantee holds even with an admin undo
-- tool in place. test_roll (retired into founding_crew) is no longer grantable.
CREATE OR REPLACE FUNCTION public.grant_badge(p_user_id UUID, p_badge_id TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    IF p_badge_id NOT IN ('founding_crew', 'founder') THEN
        RAISE EXCEPTION 'badge % is not grantable', p_badge_id;
    END IF;

    INSERT INTO public.earned_badges (user_id, badge_id, earned_at, granted_by)
    VALUES (p_user_id, p_badge_id, now(), auth.uid())
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.revoke_badge(p_user_id UUID, p_badge_id TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    DELETE FROM public.earned_badges
    WHERE user_id = p_user_id
      AND badge_id = p_badge_id
      AND granted_by IS NOT NULL;

    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.grant_badge(UUID, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.grant_badge(UUID, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.grant_badge(UUID, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.revoke_badge(UUID, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.revoke_badge(UUID, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.revoke_badge(UUID, TEXT) TO authenticated;

-- ============================================================
-- Remote push: device token storage. Needed only for REMOTE push (a roll-mate's
-- photo developing on their device); local notifications cover "your own photo
-- developed" with no backend. Applied separately as supabase/push/device_tokens.sql,
-- with the token-as-primary-key fix from supabase/migrations/2026-08-06_device_token_one_per_device.sql
-- folded in directly since this file reflects the current shape, not the history.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.device_tokens (
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    token      TEXT PRIMARY KEY,                    -- APNs device token (hex)
    platform   TEXT NOT NULL DEFAULT 'ios',
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
ALTER TABLE public.device_tokens ENABLE ROW LEVEL SECURITY;

-- A user can only see / write their own device tokens.
DROP POLICY IF EXISTS "device_tokens: own tokens" ON public.device_tokens;
CREATE POLICY "device_tokens: own tokens"
    ON public.device_tokens FOR ALL
    USING (user_id = auth.uid())
    WITH CHECK (user_id = auth.uid());

-- Helpful index for the Edge Function fan-out (look up tokens by user). Not implied
-- by the primary key, which is the token.
CREATE INDEX IF NOT EXISTS device_tokens_user_idx ON public.device_tokens (user_id);

-- Registration has to be able to move a device from one account to another, and
-- plain RLS cannot: an upsert becomes ON CONFLICT (token) DO UPDATE, whose USING
-- clause is checked against the row that still belongs to the previous account, so
-- the reassignment is silently filtered out. This function is the only way in.
-- It writes auth.uid() and nothing else, so a caller can only ever claim a device
-- for themselves.
CREATE OR REPLACE FUNCTION public.register_device_token(
    p_token    TEXT,
    p_platform TEXT DEFAULT 'ios'
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'register_device_token: not authenticated';
    END IF;

    IF p_token IS NULL OR length(trim(p_token)) = 0 THEN
        RAISE EXCEPTION 'register_device_token: token required';
    END IF;

    DELETE FROM public.device_tokens
    WHERE token = p_token
      AND user_id <> auth.uid();

    INSERT INTO public.device_tokens (user_id, token, platform, updated_at)
    VALUES (auth.uid(), p_token, COALESCE(p_platform, 'ios'), NOW())
    ON CONFLICT (token) DO UPDATE
        SET user_id    = auth.uid(),
            platform   = EXCLUDED.platform,
            updated_at = NOW();
END;
$$;

-- anon is revoked explicitly: Supabase's stock default privileges grant EXECUTE on
-- every new function to anon, and revoking PUBLIC leaves that grant in place.
REVOKE ALL ON FUNCTION public.register_device_token(TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.register_device_token(TEXT, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.register_device_token(TEXT, TEXT) TO authenticated;

-- Detach a device from push when the app has lost its session (2026-09-24, repository audit
-- finding 2). Applied separately as supabase/migrations/2026-09-24_detach_device_token.sql.
--
-- A server-forced sign-out (expired or revoked refresh token) leaves the client with no
-- session, so it cannot use the RLS-gated delete on device_tokens ("device_tokens: own
-- tokens" needs auth.uid()), and the row kept routing that account's pushes to a phone that
-- is signed out. The APNs token is the one thing the phone still holds. It is not exposed
-- anywhere else (device_tokens is readable only by its own account and by the service role),
-- and detaching it only stops pushes to that device: it reads nothing and writes nothing
-- else, so anon may call it. Deleting by token alone matches the table's key (one row per
-- device, see register_device_token).
CREATE OR REPLACE FUNCTION public.detach_device_token(p_token TEXT)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF p_token IS NULL OR length(trim(p_token)) = 0 THEN
        RAISE EXCEPTION 'detach_device_token: token required';
    END IF;

    DELETE FROM public.device_tokens
    WHERE token = p_token;
END;
$$;

-- anon is granted on purpose: the caller has no session by definition.
REVOKE ALL ON FUNCTION public.detach_device_token(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.detach_device_token(TEXT) TO anon, authenticated;

-- Track which developed photos / comments have already triggered a remote push so the
-- scheduled Edge Functions don't notify the same row twice. (post_reactions.push_sent,
-- follows.push_sent and photo_reactions.push_sent are already added above, closer to
-- their own tables; these three were missing from this file even though production has
-- carried them since the push feature shipped.)
ALTER TABLE public.photos         ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.post_comments  ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.photo_comments ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
CREATE INDEX IF NOT EXISTS post_comments_unpushed_idx  ON public.post_comments (push_sent) WHERE push_sent = FALSE;
CREATE INDEX IF NOT EXISTS photo_comments_unpushed_idx ON public.photo_comments (push_sent) WHERE push_sent = FALSE;

-- ============================================================
-- Invite requests from the website (request_invite RPC). The landing page asks a
-- stranger for their email and a line about who they'd put on a roll. They have no
-- session, so this follows the same shape as redeem_invite: an anon-callable
-- SECURITY DEFINER function in front of tables no client role can touch directly.
-- This does NOT allowlist anyone, it only records the ask. Applied separately as
-- supabase/migrations/2026-08-07_invite_requests.sql.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.invite_requests (
    email      TEXT PRIMARY KEY,
    note       TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    handled    BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS public.invite_request_rate (
    id           BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),
    window_start TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    attempts     INT NOT NULL DEFAULT 0
);
INSERT INTO public.invite_request_rate (id) VALUES (TRUE) ON CONFLICT DO NOTHING;

ALTER TABLE public.invite_requests     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.invite_request_rate ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.invite_requests     FROM anon, authenticated;
REVOKE ALL ON public.invite_request_rate FROM anon, authenticated;

-- Always returns TRUE for a well-formed address, whether the row was new, already
-- there, or dropped by the rate gate. A caller therefore cannot use this to test
-- whether an address has already asked. The only FALSE is a malformed address.
CREATE OR REPLACE FUNCTION public.request_invite(
    p_email TEXT,
    p_note  TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email    TEXT;
    v_note     TEXT;
    v_start    TIMESTAMPTZ;
    v_attempts INT;
BEGIN
    v_email := lower(trim(COALESCE(p_email, '')));

    IF length(v_email) > 254 OR v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' THEN
        RETURN FALSE;
    END IF;

    v_note := NULLIF(left(trim(COALESCE(p_note, '')), 500), '');

    SELECT window_start, attempts INTO v_start, v_attempts
    FROM public.invite_request_rate WHERE id FOR UPDATE;

    IF v_start < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.invite_request_rate SET window_start = NOW(), attempts = 1 WHERE id;
    ELSIF v_attempts >= 60 THEN
        RETURN TRUE;
    ELSE
        UPDATE public.invite_request_rate SET attempts = attempts + 1 WHERE id;
    END IF;

    INSERT INTO public.invite_requests (email, note)
    VALUES (v_email, v_note)
    ON CONFLICT (email) DO UPDATE
        SET note = COALESCE(EXCLUDED.note, public.invite_requests.note);

    RETURN TRUE;
END;
$$;

-- anon is the point here: the caller is a stranger on the website with no session.
-- authenticated is included so an existing user passing the link on doesn't error.
REVOKE ALL ON FUNCTION public.request_invite(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.request_invite(TEXT, TEXT) TO anon, authenticated;

-- ============================================================
-- SQL layer for the flim-app.com/admin dashboard: invite queue. The dashboard is a
-- static page calling Supabase from the browser with the publishable key and the
-- owner's own logged-in session, so grants alone can't be the gate — is_owner()
-- inside each body is. Every mutation raises, every list function quietly returns
-- nothing, for any non-owner caller. Applied separately as
-- supabase/migrations/2026-08-07_admin_dashboard.sql (this is the final, gated
-- shape of approve_invite_request; it superseded the ungated version originally
-- shipped in supabase/migrations/2026-08-07_approve_invite_request.sql).
-- ============================================================
-- Dropped first: 2026-10-06_waitlist.sql (folded at the end of this file) widened its return
-- type, and CREATE OR REPLACE cannot change a return type, so a rerun would stop here.
DROP FUNCTION IF EXISTS public.list_invite_requests();
CREATE OR REPLACE FUNCTION public.list_invite_requests()
RETURNS TABLE (
    email      TEXT,
    note       TEXT,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT ir.email, ir.note, ir.created_at
    FROM public.invite_requests ir
    WHERE NOT ir.handled
    ORDER BY ir.created_at ASC;
END;
$$;

CREATE OR REPLACE FUNCTION public.approve_invite_request(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email TEXT;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    v_email := lower(trim(COALESCE(p_email, '')));
    IF v_email = '' THEN
        RETURN FALSE;
    END IF;

    INSERT INTO public.allowed_emails (email, note)
    VALUES (v_email, 'invite request')
    ON CONFLICT (email) DO NOTHING;

    UPDATE public.invite_requests SET handled = TRUE WHERE email = v_email;

    RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.decline_invite_request(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email TEXT;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    v_email := lower(trim(COALESCE(p_email, '')));
    IF v_email = '' THEN
        RETURN FALSE;
    END IF;

    UPDATE public.invite_requests SET handled = TRUE WHERE email = v_email;

    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.list_invite_requests() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_invite_requests() FROM anon;
GRANT EXECUTE ON FUNCTION public.list_invite_requests() TO authenticated;

REVOKE ALL ON FUNCTION public.approve_invite_request(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.approve_invite_request(TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.approve_invite_request(TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.decline_invite_request(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.decline_invite_request(TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.decline_invite_request(TEXT) TO authenticated;

-- ============================================================
-- SQL layer for the flim-app.com/admin dashboard: report queue. Same is_owner()
-- gate as the invite queue above. Neither report table tracked whether a report
-- had been looked at before this; push_sent (added near the block-enforcement
-- section above) tracks whether send-social-push already notified the owner's
-- phone, which is a separate concern from `handled`. Applied separately as
-- supabase/migrations/2026-08-07_admin_dashboard.sql.
-- ============================================================
ALTER TABLE public.photo_reports ADD COLUMN IF NOT EXISTS handled BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.user_reports  ADD COLUMN IF NOT EXISTS handled BOOLEAN NOT NULL DEFAULT FALSE;

CREATE INDEX IF NOT EXISTS photo_reports_unhandled_idx ON public.photo_reports (handled) WHERE handled = FALSE;
CREATE INDEX IF NOT EXISTS user_reports_unhandled_idx  ON public.user_reports  (handled) WHERE handled = FALSE;

-- Reported photos carry their paths, caption and reporters since
-- supabase/migrations/2026-09-26_admin_report_detail.sql; the shape grew, so DROP first.
DROP FUNCTION IF EXISTS public.list_photo_reports();
CREATE FUNCTION public.list_photo_reports()
RETURNS TABLE (
    report_id         UUID,
    photo_id          UUID,
    reason            TEXT,
    report_count      BIGINT,
    created_at        TIMESTAMPTZ,
    reported_username TEXT,
    hidden            BOOLEAN,
    storage_path      TEXT,
    thumb_path        TEXT,
    feed_path         TEXT,
    caption           TEXT,
    posted            BOOLEAN,
    reporters         JSONB
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF public.is_owner() IS NOT TRUE THEN
        RETURN;
    END IF;

    RETURN QUERY
    WITH counts AS (
        SELECT
            pr.photo_id,
            COUNT(DISTINCT pr.reporter_id) AS report_count,
            MIN(pr.created_at)             AS first_reported_at
        FROM public.photo_reports pr
        WHERE NOT pr.handled
        GROUP BY pr.photo_id
    ),
    latest AS (
        SELECT DISTINCT ON (pr.photo_id)
            pr.id, pr.photo_id, pr.reason
        FROM public.photo_reports pr
        WHERE NOT pr.handled
        ORDER BY pr.photo_id, pr.created_at DESC
    ),
    who AS (
        SELECT pr.photo_id,
               jsonb_agg(jsonb_build_object(
                   'username',   ru.username,
                   'reason',     pr.reason,
                   'created_at', pr.created_at
               ) ORDER BY pr.created_at ASC) AS reporters
        FROM public.photo_reports pr
        LEFT JOIN public.users ru ON ru.id = pr.reporter_id
        WHERE NOT pr.handled
        GROUP BY pr.photo_id
    )
    SELECT
        latest.id,
        latest.photo_id,
        latest.reason,
        counts.report_count,
        counts.first_reported_at,
        u.username,
        ph.hidden,
        ph.storage_path,
        ph.thumb_path,
        ph.feed_path,
        (SELECT po.caption FROM public.posts po
          WHERE po.photo_id = ph.id ORDER BY po.created_at DESC LIMIT 1),
        EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = ph.id),
        who.reporters
    FROM latest
    JOIN counts             ON counts.photo_id = latest.photo_id
    JOIN who                ON who.photo_id = latest.photo_id
    JOIN public.photos ph   ON ph.id = latest.photo_id
    JOIN public.users  u    ON u.id = ph.user_id
    ORDER BY counts.first_reported_at ASC;
END;
$$;

-- Its return shape grew on 2026-10-01 (folded in at the end of this file); a re-run must drop
-- the newer shape before this older one can be created again.
DROP FUNCTION IF EXISTS public.list_user_reports();
CREATE OR REPLACE FUNCTION public.list_user_reports()
RETURNS TABLE (
    report_id         UUID,
    reported_id       UUID,
    reported_username TEXT,
    reason            TEXT,
    report_count      BIGINT,
    created_at        TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;

    RETURN QUERY
    WITH counts AS (
        SELECT
            ur.reported_id,
            COUNT(DISTINCT ur.reporter_id) AS report_count,
            MIN(ur.created_at)             AS first_reported_at
        FROM public.user_reports ur
        WHERE NOT ur.handled
        GROUP BY ur.reported_id
    ),
    latest AS (
        SELECT DISTINCT ON (ur.reported_id)
            ur.id, ur.reported_id, ur.reason
        FROM public.user_reports ur
        WHERE NOT ur.handled
        ORDER BY ur.reported_id, ur.created_at DESC
    )
    SELECT
        latest.id,
        latest.reported_id,
        u.username,
        latest.reason,
        counts.report_count,
        counts.first_reported_at
    FROM latest
    JOIN counts          ON counts.reported_id = latest.reported_id
    JOIN public.users u  ON u.id = latest.reported_id
    ORDER BY counts.first_reported_at ASC;
END;
$$;

-- Hide or restore a reported photo by hand. photos.hidden is what auto_hide_reported
-- flips automatically at >= 2 distinct reporters; a manual call here either backs
-- that up early or overrides a false positive. posts denormalizes the same photo,
-- so a manual override has to touch both or the feed and the photo disagree.
CREATE OR REPLACE FUNCTION public.set_photo_hidden(p_photo_id UUID, p_hidden BOOLEAN)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    UPDATE public.photos SET hidden = p_hidden WHERE id = p_photo_id;
    UPDATE public.posts  SET hidden = p_hidden WHERE photo_id = p_photo_id;

    RETURN TRUE;
END;
$$;

-- Dismissing a row from list_photo_reports clears every report underneath that
-- photo, not just one, or the photo would reappear next load carrying whichever
-- report happened to survive.
CREATE OR REPLACE FUNCTION public.dismiss_photo_report(p_photo_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    UPDATE public.photo_reports SET handled = TRUE WHERE photo_id = p_photo_id AND NOT handled;

    RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.dismiss_user_report(p_reported_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    UPDATE public.user_reports SET handled = TRUE WHERE reported_id = p_reported_id AND NOT handled;

    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.list_photo_reports() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_photo_reports() FROM anon;
GRANT EXECUTE ON FUNCTION public.list_photo_reports() TO authenticated;

-- The owner reads a photo's objects while it has an open report (2026-09-26_admin_report_detail.sql).
-- SECURITY DEFINER because the check reads photo_reports and photos, whose row policies would
-- hide other people's reports and hidden photos from the owner's own session. It answers FALSE
-- for anyone but the owner (and for no user at all), so the grant to authenticated reveals nothing.
CREATE OR REPLACE FUNCTION public._owner_reviews_reported_object(p_name TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT public.is_owner() IS TRUE
       AND EXISTS (
           SELECT 1
           FROM public.photos p
           JOIN public.photo_reports pr ON pr.photo_id = p.id AND NOT pr.handled
           WHERE p_name IN (p.storage_path, p.thumb_path, p.feed_path)
       );
$$;
REVOKE ALL ON FUNCTION public._owner_reviews_reported_object(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._owner_reviews_reported_object(TEXT) TO authenticated;

DROP POLICY IF EXISTS "photos: owner reads reported" ON storage.objects;
CREATE POLICY "photos: owner reads reported"
    ON storage.objects FOR SELECT
    TO authenticated
    USING (
        bucket_id = 'photos'
        AND public._owner_reviews_reported_object(name)
    );

REVOKE ALL ON FUNCTION public.list_user_reports() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_user_reports() FROM anon;
GRANT EXECUTE ON FUNCTION public.list_user_reports() TO authenticated;

REVOKE ALL ON FUNCTION public.set_photo_hidden(UUID, BOOLEAN) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_photo_hidden(UUID, BOOLEAN) FROM anon;
GRANT EXECUTE ON FUNCTION public.set_photo_hidden(UUID, BOOLEAN) TO authenticated;

REVOKE ALL ON FUNCTION public.dismiss_photo_report(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.dismiss_photo_report(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.dismiss_photo_report(UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.dismiss_user_report(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.dismiss_user_report(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.dismiss_user_report(UUID) TO authenticated;

-- ============================================================
-- In-app feedback capture. The app's only feedback path used to be a mailto:
-- draft; this lands the report directly in the database plus build/device
-- context. Shape mirrors invite_requests / redeem_invite: a table with RLS on
-- and no policies, reachable only through SECURITY DEFINER functions, plus a
-- singleton rate-gate table. Unlike invite_requests, the caller is a signed-in
-- app user, so submit_feedback is granted to authenticated only, never anon,
-- and records auth.uid() itself rather than trusting a caller-supplied id.
-- Applied separately as supabase/migrations/2026-08-07_feedback.sql.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.feedback (
    id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id      UUID REFERENCES public.users(id) ON DELETE CASCADE,
    message      TEXT NOT NULL,
    app_version  TEXT,
    app_build    TEXT,
    os_version   TEXT,
    device_model TEXT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    handled      BOOLEAN NOT NULL DEFAULT FALSE
);
ALTER TABLE public.feedback ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.feedback FROM PUBLIC, anon, authenticated;

CREATE INDEX IF NOT EXISTS feedback_unhandled_idx ON public.feedback (created_at) WHERE NOT handled;
CREATE INDEX IF NOT EXISTS feedback_user_id_idx ON public.feedback (user_id);

CREATE TABLE IF NOT EXISTS public.feedback_rate (
    id           BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),
    window_start TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    attempts     INT NOT NULL DEFAULT 0
);
INSERT INTO public.feedback_rate (id) VALUES (TRUE) ON CONFLICT DO NOTHING;
ALTER TABLE public.feedback_rate ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.feedback_rate FROM PUBLIC, anon, authenticated;

-- auth.uid() is the only source of the author; a caller cannot claim to be
-- someone else. An empty/whitespace-only message returns FALSE rather than
-- erroring (client-side validation miss, not abuse); an over-length message is
-- silently trimmed to 2000 characters rather than rejected.
CREATE OR REPLACE FUNCTION public.submit_feedback(
    p_message      TEXT,
    p_app_version  TEXT,
    p_app_build    TEXT,
    p_os_version   TEXT,
    p_device_model TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_message  TEXT;
    v_window   TIMESTAMPTZ;
    v_attempts INT;
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN FALSE;
    END IF;

    v_message := LEFT(TRIM(COALESCE(p_message, '')), 2000);
    IF v_message = '' THEN
        RETURN FALSE;
    END IF;

    SELECT window_start, attempts INTO v_window, v_attempts
    FROM public.feedback_rate
    WHERE id = TRUE
    FOR UPDATE;

    IF v_window < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.feedback_rate SET window_start = NOW(), attempts = 1 WHERE id = TRUE;
    ELSIF v_attempts >= 50 THEN
        RAISE EXCEPTION 'rate_limited' USING ERRCODE = 'P0003';
    ELSE
        UPDATE public.feedback_rate SET attempts = attempts + 1 WHERE id = TRUE;
    END IF;

    INSERT INTO public.feedback (user_id, message, app_version, app_build, os_version, device_model)
    VALUES (
        auth.uid(),
        v_message,
        NULLIF(TRIM(COALESCE(p_app_version, '')), ''),
        NULLIF(TRIM(COALESCE(p_app_build, '')), ''),
        NULLIF(TRIM(COALESCE(p_os_version, '')), ''),
        NULLIF(TRIM(COALESCE(p_device_model, '')), '')
    );

    RETURN TRUE;
END;
$$;

-- Dropped first: 2026-09-29_three_silver_badges.sql (folded at the end of this file) adds user_id to
-- the return shape, and a re-run could not CREATE OR REPLACE this older shape over it.
DROP FUNCTION IF EXISTS public.list_feedback();
CREATE OR REPLACE FUNCTION public.list_feedback()
RETURNS TABLE (
    id           UUID,
    message      TEXT,
    app_version  TEXT,
    app_build    TEXT,
    os_version   TEXT,
    device_model TEXT,
    username     TEXT,
    created_at   TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT
        f.id,
        f.message,
        f.app_version,
        f.app_build,
        f.os_version,
        f.device_model,
        u.username,
        f.created_at
    FROM public.feedback f
    LEFT JOIN public.users u ON u.id = f.user_id
    WHERE NOT f.handled
    ORDER BY f.created_at ASC;
END;
$$;

CREATE OR REPLACE FUNCTION public.dismiss_feedback(p_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    UPDATE public.feedback SET handled = TRUE WHERE id = p_id;

    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_feedback(TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.submit_feedback(TEXT, TEXT, TEXT, TEXT, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.submit_feedback(TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.list_feedback() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_feedback() FROM anon;
GRANT EXECUTE ON FUNCTION public.list_feedback() TO authenticated;

REVOKE ALL ON FUNCTION public.dismiss_feedback(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.dismiss_feedback(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.dismiss_feedback(UUID) TO authenticated;

-- ============================================================
-- Server-side sweep for orphaned objects in the `photos` bucket. Three client bugs
-- can strand a Storage object without ever writing the row that references it; this
-- gives that class of bug a permanent backstop. READ side only: a SECURITY DEFINER
-- function that finds candidate orphans. It does not delete anything itself and does
-- not touch storage.objects rows directly — deletion happens exclusively through the
-- Storage HTTP API, from the sweep-orphaned-storage Edge Function.
--
-- Orphan definition: an object in bucket `photos` whose name appears in none of
-- photos.{storage_path,thumb_path,feed_path}, posts.{storage_path,thumb_path,feed_path},
-- users.{avatar_path,cover_path}, rolls.cover_path — AND older than p_min_age_hours
-- (default 48, since Storage uploads land bytes before the row referencing them is
-- written, so a recent unreferenced object is very likely a capture still in flight).
-- If a future migration adds another column that can hold a `photos` object name, it
-- MUST be added to the UNION below or this function will misreport live files.
-- Applied separately as supabase/migrations/2026-08-08_orphaned_storage_sweep.sql.
-- ============================================================
CREATE OR REPLACE FUNCTION public.list_orphaned_photos_objects(
    p_min_age_hours INTEGER DEFAULT 48,
    p_max_rows      INTEGER DEFAULT 5000
)
RETURNS TABLE (
    object_name TEXT,
    size_bytes  BIGINT,
    created_at  TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH referenced AS (
        SELECT storage_path AS p FROM public.photos WHERE storage_path IS NOT NULL
        UNION SELECT thumb_path  FROM public.photos WHERE thumb_path  IS NOT NULL
        UNION SELECT feed_path   FROM public.photos WHERE feed_path   IS NOT NULL
        UNION SELECT storage_path FROM public.posts WHERE storage_path IS NOT NULL
        UNION SELECT thumb_path   FROM public.posts WHERE thumb_path   IS NOT NULL
        UNION SELECT feed_path    FROM public.posts WHERE feed_path    IS NOT NULL
        UNION SELECT avatar_path FROM public.users WHERE avatar_path IS NOT NULL
        UNION SELECT cover_path  FROM public.users WHERE cover_path  IS NOT NULL
        UNION SELECT cover_path  FROM public.rolls WHERE cover_path  IS NOT NULL
    )
    SELECT o.name, (o.metadata ->> 'size')::BIGINT, o.created_at
    FROM storage.objects o
    WHERE o.bucket_id = 'photos'
      AND o.created_at < now() - make_interval(hours => p_min_age_hours)
      AND o.name NOT IN (SELECT p FROM referenced)
    ORDER BY o.created_at ASC
    LIMIT p_max_rows;
$$;

-- Internal function: only the sweep Edge Function (service_role) has any business
-- calling this. It reads across photos/posts/users/rolls/storage.objects, none of
-- which a client should be able to enumerate wholesale.
REVOKE ALL ON FUNCTION public.list_orphaned_photos_objects(INTEGER, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_orphaned_photos_objects(INTEGER, INTEGER) FROM anon, authenticated;

-- ============================================================
-- Activation instrumentation (FLIM 1.4). The app ships with no analytics of any
-- kind today, and this is a deliberate in-house replacement for a third-party SDK
-- (PostHog, Amplitude, etc): FLIM's own App Store listing promises "no algorithm,
-- no strangers", and shipping behavioural data off-device to a third party
-- contradicts that and adds a privacy disclosure. A table in a database the owner
-- already runs is cheaper, more private, and enough at this scale.
--
-- Every row is a "first time X happened" MILESTONE per user, not an event stream:
-- (user_id, event) is unique. This is what lets the client fire e.g. `first_shot`
-- on every single capture rather than maintaining a local "have I already logged
-- this" flag, simpler and less bug-prone on the client, the database is what makes
-- it idempotent, not client state.
--
-- Cost: capped at one row per (user, event) across the 8 known events below, so at
-- 1,000 users this is at most 8,000 rows, ever. Negligible.
--
-- Applied separately as supabase/migrations/2026-08-08_activation_events.sql.
-- ⚠️ run this BEFORE pushing the Swift client that calls log_activation_event.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.activation_events (
    id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE DEFAULT auth.uid(),
    event      TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    -- A typo in the client (or a future event nobody wired up here) is a loud
    -- constraint-violation error, not a silently-accepted junk row.
    CONSTRAINT activation_events_event_check CHECK (event IN (
        'first_launch', 'first_shot', 'roll_created', 'roll_joined',
        'invite_sent', 'invite_redeemed', 'post_shared', 'reveal_watched'
    ))
);

-- The idempotence guarantee itself, and the ON CONFLICT target
-- log_activation_event() below relies on.
CREATE UNIQUE INDEX IF NOT EXISTS activation_events_user_event_idx
    ON public.activation_events (user_id, event);
-- activation_funnel() groups by event across every user; cheap at this row count
-- regardless, but free to have.
CREATE INDEX IF NOT EXISTS activation_events_event_idx ON public.activation_events (event);

ALTER TABLE public.activation_events ENABLE ROW LEVEL SECURITY;

-- A user may insert only their own row, and in practice only ever does so through
-- log_activation_event() below (SECURITY DEFINER, runs as the table owner, which
-- bypasses this policy entirely). Kept anyway as the actual enforced boundary, not
-- "the RPC happens to be the only caller today".
DROP POLICY IF EXISTS "activation_events: insert own" ON public.activation_events;
CREATE POLICY "activation_events: insert own"
    ON public.activation_events FOR INSERT TO authenticated
    WITH CHECK (auth.uid() = user_id);

-- NOBODY may SELECT directly, not even the row's own user, only the owner, gated
-- the same way list_feedback / list_invite_requests / list_photo_reports already
-- are. Reads go through activation_funnel() below. No UPDATE or DELETE policy
-- exists at all, so both are refused outright under RLS, this table is append-only.
DROP POLICY IF EXISTS "activation_events: owner reads" ON public.activation_events;
CREATE POLICY "activation_events: owner reads"
    ON public.activation_events FOR SELECT TO authenticated
    USING (public.is_owner());

-- Writer RPC the client calls on every relevant action. No-op (not an error) when
-- auth.uid() is null, so a client bug (a stray call before sign-in, a race during
-- sign-out) can never crash a capture call. An unknown p_event still raises loudly
-- via the CHECK constraint above, that failure mode is intentional.
CREATE OR REPLACE FUNCTION public.log_activation_event(p_event TEXT)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN;
    END IF;

    INSERT INTO public.activation_events (user_id, event)
    VALUES (auth.uid(), p_event)
    ON CONFLICT (user_id, event) DO NOTHING;
END;
$$;

-- anon is revoked explicitly, not just PUBLIC: Supabase's stock default privileges
-- grant EXECUTE to anon at CREATE time, and REVOKE FROM PUBLIC does not remove a
-- role's own named grant. This project has been bitten by that more than once
-- (see register_device_token, submit_feedback above), so it's spelled out again.
REVOKE ALL ON FUNCTION public.log_activation_event(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.log_activation_event(TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.log_activation_event(TEXT) TO authenticated;

-- Reader RPC, owner-gated exactly like list_feedback/list_invite_requests: a
-- non-owner caller gets an empty result set, never an error and never real rows.
-- One row per KNOWN event, even ones with zero occurrences so far (LEFT JOIN, not
-- a plain GROUP BY over the table), so "0 of N have done this yet" is a visible
-- row rather than a missing one, plus the current total user count on every row,
-- so "of everyone who signed up, how many took a shot / joined a roll / invited
-- someone" reads off a single query.
CREATE OR REPLACE FUNCTION public.activation_funnel()
RETURNS TABLE (
    event          TEXT,
    distinct_users BIGINT,
    total_users    BIGINT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_total BIGINT;
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;

    SELECT COUNT(*) INTO v_total FROM public.users;

    RETURN QUERY
    SELECT
        ev.event,
        COALESCE(COUNT(DISTINCT ae.user_id), 0)::BIGINT AS distinct_users,
        v_total AS total_users
    FROM unnest(ARRAY[
        'first_launch', 'first_shot', 'roll_created', 'roll_joined',
        'invite_sent', 'invite_redeemed', 'post_shared', 'reveal_watched'
    ]) WITH ORDINALITY AS ev(event, ord)
    LEFT JOIN public.activation_events ae ON ae.event = ev.event
    GROUP BY ev.event, ev.ord
    ORDER BY ev.ord;
END;
$$;

REVOKE ALL ON FUNCTION public.activation_funnel() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.activation_funnel() FROM anon;
GRANT EXECUTE ON FUNCTION public.activation_funnel() TO authenticated;

-- ============================================================
-- Backfill: derive what the existing data already proves happened, so the funnel
-- isn't empty on day one. Every INSERT below uses that event's REAL historical
-- timestamp (never now()), and ON CONFLICT DO NOTHING makes each one idempotent,
-- safe to re-run every time this file runs, and safe to run alongside the live RPC
-- (whichever writes a given (user, event) row first wins; nothing is ever
-- overwritten, so a real captured event is never clobbered by a coarser backfilled
-- one or vice versa).
--
-- Derived, because the existing data unambiguously proves the event happened at a
-- specific, recoverable time:
--   first_shot      <- earliest public.photos row per user (taken_at)
--   roll_created     <- earliest public.rolls row per creator (created_at)
--   roll_joined      <- earliest public.roll_members row per user (joined_at)
--   reveal_watched   <- earliest public.roll_reveal_views row per user (viewed_at)
--   post_shared      <- earliest public.posts row per user (created_at); a posts
--                        row IS the "shared a photo to the feed" action, there is
--                        no other write path that creates one
--   invite_redeemed  <- redeem_invite() stamps allowed_emails.note with
--                        'invited_by:<uuid>' the moment a code is redeemed; joined
--                        back to the user who went on to sign up with that email,
--                        timestamped by allowed_emails.added_at (when the
--                        redemption itself happened, not when they later signed up)
--
-- NOT derived. No evidence exists anywhere in this schema for either, so nothing
-- is invented:
--   first_launch  <- nothing has ever recorded a launch or session; this table did
--                     not exist before this change, and there is no proxy for it
--                     (sign-in only proves an account exists, not that any
--                     particular later launch happened).
--   invite_sent   <- redeem_invite() records that a code WAS redeemed by someone,
--                     never that the owner's code was shared/sent out; a code that
--                     was sent but never used leaves no row anywhere. Only the
--                     client, going forward, can know this.
-- ============================================================
INSERT INTO public.activation_events (user_id, event, created_at)
SELECT user_id, 'first_shot', MIN(taken_at)
FROM public.photos
GROUP BY user_id
ON CONFLICT (user_id, event) DO NOTHING;

INSERT INTO public.activation_events (user_id, event, created_at)
SELECT created_by, 'roll_created', MIN(created_at)
FROM public.rolls
GROUP BY created_by
ON CONFLICT (user_id, event) DO NOTHING;

INSERT INTO public.activation_events (user_id, event, created_at)
SELECT user_id, 'roll_joined', MIN(joined_at)
FROM public.roll_members
GROUP BY user_id
ON CONFLICT (user_id, event) DO NOTHING;

INSERT INTO public.activation_events (user_id, event, created_at)
SELECT user_id, 'reveal_watched', MIN(viewed_at)
FROM public.roll_reveal_views
GROUP BY user_id
ON CONFLICT (user_id, event) DO NOTHING;

INSERT INTO public.activation_events (user_id, event, created_at)
SELECT user_id, 'post_shared', MIN(created_at)
FROM public.posts
GROUP BY user_id
ON CONFLICT (user_id, event) DO NOTHING;

INSERT INTO public.activation_events (user_id, event, created_at)
SELECT u.id, 'invite_redeemed', MIN(ae.added_at)
FROM public.allowed_emails ae
JOIN public.users u ON lower(u.email) = ae.email
WHERE ae.note LIKE 'invited_by:%'
GROUP BY u.id
ON CONFLICT (user_id, event) DO NOTHING;

-- ============================================================
-- Contextual reaction-bar emoji (FLIM 1.4). The reaction bar's first three emoji
-- (❤️ 🔥 😂) stay fixed; the last two become suggestions derived on-device at
-- capture time from Vision's VNClassifyImageRequest (no model shipped, no image
-- ever leaves the phone for this). This section stores that result and makes
-- sure it cannot spoil the reveal. Applied separately as
-- supabase/migrations/2026-08-08_photo_suggested_emoji.sql.
--
-- WHY THIS IS NOT A COLUMN ON public.photos, despite that being the natural first
-- instinct:
--
-- `public.photos` already has table-wide SELECT granted to anon/authenticated
-- (Supabase's default privileges at CREATE TABLE time), and its two SELECT
-- policies ("photos: own photos", "photos: roll members can see") make a roll
-- member's photo ROW readable the moment it's inserted, well before
-- develops_at, RLS on this table has never gated on develops_at, because the
-- client needs the countdown itself. Verified live against production
-- 2026-08-08 (synthetic rows, rolled back): as the NON-owning member of a roll
-- whose develops_at was hours in the future, `SELECT * FROM public.photos WHERE
-- id = <roll-mate's photo>` returned the full row.
--
-- A plain new column on that table inherits that exposure, and column-level
-- GRANT/REVOKE cannot fix it. Also verified live: once a table-wide SELECT grant
-- exists, `REVOKE SELECT (col) ... FROM authenticated` is a no-op
-- (has_column_privilege() still returns true for that role/column afterward).
-- The only privilege shape that actually withholds a single column, REVOKE the
-- whole table's SELECT then GRANT back an explicit column allowlist (the same
-- pattern already used for `users`/`profiles` above), was also verified live to
-- break every existing `.select()` call with no explicit column list in
-- PhotoService/FeedService/RollService: those resolve to `select=*`, which
-- requires table-wide privilege and fails with "permission denied for table
-- photos" the instant that privilege is narrowed to a column allowlist. Fixing
-- that would mean rewriting every such call site to name its columns explicitly,
-- a Swift-side change out of this change's scope and ownership.
--
-- A sibling table sidesteps all of it: it starts with zero grants and zero
-- policies of its own, is reachable only through the two SECURITY DEFINER
-- functions below, and requires no change to any existing photos read path.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.photo_suggested_emoji (
    photo_id        UUID PRIMARY KEY REFERENCES public.photos(id) ON DELETE CASCADE,
    -- TEXT[] over a delimited TEXT: these are two independent, order-meaningful
    -- tokens, not a blob to parse. An array needs no delimiter (and no escaping
    -- headache if an emoji's UTF-8 bytes ever collided with one), decodes to
    -- Swift as a plain `[String]`, and Postgres's array overhead for 1-2 short
    -- text elements is a few bytes, not worth trading query/decode simplicity
    -- for. cardinality is bounded by the CHECK below, not by array length limits.
    suggested_emoji TEXT[] NOT NULL,
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT photo_suggested_emoji_count CHECK (cardinality(suggested_emoji) BETWEEN 1 AND 3)
);
-- No row at all is how "classification failed" or "below the confidence floor"
-- is represented, not a NULL array, this table is an optional 1:1 extension of
-- photos, and every existing photo correctly has no row.

ALTER TABLE public.photo_suggested_emoji ENABLE ROW LEVEL SECURITY;
-- No policies, at all, on purpose, same shape as allowed_emails / digest_state /
-- feedback elsewhere in this file: RLS enabled with no matching policy already
-- denies every row to anon/authenticated for every command, and the REVOKE
-- below is defense in depth for exactly the reason this project keeps hitting,
-- Supabase grants ALL on a new table to anon/authenticated at CREATE time, and
-- REVOKE FROM PUBLIC alone does not remove those two roles' own named grants.
REVOKE ALL ON public.photo_suggested_emoji FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------
-- Write path: the capturing user sets suggestions for their OWN photo only.
-- Ownership is checked inside this definer body (photos.user_id = auth.uid())
-- rather than via a table policy, because this value's table carries no
-- policies of its own (see above), this is the same authorization SHAPE as
-- "photos: can update own" (the policy PhotoService.uploadRenditions already
-- writes thumb_path/feed_path through), just enforced in code instead of in a
-- USING/WITH CHECK clause, since the value now lives off of `photos` itself.
-- Passing NULL or an empty array clears any existing suggestion (used if a
-- later, better classification run wants to withdraw a low-confidence guess).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_photo_suggested_emoji(p_photo_id UUID, p_emoji TEXT[])
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN FALSE;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.photos WHERE id = p_photo_id AND user_id = auth.uid()
    ) THEN
        RETURN FALSE;
    END IF;

    IF p_emoji IS NULL OR cardinality(p_emoji) = 0 THEN
        DELETE FROM public.photo_suggested_emoji WHERE photo_id = p_photo_id;
        RETURN TRUE;
    END IF;

    IF cardinality(p_emoji) > 3 THEN
        RAISE EXCEPTION 'at most three suggested emoji' USING ERRCODE = 'P0004';
    END IF;

    IF EXISTS (
        SELECT 1 FROM unnest(p_emoji) e WHERE e IS NULL OR octet_length(e) NOT BETWEEN 1 AND 32
    ) THEN
        RAISE EXCEPTION 'invalid suggested emoji' USING ERRCODE = 'P0004';
    END IF;

    INSERT INTO public.photo_suggested_emoji (photo_id, suggested_emoji, updated_at)
    VALUES (p_photo_id, p_emoji, NOW())
    ON CONFLICT (photo_id) DO UPDATE
        SET suggested_emoji = EXCLUDED.suggested_emoji,
            updated_at      = NOW();

    RETURN TRUE;
END;
$$;

-- anon explicitly revoked, not just PUBLIC, same reasoning as the REVOKE above.
REVOKE ALL ON FUNCTION public.set_photo_suggested_emoji(UUID, TEXT[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_photo_suggested_emoji(UUID, TEXT[]) FROM anon;
GRANT EXECUTE ON FUNCTION public.set_photo_suggested_emoji(UUID, TEXT[]) TO authenticated;

-- ------------------------------------------------------------
-- Read path: the reveal gate. A photo's own owner can always read their own
-- suggestion back (it's their photo; they already know what's in it, no spoiler
-- risk). A fellow roll member only gets it once that photo's develops_at has
-- passed, mirrors "photos: roll members can see" (roll membership, NOT hidden,
-- NOT blocked) plus the one predicate that policy is missing on purpose
-- everywhere else, develops_at <= now(). A third branch, added when this
-- function shipped without it and the feed silently showed no suggestions at
-- all (every feed photo is visible via a follow, not a roll, so the roll
-- branch above never matched): anyone who can see the photo because it was
-- shared as a post. This mirrors "photos: readable when shared to a post"
-- (storage.objects) exactly: EXISTS a post row for this photo, NOT
-- posts.hidden, NOT is_blocked_either_way keyed off the POST's user_id (the
-- sharer, who can be a roll-mate re-sharing someone else's shot onto their own
-- page, not necessarily p.user_id). No develops_at check in this branch,
-- deliberately, for two reasons: the storage policy it mirrors has none
-- either (posting is an act of publishing, not gated on the source photo's
-- reveal timer, "posts: create own" itself never checks develops_at), and a
-- suggestion is strictly less sensitive than the pixels describing it, so
-- gating the emoji tighter than the photo it's attached to would protect
-- nothing: anyone who could construct a post for an undeveloped photo already
-- exposed its bytes through the mirrored storage policy, adding a develops_at
-- check here would just make the emoji lag behind a photo the caller can
-- already open. Batched by an array of photo ids (feed/roll views render many
-- photos at once, one RPC beats N), and a photo id the caller isn't allowed to
-- see (wrong id, undeveloped roll-mate's photo, blocked party, hidden) is
-- silently absent from the result, never an error, so a client can't
-- distinguish "not visible yet" from "no suggestion exists" by error shape,
-- both just produce no row for that id.
--
-- The post-sharing branch also carries public.covered_post_visible(auth.uid(),
-- po.user_id, po.created_at), added 2026-08-14 (see
-- supabase/migrations/2026-08-14_suggested_emoji_covered_posts.sql). This
-- SECURITY DEFINER function bypasses "posts: readable by authenticated" RLS
-- by construction, so it needed to be taught the same covered-post rule that
-- policy enforces, or a caller holding a covered post's photo_id could still
-- read its suggested-emoji array after the post row and photo bytes were
-- hidden. Reuses the existing helper rather than re-deriving the rule, same
-- as the posts/storage policies do. Per-row: a mixed array containing one
-- covered id and one ordinary id returns only the ordinary row, not zero
-- rows and not an error. Cost: one extra STABLE, PK-indexed, short-
-- circuiting boolean call, only inside this branch's EXISTS, only for ids
-- that already matched a post row.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_suggested_emoji(p_photo_ids UUID[])
RETURNS TABLE (photo_id UUID, suggested_emoji TEXT[])
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT s.photo_id, s.suggested_emoji
    FROM public.photo_suggested_emoji s
    JOIN public.photos p ON p.id = s.photo_id
    WHERE s.photo_id = ANY(p_photo_ids)
      AND NOT p.hidden
      AND (
            p.user_id = auth.uid()
            OR (
                p.roll_id IS NOT NULL
                AND public.is_roll_member(p.roll_id)
                AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)
                AND p.develops_at <= now()
              )
            OR EXISTS (
                SELECT 1 FROM public.posts po
                WHERE po.photo_id = p.id
                  AND NOT po.hidden
                  AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
                  AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
              )
          );
$$;

REVOKE ALL ON FUNCTION public.get_suggested_emoji(UUID[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_suggested_emoji(UUID[]) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_suggested_emoji(UUID[]) TO authenticated;

-- ============================================================
-- Widen public.activation_events' event allowlist by exactly two values, so
-- the funnel can explain its biggest leak instead of only measuring it: 9 of
-- 25 accounts never took a photo, and until now nothing was recorded between
-- `first_launch` and `first_shot`, so the data could only ever say "they
-- launched and never shot", conflating abandoning onboarding, denying camera
-- permission, and reaching a working camera and leaving. Those need three
-- different responses.
--
-- New events, in the funnel's narrative order right after first_launch and
-- before first_shot:
--   onboarding_finished  <- reached the end of onboarding
--   camera_authorized    <- camera permission was granted
--
-- Applied separately as
-- supabase/migrations/2026-08-12_activation_events_onboarding_camera.sql.
-- ⚠️ run this BEFORE pushing the Swift client that calls
--    log_activation_event('onboarding_finished') /
--    log_activation_event('camera_authorized').
--
-- No table, index, RLS policy, or RPC signature changes here, only the CHECK
-- constraint's allowed set and activation_funnel()'s known-event list widen.
-- The DROP/ADD below are two clauses of the SAME ALTER TABLE statement (one
-- atomic DDL command, not two separate ones): if the new constraint's
-- validation scan against existing rows ever failed, Postgres rolls the whole
-- statement back and the table keeps its prior constraint, never
-- unconstrained. Every existing row only ever contains the original 8 event
-- values, all of which remain in this list, so that scan is guaranteed to
-- pass.
-- ============================================================
ALTER TABLE public.activation_events
    DROP CONSTRAINT IF EXISTS activation_events_event_check,
    ADD CONSTRAINT activation_events_event_check CHECK (event IN (
        'first_launch', 'onboarding_finished', 'camera_authorized', 'first_shot',
        'roll_created', 'roll_joined', 'invite_sent', 'invite_redeemed',
        'post_shared', 'reveal_watched'
    ));

-- activation_funnel()'s known-event list is hardcoded (not derived from the
-- CHECK constraint or any other source), so it must be widened here too, in
-- the same order, or the two new events would silently never appear in the
-- very report they exist to feed.
CREATE OR REPLACE FUNCTION public.activation_funnel()
RETURNS TABLE (
    event          TEXT,
    distinct_users BIGINT,
    total_users    BIGINT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_total BIGINT;
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;

    SELECT COUNT(*) INTO v_total FROM public.users;

    RETURN QUERY
    SELECT
        ev.event,
        COALESCE(COUNT(DISTINCT ae.user_id), 0)::BIGINT AS distinct_users,
        v_total AS total_users
    FROM unnest(ARRAY[
        'first_launch', 'onboarding_finished', 'camera_authorized', 'first_shot',
        'roll_created', 'roll_joined', 'invite_sent', 'invite_redeemed',
        'post_shared', 'reveal_watched'
    ]) WITH ORDINALITY AS ev(event, ord)
    LEFT JOIN public.activation_events ae ON ae.event = ev.event
    GROUP BY ev.event, ev.ord
    ORDER BY ev.ord;
END;
$$;

-- Grants unchanged, re-stated for safety; CREATE OR REPLACE FUNCTION does not
-- touch existing grants, but re-asserting costs nothing and keeps this
-- section self-contained the same way earlier REPLACE'd functions in this
-- file do. log_activation_event(TEXT) itself is untouched here: same
-- signature, same body, same grants.
REVOKE ALL ON FUNCTION public.activation_funnel() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.activation_funnel() FROM anon;
GRANT EXECUTE ON FUNCTION public.activation_funnel() TO authenticated;

-- No backfill for either new event: unlike first_shot (proved by
-- photos.taken_at), nothing in the existing schema is evidence that
-- onboarding finished or camera permission was granted, same policy as
-- first_launch and invite_sent above, so both start empty and are populated
-- only by the client going forward.

-- ============================================================
-- App version gate (single-row config table). Applied separately as
-- supabase/migrations/2026-08-13_app_release_gate.sql; read that file's
-- header comment for the full danger explanation, the arm/disarm sequence,
-- and how this was verified. Summary only, here:
--
-- ⚠️ minimum_version must NEVER exceed a build that is already APPROVED AND
-- RELEASED on the App Store, never one merely submitted. Raising it above a
-- build nobody has yet is an install-bricking mistake with no in-app
-- recovery, not a bug to file. Sequence: ship → wait until it's actually
-- live → only then raise minimum_version.
--
-- Seeded INERT ('0.0.0' / '0.0.0') so a fresh run of this file does nothing
-- until the owner deliberately arms it. ON CONFLICT DO NOTHING so re-running
-- this file never stomps a value the owner has since raised in production.
-- Single-row-ness is structural (id BOOLEAN PK CHECK (id)), same trick as
-- redeem_invite_rate / invite_request_rate above.
--
-- RLS: SELECT open to anon AND authenticated (has to be readable pre-sign-in,
-- so a hard-blocked client never reaches the auth screen). No write policy of
-- any kind, and the REVOKE below is the part that matters, not the absence
-- of a write policy: Supabase's default privileges grant INSERT/UPDATE/
-- DELETE (and TRUNCATE) to anon/authenticated on every new public table at
-- CREATE time, and a bare GRANT SELECT does not remove them. Verified in
-- Docker against the actual grant catalog (information_schema.
-- role_table_grants), not just against RLS: after REVOKE ALL + GRANT SELECT,
-- anon/authenticated show SELECT only, and INSERT/UPDATE/DELETE/TRUNCATE all
-- fail with "permission denied for table", at the grant layer, before RLS is
-- even evaluated.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.app_release_gate (
    id               BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),  -- single-row table
    minimum_version  TEXT NOT NULL DEFAULT '0.0.0',   -- below this: hard block
    latest_version   TEXT NOT NULL DEFAULT '0.0.0',   -- below this: dismissible nudge
    message          TEXT,                             -- optional custom line, NULL uses the app's default copy
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
INSERT INTO public.app_release_gate (id, minimum_version, latest_version)
VALUES (TRUE, '0.0.0', '0.0.0')
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.app_release_gate ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "app_release_gate: readable by anyone" ON public.app_release_gate;
CREATE POLICY "app_release_gate: readable by anyone"
    ON public.app_release_gate FOR SELECT
    TO anon, authenticated
    USING (true);

REVOKE ALL ON public.app_release_gate FROM anon, authenticated, PUBLIC;
GRANT SELECT ON public.app_release_gate TO anon, authenticated;

-- Keeps updated_at honest on every UPDATE (owner arming/disarming the gate),
-- without relying on a manual SET updated_at = NOW() being remembered.
CREATE OR REPLACE FUNCTION public.app_release_gate_touch_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    NEW.updated_at := NOW();
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.app_release_gate_touch_updated_at() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS app_release_gate_touch_updated_at ON public.app_release_gate;
CREATE TRIGGER app_release_gate_touch_updated_at
    BEFORE UPDATE ON public.app_release_gate
    FOR EACH ROW EXECUTE FUNCTION public.app_release_gate_touch_updated_at();

-- ============================================================
-- Cron jobs. NOTE: every job this project runs (flim-social-push,
-- flim-develop-push, flim-daily-digest, flim-storage-sweep,
-- flim-cron-cleanup, flim-mark-developed) has so far lived ONLY in its
-- dated migration file, never mirrored here, so a fresh environment built
-- from this file alone has none of them scheduled. This entry is the
-- first cron job tracked in the bootstrap file; the others were not
-- backfilled as part of this change; see supabase/migrations/*cron* for
-- their definitions if a fresh environment ever needs all of them.
--
-- flim-net-response-vacuum: recurring VACUUM for net._http_response
-- (pg_net's response log table), applied separately as
-- supabase/migrations/2026-09-05_pg_net_vacuum_cron.sql. That file's
-- header carries the full reasoning (why weekly, why FULL is safe from
-- cron, why the lock is acceptable, why Sunday 09:00 UTC). Idempotent:
-- cron.schedule by name updates an existing job in place (same jobid), so
-- it is never unscheduled (it used to be unscheduled first; audit 1.6.1, B-1).
-- ============================================================
SELECT cron.schedule(
    'flim-net-response-vacuum',
    '0 9 * * 0',
    $job$VACUUM (FULL, ANALYZE) net._http_response$job$
);

-- Folded in from supabase/migrations/2026-09-08_capture_analysis.sql (applied 2026-09-08).
-- Capture-time analysis, stored once so nothing downstream re-runs Vision on downloaded
-- thumbnails. Three columns on photos, written by the shooter's phone in the same insert that
-- already carries burst_group and sharpness (BurstDetector):
--
--   quality  the same 0..1 aesthetics-plus-faces score ChapterCuration used to compute per view,
--            per device, from a re-downloaded thumb. Now computed exactly once, at capture.
--   phash    a 64-bit difference hash of the graded frame. Two frames whose hashes differ in few
--            bits are near-duplicates; curation's diversity rule reads this instead of comparing
--            Vision feature prints it had to regenerate every time.
--   is_miss  the phone's verdict that the frame is a dead one: a lens-covered black frame or an
--            unrecoverable blur. Conservative on purpose. Hidden from chapter covers and from the
--            reveal's playback, still present in grids so nothing silently disappears.
--
-- All three are NULL/false for every photo taken before this shipped; every reader falls back to
-- what it did before when they are missing.

ALTER TABLE public.photos
    ADD COLUMN IF NOT EXISTS quality REAL NULL,
    ADD COLUMN IF NOT EXISTS phash   BIGINT NULL,
    ADD COLUMN IF NOT EXISTS is_miss BOOLEAN NOT NULL DEFAULT false;

ALTER TABLE public.photos
    DROP CONSTRAINT IF EXISTS photos_quality_range,
    ADD CONSTRAINT photos_quality_range CHECK (quality IS NULL OR (quality >= 0 AND quality <= 1));

COMMENT ON COLUMN public.photos.quality IS 'Capture-time 0..1 aesthetics score (Vision aesthetics + face bonus), same formula ChapterCuration used per view; NULL before 2026-09-08.';
COMMENT ON COLUMN public.photos.phash   IS 'Capture-time 64-bit difference hash of the graded frame, signed bigint holding the raw bits; NULL before 2026-09-08.';
COMMENT ON COLUMN public.photos.is_miss IS 'Capture-time dead-frame verdict (black or unrecoverably blurred). Hidden from chapter covers and reveal playback.';

-- Chapter covers: best-scored posted photo of the month first, never a miss. Months from before
-- the score existed keep the old newest-first rule because every quality there is NULL.
CREATE OR REPLACE FUNCTION public.profile_chapters(p_profile_id UUID)
RETURNS TABLE (
    month_start   DATE,
    shot_count    INTEGER,
    roll_count    INTEGER,
    cover_paths   TEXT[],
    first_shot_at TIMESTAMPTZ,
    last_shot_at  TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH source AS (
        SELECT p.id, po.taken_at, p.roll_id, p.quality, p.is_miss,
               COALESCE(po.thumb_path, po.storage_path) AS display_path
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
    ),
    bucketed AS (
        SELECT
            date_trunc('month', (taken_at - interval '4 hours') AT TIME ZONE 'utc')::date AS bucket_month,
            taken_at, roll_id, display_path, quality, is_miss
        FROM source
    ),
    ranked_covers AS (
        SELECT bucket_month, display_path,
               row_number() OVER (
                   PARTITION BY bucket_month
                   ORDER BY quality DESC NULLS LAST, taken_at DESC
               ) AS rn
        FROM bucketed
        WHERE NOT is_miss
    )
    SELECT
        b.bucket_month,
        count(*)::integer,
        count(DISTINCT b.roll_id) FILTER (WHERE b.roll_id IS NOT NULL)::integer,
        COALESCE(
            (SELECT array_agg(rc.display_path ORDER BY rc.rn)
             FROM ranked_covers rc
             WHERE rc.bucket_month = b.bucket_month AND rc.rn <= 4),
            ARRAY[]::text[]
        ),
        min(b.taken_at),
        max(b.taken_at)
    FROM bucketed b
    GROUP BY b.bucket_month
    ORDER BY b.bucket_month DESC;
$$;

REVOKE ALL ON FUNCTION public.profile_chapters(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.profile_chapters(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.profile_chapters(UUID) TO authenticated;

-- chapter_photos carries the stored analysis so curation can run without a single download.
-- Return type changes, so DROP then CREATE (CREATE OR REPLACE cannot alter RETURNS TABLE).
DROP FUNCTION IF EXISTS public.chapter_photos(UUID, DATE);

CREATE FUNCTION public.chapter_photos(p_profile_id UUID, p_month_start DATE)
RETURNS TABLE (
    id           UUID,
    taken_at     TIMESTAMPTZ,
    thumb_path   TEXT,
    feed_path    TEXT,
    storage_path TEXT,
    roll_id      UUID,
    roll_name    TEXT,
    post_id      UUID,
    quality      REAL,
    phash        BIGINT,
    sharpness    REAL,
    is_miss      BOOLEAN
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH source AS (
        SELECT p.id, po.taken_at, po.thumb_path, po.feed_path, po.storage_path, p.roll_id,
               po.id AS post_id, p.quality, p.phash, p.sharpness, p.is_miss
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
    )
    SELECT s.id, s.taken_at, s.thumb_path, s.feed_path, s.storage_path, s.roll_id, r.name, s.post_id,
           s.quality, s.phash, s.sharpness, s.is_miss
    FROM source s
    LEFT JOIN public.rolls r ON r.id = s.roll_id
    WHERE date_trunc('month', (s.taken_at - interval '4 hours') AT TIME ZONE 'utc')::date = p_month_start
    ORDER BY s.taken_at ASC
    LIMIT 1000;
$$;

REVOKE ALL ON FUNCTION public.chapter_photos(UUID, DATE) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.chapter_photos(UUID, DATE) FROM anon;
GRANT EXECUTE ON FUNCTION public.chapter_photos(UUID, DATE) TO authenticated;

-- Folded in from supabase/migrations/2026-09-08_invite_preview.sql (applied 2026-09-08).
-- invite_preview: who a personal invite code belongs to, so the sign-in screen can say "@maya
-- invited you" the moment six characters are typed (or arrive by link), before any email is sent.
--
-- Deliberately narrow. It answers only for a code that redeem_invite would currently accept (the
-- owner has uses left, or is unlimited), and it says nothing at all otherwise: an exhausted code
-- and a code that never existed look identical here, exactly as they do in redeem_invite, so
-- this adds no way to tell real codes from guesses that the redeem path did not already allow.
-- It shares redeem_invite's global rate gate (redeem_invite_rate, 30 an hour across everyone),
-- so probing through this function is bounded the same way probing through that one is.
--
-- Returns the inviter's id, username and display name: the id is what the new account follows
-- once it exists, the names are what the screen shows.
DROP FUNCTION IF EXISTS public.invite_preview(TEXT);
CREATE OR REPLACE FUNCTION public.invite_preview(p_code TEXT)
RETURNS TABLE (inviter_id UUID, username TEXT, display_name TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_code     TEXT := UPPER(TRIM(p_code));
    v_window   TIMESTAMPTZ;
    v_attempts INT;
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;

    SELECT window_start, attempts INTO v_window, v_attempts
    FROM public.redeem_invite_rate
    WHERE id = TRUE
    FOR UPDATE;
    IF v_window < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.redeem_invite_rate SET window_start = NOW(), attempts = 1 WHERE id = TRUE;
    ELSIF v_attempts >= 30 THEN
        RAISE EXCEPTION 'rate_limited' USING ERRCODE = 'P0003';
    ELSE
        UPDATE public.redeem_invite_rate SET attempts = attempts + 1 WHERE id = TRUE;
    END IF;

    RETURN QUERY
    SELECT u.id, u.username, u.display_name
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    LIMIT 1;
END;
$$;

REVOKE ALL ON FUNCTION public.invite_preview(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_preview(TEXT) TO anon, authenticated;

-- Folded in from supabase/migrations/2026-09-08_founding_100_people_only.sql (applied 2026-09-08).
-- Founding 100 counts people, not the App Review account. The review login (hidden_from_discovery)
-- held ordinal 20 and the badge with it; it keeps the ordinal (immutable by trigger, and the
-- edge number is not a rank) but no longer earns founding_100, and the seat it took goes to the
-- 101st ordinal. The predicate inside _ratchet_badges changes; nothing else in the ratchet does.
-- The function body below is the production definition of 2026-09-08 with that one WHERE
-- clause replaced.

CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id
      -- 2026-09-08: the hundred are the first hundred PEOPLE. An account hidden from
      -- discovery (the App Review login) keeps its ordinal, the ordinal stays immutable,
      -- but it neither earns this nor takes a seat: the rank counted here skips it, so
      -- the 101st ordinal is the 100th founder when one hidden account sits before it.
      AND NOT u.hidden_from_discovery
      -- 2026-09-29 (review_account_takes_no_seat): no number, no badge. Added to this historical
      -- copy as well because this fold's re-ratchet loop below runs on every re-run of this file.
      AND u.signup_ordinal IS NOT NULL
      AND (SELECT count(*) FROM public.users x
           WHERE NOT x.hidden_from_discovery AND x.signup_ordinal <= u.signup_ordinal) <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) ,
    -- see five_more_badges.sql's header for the full reasoning.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. See five_more_badges.sql's own comment for the full
    -- >= vs = reasoning and the shared-earned_at behaviour.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row -- NEW. See PART 1's matching block for the full comment.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house -- NEW. Identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron -- NEW. Identical lineage join to brought_someone above, rn = 5
    -- over this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls you shot into before they developed.
    -- REWRITTEN (2026-08-18_cover_to_cover_ten_rolls.sql). It used to mean
    -- "every developed roll you were ever a member of contains a photo of
    -- yours", which had the floor at ONE roll and turned out to be trivial:
    -- of its first five holders, three earned it by joining a single roll
    -- and shooting into it. It was also unearnable forever after one miss,
    -- because the missed roll counts against you permanently -- easy for a
    -- brand-new account and impossible for an engaged one, which is exactly
    -- backwards. Cumulative counting fixes both: it always progresses, one
    -- skipped roll never poisons it, and ten is real work.
    -- Same rank-the-nth shape as every other threshold badge here, so a
    -- later eleventh roll can never displace the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one -- NEW. See PART 1's matching block for what "developed but
    -- never shared" means here and why develops_at (not is_developed) is
    -- the condition.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular -- NEW. Seven distinct app_open days. Not retroactive; see
    -- this file's header.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting.
    -- Was pure tenure: "now() >= created_at + 1 year", nothing else. That made
    -- it the only badge in the catalogue reachable by doing nothing, which is
    -- survivable at silver and wrong at gold -- and 14 of 48 accounts have never
    -- shot a single frame, so the first cohort to reach a passive gold badge
    -- would have been mostly dormant accounts collecting a medal for existing.
    --
    -- Now it needs a frame taken ON OR AFTER the first anniversary. Monotonic
    -- like everything else here: once true it stays true, and it is never
    -- blocked -- miss your anniversary week and any later frame still earns it,
    -- unlike a "shot during month twelve" window which would shut forever.
    -- earned_at is that qualifying frame, the honest instant both halves became
    -- true, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door -- NEW. Same lineage join as patron/brought_someone, rn = 10.
    -- Ten is chosen off real numbers, not a round figure: the top inviter in
    -- production has 24 joined invitees and the next has 9, so ten is held by
    -- exactly one account today with a second one invite away. Twenty would
    -- have sat empty for years.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in -- NEW. Reacted to SOMEBODY ELSE'S photo. The mirror of
    -- well_met, which fires when someone reacts to yours: one rewards being
    -- seen, this one rewards looking.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame -- NEW. Somebody tagged you in a photo. Nothing you can do to
    -- cause it, which is the point: it marks being part of someone's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter -- NEW. You tagged someone else in one of your own posts.
    -- Self-tags excluded, or this would fire for anyone who tapped their own
    -- face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it -- NEW. Wrote a caption. Reads posts.caption, NOT photos.caption:
    -- both columns exist, but a caption is typed when a frame is posted, so
    -- photos.caption holds 0 rows in production against posts.caption's 47.
    -- Written against photos first, which made the badge unearnable by anyone
    -- -- caught because the backfill granted it to nobody at all.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames -- NEW. The tenth frame ever shot, ranked so earned_at pins to
    -- that frame and a later eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN people follow you.
    -- Shipped as "somebody followed you", which the backfill granted to all 48
    -- accounts: every account HAS a follower by construction, because
    -- 2026-08-14_auto_follow_owner_backfill.sql wires one up at signup. A badge
    -- every account holds on arrival is a side effect wearing a pill, and it
    -- dilutes the bronze rung it sits on.
    -- Five was tried first and was still too generous, landing on 35 of 48.
    -- Measured across candidate thresholds -- 5:35, 8:24, 10:22, 12:20, 15:14 --
    -- ten is where the curve flattens, and the last round number before the
    -- badge starts excluding people who genuinely have an audience.
    -- Ranked rather than counted so earned_at pins to the tenth follow and an
    -- eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked_follows AS (
        SELECT f.created_at,
               ROW_NUMBER() OVER (ORDER BY f.created_at ASC, f.follower_id ASC) AS rn
        FROM public.follows f
        WHERE f.following_id = p_user_id
    )
    SELECT p_user_id, 'good_company', created_at
    FROM ranked_follows
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST.
    -- Was ten, which the catalogue outgrew: adding seven badges in one day took
    -- its holders from 3 to 9 without anyone doing anything, because a fixed
    -- count gets easier every time the catalogue grows. Twenty is 80% of the 25
    -- a normal account can actually obtain (the other four are hand-granted or
    -- the closed founding window), so it reads as "you have nearly everything"
    -- rather than "you have a third of it".
    -- Still must run after every predicate above in this same pass: it is the
    -- only one that reads the ledger it writes to. WHERE badge_id <> 'full_set'
    -- is the explicit cannot-count-itself guarantee.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id AND eb.badge_id <> 'full_set'
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$function$
;

-- Take the badge back from any hidden account that holds it. The ratchet only ever inserts, so
-- this is the one place it is removed.
DELETE FROM public.earned_badges eb
USING public.users u
WHERE u.id = eb.user_id AND u.hidden_from_discovery AND eb.badge_id = 'founding_100';

-- Re-run the ratchet for every account so the 101st ordinal, if there is one, picks the badge up.
DO $do$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT id FROM public.users LOOP
        PERFORM public._ratchet_badges(r.id);
    END LOOP;
END
$do$;

-- Folded in from supabase/migrations/2026-09-08_invite_campaigns.sql (applied 2026-09-08).
-- Cohort invite codes: a code that is not any one member's personal code, valid for a window,
-- attributed to a member as the inviter, and never drawing on that member's own invite quota.
-- Built for the owner's 2026-09-10 cohort: everyone who joins on that one day with SEPT10 is
-- recorded as invited by the owner (the same allowed_emails note the personal path writes, so
-- every reader of that note, the earnback trigger included, sees the owner), follows the owner
-- one way through the first-run flow, and the code is dead the next morning.
CREATE TABLE IF NOT EXISTS public.invite_campaigns (
    code        TEXT PRIMARY KEY CHECK (code ~ '^[A-Z0-9]{6}$'),
    inviter_id  UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    valid_from  TIMESTAMPTZ NOT NULL,
    valid_until TIMESTAMPTZ NOT NULL,
    max_uses    INT NULL,
    uses        INT NOT NULL DEFAULT 0,
    note        TEXT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CHECK (valid_until > valid_from)
);
ALTER TABLE public.invite_campaigns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.invite_campaigns FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE public.invite_campaigns IS 'Time-boxed cohort invite codes, read only by redeem_invite and invite_preview (SECURITY DEFINER). No client access.';

-- redeem_invite: a personal code first, exactly as before; failing that, a live campaign code.
CREATE OR REPLACE FUNCTION public.redeem_invite(p_code TEXT, p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_email      TEXT := LOWER(TRIM(p_email));
    v_code       TEXT := UPPER(TRIM(p_code));
    v_inviter    UUID;
    v_remaining  INT;
    v_did_insert BOOLEAN;
    v_window     TIMESTAMPTZ;
    v_attempts   INT;
    v_campaign   public.invite_campaigns%ROWTYPE;
BEGIN
    SELECT window_start, attempts INTO v_window, v_attempts
    FROM public.redeem_invite_rate
    WHERE id = TRUE
    FOR UPDATE;
    IF v_window < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.redeem_invite_rate SET window_start = NOW(), attempts = 1 WHERE id = TRUE;
    ELSIF v_attempts >= 30 THEN
        RAISE EXCEPTION 'rate_limited' USING ERRCODE = 'P0003';
    ELSE
        UPDATE public.redeem_invite_rate SET attempts = attempts + 1 WHERE id = TRUE;
    END IF;

    SELECT id, invite_uses_remaining INTO v_inviter, v_remaining
    FROM public.users
    WHERE invite_code = v_code
    FOR UPDATE;

    IF v_inviter IS NULL THEN
        -- Not a personal code. A campaign code that is live right now admits the email and is
        -- attributed to its inviter; it never touches that inviter's own remaining uses.
        SELECT * INTO v_campaign
        FROM public.invite_campaigns c
        WHERE c.code = v_code
          AND NOW() >= c.valid_from AND NOW() < c.valid_until
          AND (c.max_uses IS NULL OR c.uses < c.max_uses)
        FOR UPDATE;
        IF v_campaign.code IS NULL THEN
            RETURN FALSE;
        END IF;
        v_did_insert := FALSE;
        INSERT INTO public.allowed_emails (email, note)
        VALUES (v_email, 'invited_by:' || v_campaign.inviter_id::text)
        ON CONFLICT (email) DO NOTHING
        RETURNING TRUE INTO v_did_insert;
        IF v_did_insert IS TRUE THEN
            UPDATE public.invite_campaigns SET uses = uses + 1 WHERE code = v_campaign.code;
        END IF;
        RETURN TRUE;
    END IF;

    IF v_remaining IS NOT NULL AND v_remaining <= 0 THEN
        IF EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email) THEN
            RETURN TRUE;
        ELSE
            RETURN FALSE;
        END IF;
    END IF;

    v_did_insert := FALSE;
    INSERT INTO public.allowed_emails (email, note)
    VALUES (v_email, 'invited_by:' || v_inviter::text)
    ON CONFLICT (email) DO NOTHING
    RETURNING TRUE INTO v_did_insert;
    IF v_did_insert IS TRUE AND v_remaining IS NOT NULL THEN
        UPDATE public.users SET invite_uses_remaining = invite_uses_remaining - 1 WHERE id = v_inviter;
    END IF;
    RETURN TRUE;
END;
$$;

-- invite_preview learns the same second branch, so the sign-in screen names the campaign's
-- inviter exactly as it names a personal code's.
DROP FUNCTION IF EXISTS public.invite_preview(TEXT);
CREATE OR REPLACE FUNCTION public.invite_preview(p_code TEXT)
RETURNS TABLE (inviter_id UUID, username TEXT, display_name TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_code     TEXT := UPPER(TRIM(p_code));
    v_window   TIMESTAMPTZ;
    v_attempts INT;
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;

    SELECT window_start, attempts INTO v_window, v_attempts
    FROM public.redeem_invite_rate
    WHERE id = TRUE
    FOR UPDATE;
    IF v_window < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.redeem_invite_rate SET window_start = NOW(), attempts = 1 WHERE id = TRUE;
    ELSIF v_attempts >= 30 THEN
        RAISE EXCEPTION 'rate_limited' USING ERRCODE = 'P0003';
    ELSE
        UPDATE public.redeem_invite_rate SET attempts = attempts + 1 WHERE id = TRUE;
    END IF;

    RETURN QUERY
    SELECT u.id, u.username, u.display_name
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    UNION ALL
    SELECT u.id, u.username, u.display_name
    FROM public.invite_campaigns c
    JOIN public.users u ON u.id = c.inviter_id
    WHERE c.code = v_code
      AND NOW() >= c.valid_from AND NOW() < c.valid_until
      AND (c.max_uses IS NULL OR c.uses < c.max_uses)
    LIMIT 1;
END;
$$;

-- The 2026-09-10 cohort, owner's account, the whole of that day in New York.
-- Data, not schema: only meaningful where the owner's account exists (production). A fresh
-- build (scripts/schema_bootstrap.sh) has no users, so this inserts nothing there.
INSERT INTO public.invite_campaigns (code, inviter_id, valid_from, valid_until, max_uses, note)
SELECT 'SEPT10', u.id,
        timestamptz '2026-09-10 00:00 America/New_York', timestamptz '2026-09-11 00:00 America/New_York',
        NULL, 'One-day cohort code, 2026-09-10, attributed to the owner'
FROM public.users u WHERE u.id = 'f43287d4-f239-415b-af45-650bbee62e83'
ON CONFLICT (code) DO NOTHING;

-- Folded in from supabase/migrations/2026-09-09_trust_batch.sql (applied 2026-09-09).
-- Trust batch, 2026-09-09 (from docs/REPOSITORY_AUDIT_2026-09-09.md items 4, 6 and the
-- deployment-verification item). Four changes, each closing a path the app never offered but the
-- database allowed.

-- 1. Invite-only, enforced where accounts are made. The app checks the allowlist before it
--    asks Auth for a code; nothing on the server did, so a direct call to Auth with the public
--    key could create an account for any email. This trigger is the server's own gate: an auth
--    user may only be created for an allowlisted email, or the App Review login. Existing
--    accounts are untouched (insert only). The app's own pre-check still runs first, so a real
--    person still sees the friendly "you need an invite" rather than a database error.
CREATE OR REPLACE FUNCTION public.gate_new_auth_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.email IS NULL THEN
        RAISE EXCEPTION 'not_invited' USING ERRCODE = 'P0005';
    END IF;
    IF LOWER(TRIM(NEW.email)) = 'review@flim-app.com' THEN
        RETURN NEW;
    END IF;
    IF NOT public.is_email_allowed(NEW.email) THEN
        RAISE EXCEPTION 'not_invited' USING ERRCODE = 'P0005';
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS gate_new_auth_user_trigger ON auth.users;
CREATE TRIGGER gate_new_auth_user_trigger
    BEFORE INSERT ON auth.users
    FOR EACH ROW EXECUTE FUNCTION public.gate_new_auth_user();

-- 2. Discussion inherits the post's visibility. Comments, reactions, tags and comment likes were
--    readable to anyone the author had not blocked, whether or not the post itself could be
--    read (hidden, or covered). Requiring the parent row to be visible runs the posts policy
--    inside the subquery, so every rule that hides a post hides its discussion with it.
DROP POLICY IF EXISTS "post_comments: readable" ON public.post_comments;
CREATE POLICY "post_comments: readable"
    ON public.post_comments FOR SELECT
    USING (
        NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_comments.post_id)
    );
DROP POLICY IF EXISTS "post_reactions: readable" ON public.post_reactions;
CREATE POLICY "post_reactions: readable"
    ON public.post_reactions FOR SELECT
    USING (
        NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_reactions.post_id)
    );
DROP POLICY IF EXISTS "post_tags: readable" ON public.post_tags;
CREATE POLICY "post_tags: readable"
    ON public.post_tags FOR SELECT
    USING (
        NOT public.is_blocked_either_way(auth.uid(), tagged_user_id)
        AND EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_tags.post_id)
    );
DROP POLICY IF EXISTS "comment_likes: readable" ON public.comment_likes;
CREATE POLICY "comment_likes: readable"
    ON public.comment_likes FOR SELECT
    USING (
        NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND EXISTS (SELECT 1 FROM public.post_comments c WHERE c.id = comment_likes.comment_id)
    );

-- 3. Joining a roll goes through join_roll. The INSERT policy let any member add themselves to
--    any roll whose id they knew, past the developed-roll refusal and the cap, both of which live
--    only in the function. Now the only direct insert allowed is a creator joining their own
--    roll; everyone else arrives through join_roll, which is SECURITY DEFINER and not subject to
--    this policy. The function also locks the roll row so two simultaneous joins cannot both
--    count 49 and both insert.
DROP POLICY IF EXISTS "roll_members: can join" ON public.roll_members;
DROP POLICY IF EXISTS "roll_members: creator joins own roll" ON public.roll_members;
CREATE POLICY "roll_members: creator joins own roll"
    ON public.roll_members FOR INSERT
    WITH CHECK (
        user_id = auth.uid()
        AND EXISTS (SELECT 1 FROM public.rolls r WHERE r.id = roll_members.roll_id AND r.created_by = auth.uid())
    );

CREATE OR REPLACE FUNCTION public.join_roll(p_code TEXT)
RETURNS public.rolls
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    r public.rolls;
    member_count INT;
    already_member BOOLEAN;
BEGIN
    -- FOR UPDATE: the cap below is counted under this lock, so joins to one roll serialise.
    SELECT * INTO r FROM public.rolls WHERE invite_code = UPPER(p_code) LIMIT 1 FOR UPDATE;
    IF r.id IS NULL THEN
        RAISE EXCEPTION 'roll_not_found' USING ERRCODE = 'P0002';
    END IF;
    SELECT EXISTS (
        SELECT 1 FROM public.roll_members WHERE roll_id = r.id AND user_id = auth.uid()
    ) INTO already_member;
    IF NOT already_member AND public.is_roll_developed(r.id) THEN
        RAISE EXCEPTION 'roll_developed' USING ERRCODE = 'P0004';
    END IF;
    IF NOT already_member THEN
        SELECT COUNT(*) INTO member_count FROM public.roll_members WHERE roll_id = r.id;
        IF member_count >= 50 THEN
            RAISE EXCEPTION 'roll_full' USING ERRCODE = 'P0001';
        END IF;
        INSERT INTO public.roll_members (roll_id, user_id)
        VALUES (r.id, auth.uid())
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN r;
END;
$$;

-- Folded in from supabase/migrations/2026-09-09_invite_rate_layers.sql (applied 2026-09-09).
-- Invite rate limits in layers, for the 2026-09-10 cohort and every day after it. One global
-- counter of 30 an hour, shared by invite_preview and redeem_invite, was a launch throttle: thirty
-- people typing a code in the same hour would lock the door for everyone. Now:
--
--   per key      an email may redeem 10 times an hour; a code may be previewed 40 times an hour
--                (six keystrokes' worth of previews per person is one, so 40 is dozens of people)
--   global       300 an hour across everyone, the ceiling a probe still meets
--
-- Same shape as before (a window row, bumped under lock), keyed rather than singular.
CREATE TABLE IF NOT EXISTS public.invite_rate_keys (
    key          TEXT PRIMARY KEY,
    window_start TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    attempts     INT NOT NULL DEFAULT 0
);
ALTER TABLE public.invite_rate_keys ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.invite_rate_keys FROM PUBLIC, anon, authenticated;

-- Bumps one key's hourly counter; raises rate_limited past p_limit. SECURITY DEFINER, called only
-- from the two functions below.
CREATE OR REPLACE FUNCTION public.bump_invite_rate(p_key TEXT, p_limit INT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_window   TIMESTAMPTZ;
    v_attempts INT;
BEGIN
    INSERT INTO public.invite_rate_keys (key) VALUES (p_key) ON CONFLICT (key) DO NOTHING;
    SELECT window_start, attempts INTO v_window, v_attempts
    FROM public.invite_rate_keys WHERE key = p_key FOR UPDATE;
    IF v_window < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.invite_rate_keys SET window_start = NOW(), attempts = 1 WHERE key = p_key;
    ELSIF v_attempts >= p_limit THEN
        RAISE EXCEPTION 'rate_limited' USING ERRCODE = 'P0003';
    ELSE
        UPDATE public.invite_rate_keys SET attempts = attempts + 1 WHERE key = p_key;
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.bump_invite_rate(TEXT, INT) FROM PUBLIC, anon, authenticated;

-- Old rows expire on their own; a weekly sweep keeps the table small.
SELECT cron.schedule('flim-invite-rate-sweep', '30 9 * * 0',
    $$DELETE FROM public.invite_rate_keys WHERE window_start < NOW() - INTERVAL '1 day'$$)
WHERE NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'flim-invite-rate-sweep');

CREATE OR REPLACE FUNCTION public.redeem_invite(p_code TEXT, p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_email      TEXT := LOWER(TRIM(p_email));
    v_code       TEXT := UPPER(TRIM(p_code));
    v_inviter    UUID;
    v_remaining  INT;
    v_did_insert BOOLEAN;
    v_campaign   public.invite_campaigns%ROWTYPE;
BEGIN
    PERFORM public.bump_invite_rate('global', 300);
    PERFORM public.bump_invite_rate('redeem:email:' || v_email, 10);

    SELECT id, invite_uses_remaining INTO v_inviter, v_remaining
    FROM public.users
    WHERE invite_code = v_code
    FOR UPDATE;

    IF v_inviter IS NULL THEN
        SELECT * INTO v_campaign
        FROM public.invite_campaigns c
        WHERE c.code = v_code
          AND NOW() >= c.valid_from AND NOW() < c.valid_until
          AND (c.max_uses IS NULL OR c.uses < c.max_uses)
        FOR UPDATE;
        IF v_campaign.code IS NULL THEN
            RETURN FALSE;
        END IF;
        v_did_insert := FALSE;
        INSERT INTO public.allowed_emails (email, note)
        VALUES (v_email, 'invited_by:' || v_campaign.inviter_id::text)
        ON CONFLICT (email) DO NOTHING
        RETURNING TRUE INTO v_did_insert;
        IF v_did_insert IS TRUE THEN
            UPDATE public.invite_campaigns SET uses = uses + 1 WHERE code = v_campaign.code;
        END IF;
        RETURN TRUE;
    END IF;

    IF v_remaining IS NOT NULL AND v_remaining <= 0 THEN
        IF EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email) THEN
            RETURN TRUE;
        ELSE
            RETURN FALSE;
        END IF;
    END IF;

    v_did_insert := FALSE;
    INSERT INTO public.allowed_emails (email, note)
    VALUES (v_email, 'invited_by:' || v_inviter::text)
    ON CONFLICT (email) DO NOTHING
    RETURNING TRUE INTO v_did_insert;
    IF v_did_insert IS TRUE AND v_remaining IS NOT NULL THEN
        UPDATE public.users SET invite_uses_remaining = invite_uses_remaining - 1 WHERE id = v_inviter;
    END IF;
    RETURN TRUE;
END;
$$;

DROP FUNCTION IF EXISTS public.invite_preview(TEXT);
CREATE OR REPLACE FUNCTION public.invite_preview(p_code TEXT)
RETURNS TABLE (inviter_id UUID, username TEXT, display_name TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_code TEXT := UPPER(TRIM(p_code));
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;
    PERFORM public.bump_invite_rate('global', 300);
    PERFORM public.bump_invite_rate('preview:code:' || v_code, 40);

    RETURN QUERY
    SELECT u.id, u.username, u.display_name
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    UNION ALL
    SELECT u.id, u.username, u.display_name
    FROM public.invite_campaigns c
    JOIN public.users u ON u.id = c.inviter_id
    WHERE c.code = v_code
      AND NOW() >= c.valid_from AND NOW() < c.valid_until
      AND (c.max_uses IS NULL OR c.uses < c.max_uses)
    LIMIT 1;
END;
$$;

-- Folded in from supabase/migrations/2026-09-09_push_run_locks.sql (applied 2026-09-09).
-- One run of each push sender at a time. The senders poll unsent rows, send, then mark them
-- sent; with pg_cron firing every two minutes and a run occasionally taking longer, two runs
-- could read the same unsent rows and both send. A short lease, taken at the start of a run and
-- released at the end (or expired by the clock if the run dies), makes overlap impossible.
CREATE TABLE IF NOT EXISTS public.push_run_locks (
    name         TEXT PRIMARY KEY,
    locked_until TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
ALTER TABLE public.push_run_locks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.push_run_locks FROM PUBLIC, anon, authenticated;

-- TRUE when the lease was taken; FALSE when another run holds it. Service role only.
DROP FUNCTION IF EXISTS public.acquire_push_lock(TEXT, INT);
CREATE OR REPLACE FUNCTION public.acquire_push_lock(p_name TEXT, p_seconds INT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_taken BOOLEAN := FALSE;
BEGIN
    INSERT INTO public.push_run_locks (name, locked_until) VALUES (p_name, NOW() - INTERVAL '1 second')
    ON CONFLICT (name) DO NOTHING;
    UPDATE public.push_run_locks
    SET locked_until = NOW() + make_interval(secs => p_seconds)
    WHERE name = p_name AND locked_until < NOW()
    RETURNING TRUE INTO v_taken;
    RETURN COALESCE(v_taken, FALSE);
END;
$$;
DROP FUNCTION IF EXISTS public.release_push_lock(TEXT);
DROP FUNCTION IF EXISTS public.release_push_lock(TEXT, UUID);
CREATE OR REPLACE FUNCTION public.release_push_lock(p_name TEXT)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    UPDATE public.push_run_locks SET locked_until = NOW() - INTERVAL '1 second' WHERE name = p_name;
$$;
REVOKE ALL ON FUNCTION public.acquire_push_lock(TEXT, INT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.release_push_lock(TEXT) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2026-09-09: accent colour on the account (supabase/migrations/2026-09-09_accent_color.sql)
-- ---------------------------------------------------------------------------
-- The accent colour a person picks at sign-up (and in Settings) only ever lived in UserDefaults,
-- so a reinstall or a new phone sent it back to amber. It is theirs, so it belongs on their row.
-- Nobody else reads it: it is not in the profiles view and there is no SELECT grant for other
-- rows. get_own_profile returns the whole row, so the app sees it without a signature change.
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS accent_color TEXT;
ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_accent_color_known;
ALTER TABLE public.users ADD CONSTRAINT users_accent_color_known
    CHECK (accent_color IS NULL OR accent_color IN ('amber', 'rose', 'violet', 'teal', 'lime', 'sky'));
-- Column-scoped, like the other own-row edits (the row policy "users: own row" still applies).
GRANT UPDATE (accent_color) ON public.users TO authenticated;

-- Folded in from supabase/migrations/2026-09-09_sept11_cohort.sql (applied 2026-09-09).
-- The owner's one-day cohort moved from 2026-09-10 to 2026-09-11 (asked 2026-09-09, before the
-- SEPT10 window opened and with zero uses). The code is the primary key, so the row is replaced.
-- Idempotent: a second run finds no SEPT10 row and inserts nothing.
WITH gone AS (
    DELETE FROM public.invite_campaigns WHERE code = 'SEPT10' AND uses = 0 RETURNING inviter_id
)
INSERT INTO public.invite_campaigns (code, inviter_id, valid_from, valid_until, max_uses, note)
SELECT 'SEPT11', inviter_id,
       timestamptz '2026-09-11 00:00 America/New_York', timestamptz '2026-09-12 00:00 America/New_York',
       NULL, 'One-day cohort code, 2026-09-11, attributed to the owner (moved from 2026-09-10)'
FROM gone
ON CONFLICT (code) DO NOTHING;

-- Folded in from supabase/migrations/2026-09-10_invite_tree.sql (applied 2026-09-10).
-- FLIM is invite only, so the invite tree IS the social graph, and until now the app could not
-- read it: who invited whom lives in allowed_emails.note ('invited_by:<uuid>'), keyed by email,
-- and email is never readable from the client. This returns only user ids, for the caller only.
--
-- relation:
--   inviter          the one account whose code admitted the caller
--   sibling          other accounts admitted by that same inviter
--   invited          accounts the caller's own code admitted
--   inviter_follows  accounts the inviter follows (the best proxy for "your circle" on day one)
-- The Find friends screen ranks these right after roll mates. Hidden accounts are filtered on the
-- client like every other suggestion (hidden_from_discovery), and blocked ones too.
CREATE OR REPLACE FUNCTION public.invite_tree()
RETURNS TABLE (user_id UUID, relation TEXT)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH me AS (
    SELECT id, LOWER(email) AS email FROM public.users WHERE id = auth.uid()
),
my_inviter AS (
    SELECT u.id
    FROM me
    JOIN public.allowed_emails a ON a.email = me.email
    JOIN public.users u ON a.note = 'invited_by:' || u.id::text
    WHERE u.id <> me.id
)
SELECT id, 'inviter' FROM my_inviter
UNION ALL
SELECT u.id, 'sibling'
FROM my_inviter i
JOIN public.allowed_emails a ON a.note = 'invited_by:' || i.id::text
JOIN public.users u ON LOWER(u.email) = a.email
WHERE u.id <> auth.uid()
UNION ALL
SELECT u.id, 'invited'
FROM public.allowed_emails a
JOIN public.users u ON LOWER(u.email) = a.email
WHERE a.note = 'invited_by:' || auth.uid()::text
  AND u.id <> auth.uid()
UNION ALL
SELECT f.following_id, 'inviter_follows'
FROM my_inviter i
JOIN public.follows f ON f.follower_id = i.id
WHERE f.following_id <> auth.uid();
$$;
REVOKE ALL ON FUNCTION public.invite_tree() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.invite_tree() TO authenticated;

-- Folded in from supabase/migrations/2026-09-10_crash_diagnostics_breadcrumbs.sql (applied 2026-09-10).
-- Two things found while reading share-flow breadcrumbs back from the owner's phone (2026-09-10).
--
-- 1. The kind check only allowed MetricKit's three kinds, so the app's "breadcrumb" rows (see
--    ShareBreadcrumbs.swift) were rejected silently. Widened.
-- 2. Supabase's default privileges had granted anon and authenticated UPDATE, DELETE, TRUNCATE,
--    REFERENCES and TRIGGER on this table. RLS covers UPDATE and DELETE (no policy, so nothing is
--    reachable), but TRUNCATE is not subject to RLS: anyone holding the publishable key could
--    have emptied the table. Only INSERT (own row, by policy) is a thing a client needs.
ALTER TABLE public.crash_diagnostics DROP CONSTRAINT IF EXISTS crash_diagnostics_kind_check;
ALTER TABLE public.crash_diagnostics ADD CONSTRAINT crash_diagnostics_kind_check
    -- 'freeze' came with 2026-12-20_crash_recent_events.sql; listed here too so this file can be
    -- re-applied to a database that already holds freeze rows.
    CHECK (kind = ANY (ARRAY['crash', 'hang', 'cpuException', 'breadcrumb', 'freeze']));
REVOKE SELECT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.crash_diagnostics FROM anon, authenticated;
GRANT INSERT ON public.crash_diagnostics TO anon, authenticated;

-- Folded in from supabase/migrations/2026-09-11_write_boundary.sql (applied 2026-09-10, for 1.5.3).
-- 1.5.3, audit items 4 (second half) and 5: photo and post writes end at the boundary the UI
-- already respects. Nothing here changes what the app does; it removes what a direct API call
-- with the public key could do that the app never offered.
--
-- photos INSERT: a roll shot needs roll membership, not just ownership. (Develop-time refusal
-- was already there.)
DROP POLICY IF EXISTS "photos: can insert own" ON public.photos;
CREATE POLICY "photos: can insert own"
    ON public.photos FOR INSERT
    WITH CHECK (
        auth.uid() = user_id
        AND (roll_id IS NULL OR (public.is_roll_member(roll_id) AND NOT public.is_roll_developed(roll_id)))
    );

-- photos UPDATE: the app changes one column (is_sorted). Everything else on the row is the
-- server's (paths, roll, develop time, moderation, capture scores). Column-scoped grant, and
-- the default TRUNCATE/REFERENCES/TRIGGER privileges Supabase hands every new table go too.
REVOKE UPDATE, TRUNCATE, REFERENCES, TRIGGER ON public.photos FROM anon, authenticated;
GRANT UPDATE (is_sorted) ON public.photos TO authenticated;

-- posts UPDATE: caption only. hidden and push_sent are server-owned.
REVOKE UPDATE, TRUNCATE, REFERENCES, TRIGGER ON public.posts FROM anon, authenticated;
GRANT UPDATE (caption) ON public.posts TO authenticated;

-- posts paths come from the photo, never from the client. The storage read policy "readable
-- when shared to a post" trusts posts.*_path, so a client that could write any path into a
-- post could expose any object in the bucket to every reader. Now the paths are copied from
-- the photo row the INSERT policy already validated, on insert and on every update, and the
-- photo and author cannot be swapped after the fact. A post whose photo has no thumbnail yet
-- gets null there, exactly as the photo does.
CREATE OR REPLACE FUNCTION public.pin_post_paths()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_storage TEXT;
    v_thumb   TEXT;
    v_feed    TEXT;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        NEW.photo_id := OLD.photo_id;
        NEW.user_id := OLD.user_id;
    END IF;
    SELECT storage_path, thumb_path, feed_path INTO v_storage, v_thumb, v_feed
    FROM public.photos WHERE id = NEW.photo_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'post_photo_missing' USING ERRCODE = 'P0004';
    END IF;
    NEW.storage_path := v_storage;
    NEW.thumb_path := v_thumb;
    NEW.feed_path := v_feed;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.pin_post_paths() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS pin_post_paths_trigger ON public.posts;
CREATE TRIGGER pin_post_paths_trigger
    BEFORE INSERT OR UPDATE ON public.posts
    FOR EACH ROW EXECUTE FUNCTION public.pin_post_paths();

-- One-time: 101 posts (2026-07-02 to 2026-09-10) were missing a thumbnail or feed path their
-- photo has, from before renditions were backfilled. The storage path never differed. Copying
-- the photo's paths only makes the feed load the smaller rendition it should have had.
UPDATE public.posts po
SET storage_path = p.storage_path, thumb_path = p.thumb_path, feed_path = p.feed_path
FROM public.photos p
WHERE p.id = po.photo_id
  AND (po.storage_path IS DISTINCT FROM p.storage_path
       OR po.thumb_path IS DISTINCT FROM p.thumb_path
       OR po.feed_path IS DISTINCT FROM p.feed_path);

-- users.avatar_path / cover_path must sit in the account's own storage folder. The storage read
-- policies "readable when set as avatar/cover" trust these columns the same way, so a row that
-- pointed at another account's object would expose it to everyone. The app only ever writes
-- <uid>/avatar-… and <uid>/cover-…; this pins that.
CREATE OR REPLACE FUNCTION public.lock_users_owned_image_paths()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.avatar_path IS NOT NULL AND NEW.avatar_path IS DISTINCT FROM OLD.avatar_path
       AND NEW.avatar_path NOT LIKE NEW.id::text || '/%' THEN
        RAISE EXCEPTION 'avatar_path_not_owned' USING ERRCODE = 'P0005';
    END IF;
    IF NEW.cover_path IS NOT NULL AND NEW.cover_path IS DISTINCT FROM OLD.cover_path
       AND NEW.cover_path NOT LIKE NEW.id::text || '/%' THEN
        RAISE EXCEPTION 'cover_path_not_owned' USING ERRCODE = 'P0005';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_users_owned_image_paths() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS lock_users_owned_image_paths_trigger ON public.users;
CREATE TRIGGER lock_users_owned_image_paths_trigger
    BEFORE UPDATE ON public.users
    FOR EACH ROW EXECUTE FUNCTION public.lock_users_owned_image_paths();

-- Folded in from supabase/migrations/2026-09-11_roll_code_admits.sql (applied 2026-09-10, for 1.5.3).
-- 1.5.3, the audit's top product item: one invitation journey. A roll's invite code now also
-- admits someone to the app, with the roll's creator as their inviter. Before this, a newcomer
-- who opened a roll link was told to go and ask for a separate app invite, at exactly the moment
-- they wanted to join their friends.
--
-- Precedence stays personal code, then campaign code, then roll code. Roll codes and personal
-- codes come from the same six-character generator, so a collision is possible but resolves the
-- same way it always has: the personal code wins. A developed roll's code admits nobody (there
-- is nothing left to join). Admission through a roll spends none of the creator's invite quota;
-- the roll is their group and creating one should never cost invites. The allowed_emails note
-- is the same 'invited_by:<creator>' the other paths write, so the first-run follow and the
-- invite tree treat the creator as the inviter.

DROP FUNCTION IF EXISTS public.invite_preview(TEXT);
CREATE OR REPLACE FUNCTION public.invite_preview(p_code TEXT)
RETURNS TABLE (inviter_id UUID, username TEXT, display_name TEXT, roll_name TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
VOLATILE
AS $$
DECLARE
    v_code TEXT := UPPER(TRIM(p_code));
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;
    PERFORM public.bump_invite_rate('global', 300);
    PERFORM public.bump_invite_rate('preview:code:' || v_code, 40);
    RETURN QUERY
    SELECT u.id, u.username, u.display_name, NULL::TEXT
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    UNION ALL
    SELECT u.id, u.username, u.display_name, NULL::TEXT
    FROM public.invite_campaigns c
    JOIN public.users u ON u.id = c.inviter_id
    WHERE c.code = v_code
      AND NOW() >= c.valid_from AND NOW() < c.valid_until
      AND (c.max_uses IS NULL OR c.uses < c.max_uses)
    UNION ALL
    SELECT u.id, u.username, u.display_name, r.name
    FROM public.rolls r
    JOIN public.users u ON u.id = r.created_by
    WHERE r.invite_code = v_code
      AND NOT public.is_roll_developed(r.id)
    LIMIT 1;
END;
$$;
REVOKE ALL ON FUNCTION public.invite_preview(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_preview(TEXT) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.redeem_invite(p_code TEXT, p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email      TEXT := LOWER(TRIM(p_email));
    v_code       TEXT := UPPER(TRIM(p_code));
    v_inviter    UUID;
    v_remaining  INT;
    v_did_insert BOOLEAN;
    v_campaign   public.invite_campaigns%ROWTYPE;
    v_roll_owner UUID;
BEGIN
    PERFORM public.bump_invite_rate('global', 300);
    PERFORM public.bump_invite_rate('redeem:email:' || v_email, 10);
    SELECT id, invite_uses_remaining INTO v_inviter, v_remaining
    FROM public.users
    WHERE invite_code = v_code
    FOR UPDATE;
    IF v_inviter IS NULL THEN
        SELECT * INTO v_campaign
        FROM public.invite_campaigns c
        WHERE c.code = v_code
          AND NOW() >= c.valid_from AND NOW() < c.valid_until
          AND (c.max_uses IS NULL OR c.uses < c.max_uses)
        FOR UPDATE;
        IF v_campaign.code IS NOT NULL THEN
            v_did_insert := FALSE;
            INSERT INTO public.allowed_emails (email, note)
            VALUES (v_email, 'invited_by:' || v_campaign.inviter_id::text)
            ON CONFLICT (email) DO NOTHING
            RETURNING TRUE INTO v_did_insert;
            IF v_did_insert IS TRUE THEN
                UPDATE public.invite_campaigns SET uses = uses + 1 WHERE code = v_campaign.code;
            END IF;
            RETURN TRUE;
        END IF;
        -- A roll code: the creator vouches for whoever holds it, for as long as the roll is open.
        SELECT r.created_by INTO v_roll_owner
        FROM public.rolls r
        WHERE r.invite_code = v_code
          AND NOT public.is_roll_developed(r.id)
        LIMIT 1;
        IF v_roll_owner IS NULL THEN
            RETURN FALSE;
        END IF;
        INSERT INTO public.allowed_emails (email, note)
        VALUES (v_email, 'invited_by:' || v_roll_owner::text)
        ON CONFLICT (email) DO NOTHING;
        RETURN TRUE;
    END IF;
    IF v_remaining IS NOT NULL AND v_remaining <= 0 THEN
        IF EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email) THEN
            RETURN TRUE;
        ELSE
            RETURN FALSE;
        END IF;
    END IF;
    v_did_insert := FALSE;
    INSERT INTO public.allowed_emails (email, note)
    VALUES (v_email, 'invited_by:' || v_inviter::text)
    ON CONFLICT (email) DO NOTHING
    RETURNING TRUE INTO v_did_insert;
    IF v_did_insert IS TRUE AND v_remaining IS NOT NULL THEN
        UPDATE public.users SET invite_uses_remaining = invite_uses_remaining - 1 WHERE id = v_inviter;
    END IF;
    RETURN TRUE;
END;
$$;

-- Folded in from supabase/migrations/2026-09-11_flimgo_cohort.sql (applied 2026-09-11).
-- The owner's cohort code becomes FLIMGO (asked 2026-09-11 morning: something unique rather than
-- the date) and runs through the end of 2026-09-12 in New York. SEPT11 had zero uses. The code is
-- the primary key, so the row is replaced; idempotent, a second run finds no SEPT11 and inserts
-- nothing. Checked first that no personal or roll code is FLIMGO.
WITH gone AS (
    DELETE FROM public.invite_campaigns WHERE code = 'SEPT11' AND uses = 0 RETURNING inviter_id, valid_from
)
INSERT INTO public.invite_campaigns (code, inviter_id, valid_from, valid_until, max_uses, note)
SELECT 'FLIMGO', inviter_id, valid_from,
       timestamptz '2026-09-13 00:00 America/New_York',
       NULL, 'Cohort code, 2026-09-11 through 2026-09-12, attributed to the owner (was SEPT11)'
FROM gone
ON CONFLICT (code) DO NOTHING;

-- Folded in from supabase/migrations/2026-09-12_follow_up_rolls.sql (applied 2026-09-11, for 1.5.3).
-- "Start another with this group" (owner's pick, 2026-09-11). After a roll develops, any member
-- can start a follow-up roll: a new roll, name of their choosing (the app prefills "Orlando, day
-- 2"), with every member of the finished roll INVITED, not added. An invite is a row here; it
-- shows as a card in the invitee's Rolls tab and sends one push, and it goes away when they join
-- or dismiss it, or when the roll develops. Someone who wants no part of it does nothing, and
-- nothing about them changes: no membership, no develop push, no reveal, nothing to leave.
ALTER TABLE public.rolls ADD COLUMN IF NOT EXISTS parent_roll_id UUID REFERENCES public.rolls(id) ON DELETE SET NULL;

CREATE TABLE IF NOT EXISTS public.roll_follow_up_invites (
    roll_id    UUID NOT NULL REFERENCES public.rolls(id) ON DELETE CASCADE,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    invited_by UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    push_sent  BOOLEAN NOT NULL DEFAULT FALSE,
    PRIMARY KEY (roll_id, user_id)
);
CREATE INDEX IF NOT EXISTS roll_follow_up_invites_user_idx ON public.roll_follow_up_invites (user_id);
CREATE INDEX IF NOT EXISTS roll_follow_up_invites_push_idx ON public.roll_follow_up_invites (push_sent) WHERE NOT push_sent;
ALTER TABLE public.roll_follow_up_invites ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.roll_follow_up_invites FROM PUBLIC, anon, authenticated;
GRANT SELECT, DELETE ON public.roll_follow_up_invites TO authenticated;
DROP POLICY IF EXISTS "follow_up_invites: own" ON public.roll_follow_up_invites;
CREATE POLICY "follow_up_invites: own"
    ON public.roll_follow_up_invites FOR SELECT TO authenticated
    USING (user_id = auth.uid());
DROP POLICY IF EXISTS "follow_up_invites: dismiss own" ON public.roll_follow_up_invites;
CREATE POLICY "follow_up_invites: dismiss own"
    ON public.roll_follow_up_invites FOR DELETE TO authenticated
    USING (user_id = auth.uid());

-- An invitee can read the roll they are invited to (name, code, creator, reveal time), which is
-- what the card and the join sheet show. Photos stay member-only as before.
DROP POLICY IF EXISTS "rolls: invitees can read" ON public.rolls;
CREATE POLICY "rolls: invitees can read"
    ON public.rolls FOR SELECT TO authenticated
    USING (EXISTS (SELECT 1 FROM public.roll_follow_up_invites i WHERE i.roll_id = rolls.id AND i.user_id = auth.uid()));

-- The whole thing in one call: the roll, the creator's membership, the invites. Caller must be a
-- member of the parent; the parent must have developed (the button only exists there). Members
-- blocked either way are not invited. The code comes from the same alphabet the app uses.
DROP FUNCTION IF EXISTS public.start_follow_up_roll(UUID, TEXT);
DROP FUNCTION IF EXISTS public.start_follow_up_roll(UUID, TEXT, UUID);
CREATE OR REPLACE FUNCTION public.start_follow_up_roll(p_parent UUID, p_name TEXT)
RETURNS public.rolls
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_name TEXT := TRIM(p_name);
    v_code TEXT;
    r      public.rolls;
    i      INT;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001'; END IF;
    IF v_name = '' OR LENGTH(v_name) > 60 THEN RAISE EXCEPTION 'bad_name' USING ERRCODE = 'P0001'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.roll_members WHERE roll_id = p_parent AND user_id = auth.uid()) THEN
        RAISE EXCEPTION 'not_a_member' USING ERRCODE = 'P0001';
    END IF;
    IF NOT public.is_roll_developed(p_parent) THEN
        RAISE EXCEPTION 'parent_not_developed' USING ERRCODE = 'P0001';
    END IF;
    FOR i IN 1..20 LOOP
        -- md5 of a fresh uuid, hex, so [0-9A-F]: a subset of the app's [A-Z0-9] alphabet.
        v_code := UPPER(SUBSTRING(md5(gen_random_uuid()::text) FROM 1 FOR 6));
        EXIT WHEN v_code ~ '^[A-Z0-9]{6}$'
             AND NOT EXISTS (SELECT 1 FROM public.rolls WHERE invite_code = v_code)
             AND NOT EXISTS (SELECT 1 FROM public.users WHERE invite_code = v_code);
        v_code := NULL;
    END LOOP;
    IF v_code IS NULL THEN RAISE EXCEPTION 'no_code' USING ERRCODE = 'P0001'; END IF;

    INSERT INTO public.rolls (name, invite_code, created_by, parent_roll_id)
    VALUES (v_name, v_code, auth.uid(), p_parent)
    RETURNING * INTO r;
    INSERT INTO public.roll_members (roll_id, user_id) VALUES (r.id, auth.uid()) ON CONFLICT DO NOTHING;
    INSERT INTO public.roll_follow_up_invites (roll_id, user_id, invited_by)
    SELECT r.id, m.user_id, auth.uid()
    FROM public.roll_members m
    WHERE m.roll_id = p_parent
      AND m.user_id <> auth.uid()
      AND NOT public.is_blocked_either_way(auth.uid(), m.user_id)
    ON CONFLICT DO NOTHING;
    RETURN r;
END;
$$;
REVOKE ALL ON FUNCTION public.start_follow_up_roll(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_follow_up_roll(UUID, TEXT) TO authenticated;

-- The invites waiting for the caller, as roll rows, open rolls only.
CREATE OR REPLACE FUNCTION public.follow_up_invites()
RETURNS SETOF public.rolls
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
    SELECT r.*
    FROM public.roll_follow_up_invites i
    JOIN public.rolls r ON r.id = i.roll_id
    WHERE i.user_id = auth.uid()
      AND NOT public.is_roll_developed(r.id)
    ORDER BY i.created_at DESC;
$$;
REVOKE ALL ON FUNCTION public.follow_up_invites() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.follow_up_invites() TO authenticated;

-- Joining consumes the invite, whichever way the person got in (card, push, or typing the code).
CREATE OR REPLACE FUNCTION public.join_roll(p_code TEXT)
RETURNS public.rolls
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    r public.rolls;
    member_count INT;
    already_member BOOLEAN;
BEGIN
    SELECT * INTO r FROM public.rolls WHERE invite_code = UPPER(p_code) LIMIT 1 FOR UPDATE;
    IF r.id IS NULL THEN
        RAISE EXCEPTION 'roll_not_found' USING ERRCODE = 'P0002';
    END IF;
    SELECT EXISTS (
        SELECT 1 FROM public.roll_members WHERE roll_id = r.id AND user_id = auth.uid()
    ) INTO already_member;
    IF NOT already_member AND public.is_roll_developed(r.id) THEN
        RAISE EXCEPTION 'roll_developed' USING ERRCODE = 'P0004';
    END IF;
    IF NOT already_member THEN
        SELECT COUNT(*) INTO member_count FROM public.roll_members WHERE roll_id = r.id;
        IF member_count >= 50 THEN
            RAISE EXCEPTION 'roll_full' USING ERRCODE = 'P0001';
        END IF;
        INSERT INTO public.roll_members (roll_id, user_id)
        VALUES (r.id, auth.uid())
        ON CONFLICT DO NOTHING;
    END IF;
    DELETE FROM public.roll_follow_up_invites WHERE roll_id = r.id AND user_id = auth.uid();
    RETURN r;
END;
$$;

-- Folded in from supabase/migrations/2026-09-11_photo_grants_hotfix.sql (applied 2026-09-11).
-- HOTFIX, 2026-09-11 evening. The write-boundary migration (2026-09-11_write_boundary.sql) granted
-- clients UPDATE on photos.is_sorted only, on the belief that the app changed nothing else. Wrong:
-- the shipped client (build 365) patches thumb_path and feed_path after uploading the renditions,
-- burst_group when a burst resolves, and is_developed when it notices a develop time has passed.
-- Every capture since the migration went live uploaded its renditions and then failed to link
-- them: 17 of 26 new photos had no thumbnail or feed path, against 7 of 674 before. Found by the
-- 2026-09-11 audit (finding 1), confirmed in production.
--
-- Fix: grant exactly the columns the shipped client writes, and make the path columns safe by a
-- trigger instead of by withholding the grant: a client may only ever point a photo at objects
-- in its own folder. That also closes the audit's finding 2 (a photo row referencing someone
-- else's object, then a post copying that path into the shared-post read policy). Rows written
-- by the server itself (no auth.uid()) are not checked; one seeded review-account row from August
-- points at the owner's folder and stays as it is.
GRANT UPDATE (is_sorted, thumb_path, feed_path, burst_group, is_developed) ON public.photos TO authenticated;

-- 2026-11-04: one exact shape, not just the right prefix: `<uid>/../x` passed the old LIKE, and
-- service-key readers resolve `..` against the API root (2026-11-04_photo_path_lock_anchored.sql).
CREATE OR REPLACE FUNCTION public.lock_photo_paths_to_owner()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_shape TEXT := '^' || NEW.user_id::text || '/[A-Za-z0-9_-]+\.(jpe?g|heic|png)$';
BEGIN
    IF auth.uid() IS NULL THEN RETURN NEW; END IF;
    IF (TG_OP = 'INSERT' OR NEW.storage_path IS DISTINCT FROM OLD.storage_path)
       AND NEW.storage_path !~ v_shape THEN
        RAISE EXCEPTION 'storage_path_not_owned' USING ERRCODE = 'P0005';
    END IF;
    IF NEW.thumb_path IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.thumb_path IS DISTINCT FROM OLD.thumb_path)
       AND NEW.thumb_path !~ v_shape THEN
        RAISE EXCEPTION 'thumb_path_not_owned' USING ERRCODE = 'P0005';
    END IF;
    IF NEW.feed_path IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.feed_path IS DISTINCT FROM OLD.feed_path)
       AND NEW.feed_path !~ v_shape THEN
        RAISE EXCEPTION 'feed_path_not_owned' USING ERRCODE = 'P0005';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_photo_paths_to_owner() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS lock_photo_paths_to_owner_trigger ON public.photos;
CREATE TRIGGER lock_photo_paths_to_owner_trigger
    BEFORE INSERT OR UPDATE ON public.photos
    FOR EACH ROW EXECUTE FUNCTION public.lock_photo_paths_to_owner();

-- Relink the captures the broken grant stranded: their renditions were uploaded under the
-- deterministic names, only the row patch failed. Only rows whose objects actually exist.
UPDATE public.photos p
SET thumb_path = replace(p.storage_path, '.jpg', '_thumb.jpg')
WHERE p.thumb_path IS NULL
  AND EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'photos' AND o.name = replace(p.storage_path, '.jpg', '_thumb.jpg'));
UPDATE public.photos p
SET feed_path = replace(p.storage_path, '.jpg', '_feed.jpg')
WHERE p.feed_path IS NULL
  AND EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'photos' AND o.name = replace(p.storage_path, '.jpg', '_feed.jpg'));

-- Folded in from supabase/migrations/2026-09-12_audit2_server.sql (applied 2026-09-11).
-- Audit 2 (2026-09-11), server side of findings 9, 11, 12 and 13.

-- ---------------------------------------------------------------------------
-- 11. rolls: the write boundary the photos got. The only column a client changes on a roll is
-- cover_path (creator, from the roll's own photos); reveal_at goes through set_roll_reveal_at;
-- name is set once at creation and never changes (rename was removed 2026-09-02). Grep of every
-- client write done first this time: RollService.setRollCover is the one UPDATE.
-- ---------------------------------------------------------------------------
REVOKE UPDATE, TRUNCATE, REFERENCES, TRIGGER ON public.rolls FROM anon, authenticated;
GRANT UPDATE (cover_path) ON public.rolls TO authenticated;

-- A cover must be one of this roll's own photographs (any rendition). Server writes skip this.
-- Every existing cover already conforms (9 of 9, checked 2026-09-11).
CREATE OR REPLACE FUNCTION public.lock_roll_cover_to_roll()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN RETURN NEW; END IF;
    IF NEW.cover_path IS NOT NULL AND NEW.cover_path IS DISTINCT FROM OLD.cover_path
       AND NOT EXISTS (
           SELECT 1 FROM public.photos p
           WHERE p.roll_id = NEW.id
             AND (p.storage_path = NEW.cover_path OR p.thumb_path = NEW.cover_path OR p.feed_path = NEW.cover_path)
       ) THEN
        RAISE EXCEPTION 'cover_not_in_roll' USING ERRCODE = 'P0005';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_roll_cover_to_roll() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS lock_roll_cover_to_roll_trigger ON public.rolls;
CREATE TRIGGER lock_roll_cover_to_roll_trigger
    BEFORE UPDATE ON public.rolls
    FOR EACH ROW EXECUTE FUNCTION public.lock_roll_cover_to_roll();

-- ---------------------------------------------------------------------------
-- 12. Follow-up rolls: idempotent creation and a daily cap. The client sends a request id it
-- keeps across retries of one create; a second call with the same id returns the roll the
-- first call made instead of a second roll and a second fan-out of invites. Five follow-ups per
-- person per day is more than any trip needs and bounds the pushes one account can cause.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.roll_follow_up_requests (
    request_id UUID PRIMARY KEY,
    roll_id    UUID NOT NULL REFERENCES public.rolls(id) ON DELETE CASCADE,
    created_by UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
ALTER TABLE public.roll_follow_up_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.roll_follow_up_requests FROM PUBLIC, anon, authenticated;

DROP FUNCTION IF EXISTS public.start_follow_up_roll(UUID, TEXT);
CREATE OR REPLACE FUNCTION public.start_follow_up_roll(p_parent UUID, p_name TEXT, p_request UUID DEFAULT NULL)
RETURNS public.rolls
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_name TEXT := TRIM(p_name);
    v_code TEXT;
    r      public.rolls;
    i      INT;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001'; END IF;
    IF p_request IS NOT NULL THEN
        SELECT ro.* INTO r FROM public.roll_follow_up_requests q JOIN public.rolls ro ON ro.id = q.roll_id
        WHERE q.request_id = p_request AND q.created_by = auth.uid();
        IF r.id IS NOT NULL THEN RETURN r; END IF;
    END IF;
    IF v_name = '' OR LENGTH(v_name) > 60 THEN RAISE EXCEPTION 'bad_name' USING ERRCODE = 'P0001'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.roll_members WHERE roll_id = p_parent AND user_id = auth.uid()) THEN
        RAISE EXCEPTION 'not_a_member' USING ERRCODE = 'P0001';
    END IF;
    IF NOT public.is_roll_developed(p_parent) THEN
        RAISE EXCEPTION 'parent_not_developed' USING ERRCODE = 'P0001';
    END IF;
    IF (SELECT COUNT(*) FROM public.rolls WHERE created_by = auth.uid() AND parent_roll_id IS NOT NULL
        AND created_at > NOW() - INTERVAL '1 day') >= 5 THEN
        RAISE EXCEPTION 'too_many_follow_ups_today' USING ERRCODE = 'P0003';
    END IF;
    -- Serialize per caller, so two concurrent calls with the same request id cannot both pass
    -- the lookup above.
    PERFORM pg_advisory_xact_lock(hashtext('start_follow_up_roll:' || auth.uid()::text));
    IF p_request IS NOT NULL THEN
        SELECT ro.* INTO r FROM public.roll_follow_up_requests q JOIN public.rolls ro ON ro.id = q.roll_id
        WHERE q.request_id = p_request AND q.created_by = auth.uid();
        IF r.id IS NOT NULL THEN RETURN r; END IF;
    END IF;
    FOR i IN 1..20 LOOP
        v_code := UPPER(SUBSTRING(md5(gen_random_uuid()::text) FROM 1 FOR 6));
        EXIT WHEN v_code ~ '^[A-Z0-9]{6}$'
             AND NOT EXISTS (SELECT 1 FROM public.rolls WHERE invite_code = v_code)
             AND NOT EXISTS (SELECT 1 FROM public.users WHERE invite_code = v_code);
        v_code := NULL;
    END LOOP;
    IF v_code IS NULL THEN RAISE EXCEPTION 'no_code' USING ERRCODE = 'P0001'; END IF;
    INSERT INTO public.rolls (name, invite_code, created_by, parent_roll_id)
    VALUES (v_name, v_code, auth.uid(), p_parent)
    RETURNING * INTO r;
    INSERT INTO public.roll_members (roll_id, user_id) VALUES (r.id, auth.uid()) ON CONFLICT DO NOTHING;
    INSERT INTO public.roll_follow_up_invites (roll_id, user_id, invited_by)
    SELECT r.id, m.user_id, auth.uid()
    FROM public.roll_members m
    WHERE m.roll_id = p_parent
      AND m.user_id <> auth.uid()
      AND NOT public.is_blocked_either_way(auth.uid(), m.user_id)
    ON CONFLICT DO NOTHING;
    IF p_request IS NOT NULL THEN
        INSERT INTO public.roll_follow_up_requests (request_id, roll_id, created_by) VALUES (p_request, r.id, auth.uid());
    END IF;
    RETURN r;
END;
$$;
REVOKE ALL ON FUNCTION public.start_follow_up_roll(UUID, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_follow_up_roll(UUID, TEXT, UUID) TO authenticated;

-- ---------------------------------------------------------------------------
-- 9. Push delivery: one row per (kind, source, recipient) with attempts, so a recipient whose
-- device failed is retried on later runs (up to three) while the ones who got it are not sent
-- twice, and a permanently dead device cannot keep a source row unsent forever. Both push
-- functions read and write this; nothing else does.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.push_deliveries (
    kind       TEXT NOT NULL,
    source_id  TEXT NOT NULL,
    user_id    UUID NOT NULL,
    attempts   INT  NOT NULL DEFAULT 0,
    delivered  BOOLEAN NOT NULL DEFAULT FALSE,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (kind, source_id, user_id)
);
CREATE INDEX IF NOT EXISTS push_deliveries_updated_idx ON public.push_deliveries (updated_at);
ALTER TABLE public.push_deliveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.push_deliveries FROM PUBLIC, anon, authenticated;

-- Leases carry an owner token: only the run that took the lease can release it, so a run that
-- outlived its lease cannot release the next run's.
ALTER TABLE public.push_run_locks ADD COLUMN IF NOT EXISTS token UUID;
DROP FUNCTION IF EXISTS public.acquire_push_lock(TEXT, INT);
CREATE OR REPLACE FUNCTION public.acquire_push_lock(p_name TEXT, p_seconds INT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_token UUID := gen_random_uuid();
    v_taken UUID;
BEGIN
    INSERT INTO public.push_run_locks (name, locked_until) VALUES (p_name, NOW() - INTERVAL '1 second')
    ON CONFLICT (name) DO NOTHING;
    UPDATE public.push_run_locks
    SET locked_until = NOW() + make_interval(secs => p_seconds), token = v_token
    WHERE name = p_name AND locked_until < NOW()
    RETURNING token INTO v_taken;
    RETURN v_taken;
END;
$$;
DROP FUNCTION IF EXISTS public.release_push_lock(TEXT);
CREATE OR REPLACE FUNCTION public.release_push_lock(p_name TEXT, p_token UUID)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    UPDATE public.push_run_locks SET locked_until = NOW() - INTERVAL '1 second', token = NULL
    WHERE name = p_name AND token = p_token;
$$;
REVOKE ALL ON FUNCTION public.acquire_push_lock(TEXT, INT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.release_push_lock(TEXT, UUID) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 13. Operational alerts: a scheduled function that stops doing its job says so here, and the
-- social push run turns each row into one push to the owner. First user: the sweeper's cap.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.ops_alerts (
    id         BIGSERIAL PRIMARY KEY,
    source     TEXT NOT NULL,
    detail     TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    push_sent  BOOLEAN NOT NULL DEFAULT FALSE
);
ALTER TABLE public.ops_alerts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ops_alerts FROM PUBLIC, anon, authenticated;

-- Folded in from supabase/migrations/2026-09-12_audit2b_server.sql (applied 2026-09-11).
-- Audit 2 follow-up (2026-09-11 evening), server side: finding G, the roll INSERT timing hole,
-- and posts lagging a photo relink.

-- G. The daily follow-up quota is checked INSIDE the per-caller lock, after the same-request
-- lookup, so concurrent calls with distinct request ids cannot all see four and each make a
-- fifth. Deleting a roll still frees its slot (a roll that no longer exists cost nobody a push
-- that persists), which is deliberate.
CREATE OR REPLACE FUNCTION public.start_follow_up_roll(p_parent UUID, p_name TEXT, p_request UUID DEFAULT NULL)
RETURNS public.rolls
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_name TEXT := TRIM(p_name);
    v_code TEXT;
    r      public.rolls;
    i      INT;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001'; END IF;
    IF v_name = '' OR LENGTH(v_name) > 60 THEN RAISE EXCEPTION 'bad_name' USING ERRCODE = 'P0001'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.roll_members WHERE roll_id = p_parent AND user_id = auth.uid()) THEN
        RAISE EXCEPTION 'not_a_member' USING ERRCODE = 'P0001';
    END IF;
    IF NOT public.is_roll_developed(p_parent) THEN
        RAISE EXCEPTION 'parent_not_developed' USING ERRCODE = 'P0001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('start_follow_up_roll:' || auth.uid()::text));
    IF p_request IS NOT NULL THEN
        SELECT ro.* INTO r FROM public.roll_follow_up_requests q JOIN public.rolls ro ON ro.id = q.roll_id
        WHERE q.request_id = p_request AND q.created_by = auth.uid();
        IF r.id IS NOT NULL THEN RETURN r; END IF;
    END IF;
    IF (SELECT COUNT(*) FROM public.rolls WHERE created_by = auth.uid() AND parent_roll_id IS NOT NULL
        AND created_at > NOW() - INTERVAL '1 day') >= 5 THEN
        RAISE EXCEPTION 'too_many_follow_ups_today' USING ERRCODE = 'P0003';
    END IF;
    FOR i IN 1..20 LOOP
        v_code := UPPER(SUBSTRING(md5(gen_random_uuid()::text) FROM 1 FOR 6));
        EXIT WHEN v_code ~ '^[A-Z0-9]{6}$'
             AND NOT EXISTS (SELECT 1 FROM public.rolls WHERE invite_code = v_code)
             AND NOT EXISTS (SELECT 1 FROM public.users WHERE invite_code = v_code);
        v_code := NULL;
    END LOOP;
    IF v_code IS NULL THEN RAISE EXCEPTION 'no_code' USING ERRCODE = 'P0001'; END IF;
    INSERT INTO public.rolls (name, invite_code, created_by, parent_roll_id)
    VALUES (v_name, v_code, auth.uid(), p_parent)
    RETURNING * INTO r;
    INSERT INTO public.roll_members (roll_id, user_id) VALUES (r.id, auth.uid()) ON CONFLICT DO NOTHING;
    INSERT INTO public.roll_follow_up_invites (roll_id, user_id, invited_by)
    SELECT r.id, m.user_id, auth.uid()
    FROM public.roll_members m
    WHERE m.roll_id = p_parent
      AND m.user_id <> auth.uid()
      AND NOT public.is_blocked_either_way(auth.uid(), m.user_id)
    ON CONFLICT DO NOTHING;
    IF p_request IS NOT NULL THEN
        INSERT INTO public.roll_follow_up_requests (request_id, roll_id, created_by) VALUES (p_request, r.id, auth.uid());
    END IF;
    RETURN r;
END;
$$;

-- A client creates a roll with a name, a code and itself as creator. The reveal time is the
-- server's (trigger default, movable only through set_roll_reveal_at); the parent is the
-- follow-up RPC's. Column-scoped INSERT, like UPDATE already is.
REVOKE INSERT ON public.rolls FROM anon, authenticated;
GRANT INSERT (name, invite_code, created_by) ON public.rolls TO authenticated;

-- A post's paths are copied from its photo at insert; when the photo's renditions are linked
-- later (the client's repair, or a server relink like the 2026-09-11 hotfix), the post kept its
-- nulls and the feed kept loading the master. Follow the photo.
CREATE OR REPLACE FUNCTION public.sync_post_paths_from_photo()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.storage_path IS DISTINCT FROM OLD.storage_path
       OR NEW.thumb_path IS DISTINCT FROM OLD.thumb_path
       OR NEW.feed_path IS DISTINCT FROM OLD.feed_path THEN
        UPDATE public.posts
        SET storage_path = NEW.storage_path, thumb_path = NEW.thumb_path, feed_path = NEW.feed_path
        WHERE photo_id = NEW.id
          AND (storage_path IS DISTINCT FROM NEW.storage_path
               OR thumb_path IS DISTINCT FROM NEW.thumb_path
               OR feed_path IS DISTINCT FROM NEW.feed_path);
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.sync_post_paths_from_photo() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS sync_post_paths_from_photo_trigger ON public.photos;
CREATE TRIGGER sync_post_paths_from_photo_trigger
    AFTER UPDATE OF storage_path, thumb_path, feed_path ON public.photos
    FOR EACH ROW EXECUTE FUNCTION public.sync_post_paths_from_photo();

-- One-time: posts left behind by relinks that happened before this trigger existed.
UPDATE public.posts po
SET storage_path = p.storage_path, thumb_path = p.thumb_path, feed_path = p.feed_path
FROM public.photos p
WHERE p.id = po.photo_id
  AND (po.thumb_path IS DISTINCT FROM p.thumb_path OR po.feed_path IS DISTINCT FROM p.feed_path);

-- Folded in from supabase/migrations/2026-09-13_funnels.sql (applied 2026-09-13).
-- The two funnels the UI audit asked for (docs/UI_SOCIAL_AUDIT_2026-09-12.md), as one function,
-- counts not percentages, scoped to accounts created since a date. Owner-only: no client grant.
--
--   select * from public.weekly_funnels('2026-09-01');
--
-- Everyday: created -> connected (follows someone; the inviter auto-follow counts, so the second
-- column says how many follow someone BEYOND the inviter) -> saw a friend's photo (opened the feed
-- on any day) -> reacted or commented on someone else's post -> posted -> got a response (a
-- reaction or comment on one of their posts by someone else) -> came back (opened the app on a
-- day after the day they joined).
-- Roll: joined a roll they did not create -> contributed a frame to a roll -> in a roll with two
-- or more contributors -> watched a reveal -> in a second roll with two or more contributors.
CREATE OR REPLACE FUNCTION public.weekly_funnels(p_since DATE)
RETURNS TABLE (funnel TEXT, ord INT, step TEXT, people BIGINT)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH cohort AS (
    SELECT u.id, u.created_at, LOWER(u.email) AS email FROM public.users u
    WHERE u.created_at >= p_since AND u.username <> 'applereview'
),
inviter AS (
    SELECT c.id AS user_id, NULLIF(SUBSTRING(a.note FROM 'invited_by:(.*)'), '')::uuid AS inviter_id
    FROM cohort c LEFT JOIN public.allowed_emails a ON a.email = c.email
),
everyday AS (
    SELECT 1 AS ord, 'created' AS step, COUNT(*) AS people FROM cohort
    UNION ALL SELECT 2, 'follows someone', COUNT(DISTINCT f.follower_id) FROM public.follows f JOIN cohort c ON c.id = f.follower_id
    UNION ALL SELECT 3, 'follows someone beyond the inviter', COUNT(DISTINCT f.follower_id)
        FROM public.follows f JOIN inviter i ON i.user_id = f.follower_id WHERE f.following_id IS DISTINCT FROM i.inviter_id
    UNION ALL SELECT 4, 'opened the feed', COUNT(DISTINCT e.user_id) FROM public.usage_events e JOIN cohort c ON c.id = e.user_id WHERE e.event = 'feed_viewed'
    UNION ALL SELECT 5, 'reacted or commented on a friend', COUNT(DISTINCT x.user_id) FROM (
        SELECT r.user_id FROM public.post_reactions r JOIN public.posts p ON p.id = r.post_id WHERE p.user_id <> r.user_id
        UNION SELECT k.user_id FROM public.post_comments k JOIN public.posts p ON p.id = k.post_id WHERE p.user_id <> k.user_id
    ) x JOIN cohort c ON c.id = x.user_id
    UNION ALL SELECT 6, 'posted', COUNT(DISTINCT p.user_id) FROM public.posts p JOIN cohort c ON c.id = p.user_id
    UNION ALL SELECT 7, 'got a response', COUNT(DISTINCT p.user_id) FROM public.posts p JOIN cohort c ON c.id = p.user_id
        WHERE EXISTS (SELECT 1 FROM public.post_reactions r WHERE r.post_id = p.id AND r.user_id <> p.user_id)
           OR EXISTS (SELECT 1 FROM public.post_comments k WHERE k.post_id = p.id AND k.user_id <> p.user_id)
    UNION ALL SELECT 8, 'came back another day', COUNT(DISTINCT e.user_id) FROM public.usage_events e JOIN cohort c ON c.id = e.user_id
        WHERE e.event = 'app_open' AND e.day > (c.created_at AT TIME ZONE 'America/New_York')::date
),
contributors AS (
    SELECT roll_id, COUNT(DISTINCT user_id) AS n FROM public.photos WHERE roll_id IS NOT NULL GROUP BY roll_id
),
roll AS (
    SELECT 1 AS ord, 'created' AS step, COUNT(*) AS people FROM cohort
    UNION ALL SELECT 2, 'joined a roll they did not create', COUNT(DISTINCT m.user_id)
        FROM public.roll_members m JOIN public.rolls r ON r.id = m.roll_id JOIN cohort c ON c.id = m.user_id WHERE r.created_by <> m.user_id
    UNION ALL SELECT 3, 'contributed a frame to a roll', COUNT(DISTINCT p.user_id) FROM public.photos p JOIN cohort c ON c.id = p.user_id WHERE p.roll_id IS NOT NULL
    UNION ALL SELECT 4, 'in a roll with two or more contributors', COUNT(DISTINCT m.user_id)
        FROM public.roll_members m JOIN contributors k ON k.roll_id = m.roll_id JOIN cohort c ON c.id = m.user_id WHERE k.n >= 2
    UNION ALL SELECT 5, 'watched a reveal', COUNT(DISTINCT v.user_id) FROM public.roll_reveal_views v JOIN cohort c ON c.id = v.user_id
    UNION ALL SELECT 6, 'in a second roll with two or more contributors', COUNT(*) FROM (
        SELECT m.user_id FROM public.roll_members m JOIN contributors k ON k.roll_id = m.roll_id JOIN cohort c ON c.id = m.user_id
        WHERE k.n >= 2 GROUP BY m.user_id HAVING COUNT(*) >= 2
    ) s
)
SELECT 'everyday', ord, step, people FROM everyday
UNION ALL SELECT 'roll', ord, step, people FROM roll
ORDER BY 1, 2;
$$;
REVOKE ALL ON FUNCTION public.weekly_funnels(DATE) FROM PUBLIC, anon, authenticated;

-- Time to first response after a post, and who never gets one. A response is a reaction or a
-- comment by someone other than the author. Posts younger than a day are not counted as
-- unanswered; they have not had their day.
--
--   select * from public.first_response_stats('2026-09-01');
CREATE OR REPLACE FUNCTION public.first_response_stats(p_since DATE)
RETURNS TABLE (measure TEXT, value TEXT)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH posts AS (
    SELECT p.id, p.user_id, p.created_at FROM public.posts po JOIN public.posts p ON p.id = po.id
    WHERE p.created_at >= p_since AND NOT p.hidden
),
first_resp AS (
    SELECT p.id, p.user_id, p.created_at,
           (SELECT MIN(t) FROM (
               SELECT r.created_at AS t FROM public.post_reactions r WHERE r.post_id = p.id AND r.user_id <> p.user_id
               UNION ALL SELECT k.created_at FROM public.post_comments k WHERE k.post_id = p.id AND k.user_id <> p.user_id
           ) x) AS responded_at
    FROM posts p
),
answered AS (SELECT * FROM first_resp WHERE responded_at IS NOT NULL),
aged AS (SELECT * FROM first_resp WHERE created_at < NOW() - INTERVAL '1 day')
SELECT 'posts since', COUNT(*)::text FROM posts
UNION ALL SELECT 'posts answered', COUNT(*)::text FROM answered
UNION ALL SELECT 'median minutes to first response', ROUND(EXTRACT(EPOCH FROM PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY responded_at - created_at)) / 60)::text FROM answered
UNION ALL SELECT 'answered within an hour', COUNT(*)::text FROM answered WHERE responded_at - created_at <= INTERVAL '1 hour'
UNION ALL SELECT 'answered within a day', COUNT(*)::text FROM answered WHERE responded_at - created_at <= INTERVAL '1 day'
UNION ALL SELECT 'posts older than a day with no response', COUNT(*)::text FROM aged WHERE responded_at IS NULL
UNION ALL SELECT 'people who posted', COUNT(DISTINCT user_id)::text FROM posts
UNION ALL SELECT 'people who posted and never got a response', COUNT(*)::text FROM (
    SELECT user_id FROM aged GROUP BY user_id HAVING COUNT(responded_at) = 0
) n
UNION ALL SELECT 'never answered, by username', COALESCE(STRING_AGG(u.username, ', ' ORDER BY u.username), '-') FROM (
    SELECT user_id FROM aged GROUP BY user_id HAVING COUNT(responded_at) = 0
) n JOIN public.users u ON u.id = n.user_id;
$$;
REVOKE ALL ON FUNCTION public.first_response_stats(DATE) FROM PUBLIC, anon, authenticated;

-- Folded in from supabase/migrations/2026-09-13_followers_only_reads.sql (applied 2026-09-13).
-- Posts are readable by the people who follow you (2026-09-13, the owner's call after two audits
-- deferred it). Before this any signed-in member could open anyone's page and see every post; the
-- feed was follow-based but the page was not. Following stays one-way and instant: tapping Follow
-- is what opens someone's photographs to you, and the person who invited you is followed for you
-- at sign-up. What stays visible to everyone on FLIM: the profile itself (name, avatar, bio,
-- badges, counts), so people can be found and followed.
--
-- The one exception is being tagged: a post you are tagged in is yours to see whether or not
-- you follow its author, because the push that told you about it opens it.
--
-- Every server read of posts goes through the same predicate: the posts SELECT policy, the
-- storage policy for post images, and the three chapter functions (a chapter is built from
-- posts). Comments, reactions and likes already require a readable parent, so they follow.

CREATE OR REPLACE FUNCTION public.can_see_posts_of(p_viewer UUID, p_author UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_viewer IS NOT NULL AND (
        p_viewer = p_author
        OR EXISTS (SELECT 1 FROM public.follows f WHERE f.follower_id = p_viewer AND f.following_id = p_author)
    );
$$;
REVOKE ALL ON FUNCTION public.can_see_posts_of(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_see_posts_of(UUID, UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.post_visible_to(p_viewer UUID, p_post_id UUID, p_author UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT public.can_see_posts_of(p_viewer, p_author)
        OR EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = p_post_id AND t.tagged_user_id = p_viewer);
$$;
REVOKE ALL ON FUNCTION public.post_visible_to(UUID, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_visible_to(UUID, UUID, UUID) TO authenticated;

DROP POLICY IF EXISTS "posts: readable by authenticated" ON public.posts;
DROP POLICY IF EXISTS "posts: readable by followers" ON public.posts;
CREATE POLICY "posts: readable by followers"
    ON public.posts FOR SELECT TO authenticated
    USING (
        NOT hidden
        AND NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND public.covered_post_visible(auth.uid(), user_id, created_at)
        AND public.post_visible_to(auth.uid(), id, user_id)
    );

DROP POLICY IF EXISTS "photos: readable when shared to a post" ON storage.objects;
CREATE POLICY "photos: readable when shared to a post"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (
            SELECT 1 FROM public.posts po
            WHERE (objects.name = po.storage_path OR objects.name = po.thumb_path OR objects.name = po.feed_path)
              AND NOT po.hidden
              AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
              AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
              AND public.post_visible_to(auth.uid(), po.id, po.user_id)
        )
    );

-- profile_chapters: the same predicate, appended to the source CTE.
CREATE OR REPLACE FUNCTION public.profile_chapters(p_profile_id uuid)
 RETURNS TABLE(month_start date, shot_count integer, roll_count integer, cover_paths text[], first_shot_at timestamp with time zone, last_shot_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH source AS (
        SELECT p.id, po.taken_at, p.roll_id, p.quality, p.is_miss,
               COALESCE(po.thumb_path, po.storage_path) AS display_path
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
          AND public.post_visible_to(auth.uid(), po.id, po.user_id)
    ),
    bucketed AS (
        SELECT
            date_trunc('month', (taken_at - interval '4 hours') AT TIME ZONE 'utc')::date AS bucket_month,
            taken_at, roll_id, display_path, quality, is_miss
        FROM source
    ),
    ranked_covers AS (
        SELECT bucket_month, display_path,
               row_number() OVER (
                   PARTITION BY bucket_month
                   ORDER BY quality DESC NULLS LAST, taken_at DESC
               ) AS rn
        FROM bucketed
        WHERE NOT is_miss
    )
    SELECT
        b.bucket_month,
        count(*)::integer,
        count(DISTINCT b.roll_id) FILTER (WHERE b.roll_id IS NOT NULL)::integer,
        COALESCE(
            (SELECT array_agg(rc.display_path ORDER BY rc.rn)
             FROM ranked_covers rc
             WHERE rc.bucket_month = b.bucket_month AND rc.rn <= 4),
            ARRAY[]::text[]
        ),
        min(b.taken_at),
        max(b.taken_at)
    FROM bucketed b
    GROUP BY b.bucket_month
    ORDER BY b.bucket_month DESC;
$function$;

-- chapter_photos: the same predicate, appended to the source CTE.
CREATE OR REPLACE FUNCTION public.chapter_photos(p_profile_id uuid, p_month_start date)
 RETURNS TABLE(id uuid, taken_at timestamp with time zone, thumb_path text, feed_path text, storage_path text, roll_id uuid, roll_name text, post_id uuid, quality real, phash bigint, sharpness real, is_miss boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH source AS (
        SELECT p.id, po.taken_at, po.thumb_path, po.feed_path, po.storage_path, p.roll_id,
               po.id AS post_id, p.quality, p.phash, p.sharpness, p.is_miss
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
          AND public.post_visible_to(auth.uid(), po.id, po.user_id)
    )
    SELECT s.id, s.taken_at, s.thumb_path, s.feed_path, s.storage_path, s.roll_id, r.name, s.post_id,
           s.quality, s.phash, s.sharpness, s.is_miss
    FROM source s
    LEFT JOIN public.rolls r ON r.id = s.roll_id
    WHERE date_trunc('month', (s.taken_at - interval '4 hours') AT TIME ZONE 'utc')::date = p_month_start
    ORDER BY s.taken_at ASC
    LIMIT 1000;
$function$;

-- chapter_stats: the same predicate, appended to the source CTE.
CREATE OR REPLACE FUNCTION public.chapter_stats(p_profile_id uuid, p_month_start date)
 RETURNS TABLE(stat_key text, value_int integer, value_text text, photo_id uuid, photo_thumb_path text, post_id uuid, user_id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH source AS (
        -- Byte-for-byte the same predicate as chapter_photos' own source CTE,
        -- narrowed to the one month up front so every CTE below it is already
        -- scoped correctly.
        SELECT po.id AS post_id, p.id AS photo_id, po.taken_at, p.roll_id,
               COALESCE(po.thumb_path, po.storage_path) AS display_path
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
          AND public.post_visible_to(auth.uid(), po.id, po.user_id)
          AND date_trunc('month', (po.taken_at - interval '4 hours') AT TIME ZONE 'utc')::date = p_month_start
    ),
    reaction_counts AS (
        SELECT s.post_id, s.photo_id, s.display_path, s.taken_at, count(*) AS cnt
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        GROUP BY s.post_id, s.photo_id, s.display_path, s.taken_at
    ),
    comment_counts AS (
        SELECT s.post_id, s.photo_id, s.display_path, s.taken_at, count(*) AS cnt
        FROM source s
        JOIN public.post_comments pc ON pc.post_id = s.post_id
        GROUP BY s.post_id, s.photo_id, s.display_path, s.taken_at
    ),
    reaction_emoji AS (
        SELECT pr.emoji, count(*) AS cnt
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        GROUP BY pr.emoji
    ),
    day_bucketed AS (
        SELECT s.photo_id, s.post_id, s.display_path, s.taken_at,
               date_trunc('day', (s.taken_at - interval '4 hours') AT TIME ZONE 'utc')::date AS shot_day
        FROM source s
    ),
    day_counts AS (
        SELECT shot_day, count(*) AS cnt FROM day_bucketed GROUP BY shot_day
    ),
    streaks AS (
        -- Classic gaps-and-islands: within a sequence of distinct days, a run of
        -- CONSECUTIVE days shares the same (day - row_number()) value.
        SELECT shot_day, shot_day - (row_number() OVER (ORDER BY shot_day))::int AS grp
        FROM (SELECT DISTINCT shot_day FROM day_bucketed) d
    ),
    streak_lengths AS (
        SELECT grp, count(*) AS len FROM streaks GROUP BY grp
    ),
    roll_ids AS (
        SELECT DISTINCT roll_id FROM source WHERE roll_id IS NOT NULL
    ),
    -- ---- biggest_fan ----
    fan_counts AS (
        SELECT pr.user_id AS reactor_id, count(*) AS cnt, max(pr.created_at) AS last_reacted_at
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        WHERE pr.user_id <> p_profile_id
        GROUP BY pr.user_id
    ),
    -- ---- top_given_reaction (owner's own behaviour, source CTE does not apply) ----
    given_reactions AS (
        SELECT pr.emoji, count(*) AS cnt
        FROM public.post_reactions pr
        JOIN public.posts po ON po.id = pr.post_id
        WHERE pr.user_id = p_profile_id
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND date_trunc('month', (pr.created_at - interval '4 hours') AT TIME ZONE 'utc')::date = p_month_start
        GROUP BY pr.emoji
    ),
    -- ---- golden_hour ----
    hour_counts AS (
        SELECT EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE 'America/New_York'))::int AS hr, count(*) AS cnt
        FROM source s
        GROUP BY hr
    ),
    -- ---- roll_mvp: same visibility predicate as the "photos: roll members can
    -- read shared" storage policy, not the simpler unfiltered people_shot_with
    -- count -- see the header comment above for why. ----
    roll_mvp_counts AS (
        SELECT p.user_id AS shooter_id, count(*) AS cnt
        FROM public.photos p
        WHERE p.roll_id IN (SELECT roll_id FROM roll_ids)
          AND p.user_id <> p_profile_id
          AND NOT p.hidden
          AND public.is_roll_member(p.roll_id)
          AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)
        GROUP BY p.user_id
    ),
    -- ---- longest_gap ----
    distinct_days AS (
        SELECT DISTINCT shot_day FROM day_bucketed
    ),
    day_gaps AS (
        SELECT shot_day, shot_day - LAG(shot_day) OVER (ORDER BY shot_day) AS gap_days
        FROM distinct_days
    ),
    gap_pick AS (
        SELECT shot_day, gap_days
        FROM day_gaps
        WHERE gap_days IS NOT NULL
        ORDER BY gap_days DESC, shot_day ASC
        LIMIT 1
    ),
    gap_ending_photo AS (
        -- The earliest shot on the day that ended the gap (first shot back
        -- after the drought), matched back to day_bucketed rather than
        -- re-deriving shot_day from taken_at a second time.
        SELECT db.photo_id, db.display_path, db.post_id, gp.gap_days
        FROM gap_pick gp
        JOIN day_bucketed db ON db.shot_day = gp.shot_day
        ORDER BY db.taken_at ASC
        LIMIT 1
    ),
    stats (stat_key, value_int, value_text, photo_id, photo_thumb_path, post_id, user_id) AS (
        (SELECT 'shots'::text, count(*)::int, NULL::text, NULL::uuid, NULL::text, NULL::uuid, NULL::uuid
         FROM source
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'reactions_received', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s JOIN public.post_reactions pr ON pr.post_id = s.post_id
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'comments_received', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s JOIN public.post_comments pc ON pc.post_id = s.post_id
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'most_reacted', rc.cnt::int, NULL, rc.photo_id, rc.display_path, rc.post_id, NULL
         FROM reaction_counts rc
         ORDER BY rc.cnt DESC, rc.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'most_commented', cc.cnt::int, NULL, cc.photo_id, cc.display_path, cc.post_id, NULL
         FROM comment_counts cc
         ORDER BY cc.cnt DESC, cc.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'top_reaction', re.cnt::int, re.emoji, NULL, NULL, NULL, NULL
         FROM reaction_emoji re
         ORDER BY re.cnt DESC, re.emoji ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'busiest_day', dc.cnt::int, to_char(dc.shot_day, 'YYYY-MM-DD'), NULL, NULL, NULL, NULL
         FROM day_counts dc
         ORDER BY dc.cnt DESC, dc.shot_day DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'night_shots', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s
         WHERE EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE 'America/New_York')) >= 22
            OR EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE 'America/New_York')) < 4
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'streak_days', max(len)::int, NULL, NULL, NULL, NULL, NULL
         FROM streak_lengths)

        UNION ALL
        (SELECT 'rolls_count', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM roll_ids
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'people_shot_with', count(DISTINCT rm.user_id)::int, NULL, NULL, NULL, NULL, NULL
         FROM public.roll_members rm
         WHERE rm.roll_id IN (SELECT roll_id FROM roll_ids)
           AND rm.user_id <> p_profile_id
         HAVING count(DISTINCT rm.user_id) > 0)

        UNION ALL
        (SELECT 'first_shot', NULL, NULL, s.photo_id, s.display_path, s.post_id, NULL
         FROM source s
         ORDER BY s.taken_at ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'last_shot', NULL, NULL, s.photo_id, s.display_path, s.post_id, NULL
         FROM source s
         ORDER BY s.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'biggest_fan', fc.cnt::int, u.username, NULL, NULL, NULL, fc.reactor_id
         FROM fan_counts fc
         JOIN public.users u ON u.id = fc.reactor_id
         WHERE NOT public.is_blocked_either_way(auth.uid(), fc.reactor_id)
         ORDER BY fc.cnt DESC, fc.last_reacted_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'top_given_reaction', gr.cnt::int, gr.emoji, NULL, NULL, NULL, NULL
         FROM given_reactions gr
         ORDER BY gr.cnt DESC, gr.emoji ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'golden_hour', hc.hr::int, hc.cnt::text, NULL, NULL, NULL, NULL
         FROM hour_counts hc
         WHERE (SELECT count(*) FROM source) >= 3
         ORDER BY hc.cnt DESC, hc.hr ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'roll_mvp', rmc.cnt::int, u.username, NULL, NULL, NULL, rmc.shooter_id
         FROM roll_mvp_counts rmc
         JOIN public.users u ON u.id = rmc.shooter_id
         ORDER BY rmc.cnt DESC, u.username ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'longest_gap', gep.gap_days::int, NULL, gep.photo_id, gep.display_path, gep.post_id, NULL
         FROM gap_ending_photo gep
         WHERE gep.gap_days >= 3)
    ),
    owner_pick AS (
        SELECT chapter_public_stats FROM public.users WHERE id = p_profile_id
    )
    SELECT st.stat_key, st.value_int, st.value_text, st.photo_id, st.photo_thumb_path, st.post_id, st.user_id
    FROM stats st
    WHERE auth.uid() = p_profile_id
       OR EXISTS (
            SELECT 1 FROM owner_pick op
            WHERE COALESCE(array_length(op.chapter_public_stats, 1), 0) = 0
               OR st.stat_key = ANY(op.chapter_public_stats)
          );
$function$;

-- Folded in from supabase/migrations/2026-09-13_nightly_numbers.sql (applied 2026-09-13).
-- The nightly numbers (2026-09-13): one JSON of the counts that matter, read by the
-- .github/workflows/nightly-numbers.yml job with the service key, appended as one line a day to
-- docs/NUMBERS.md. Service role only, like r2_watch_numbers. Every number here is a day-bucket
-- count or a row count; nothing personal leaves the database.
CREATE OR REPLACE FUNCTION public.nightly_numbers()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH ny AS (SELECT (NOW() AT TIME ZONE 'America/New_York')::date AS today)
SELECT jsonb_build_object(
    'day', (SELECT (today - 1)::text FROM ny),
    'accounts', (SELECT COUNT(*) FROM public.users WHERE username <> 'applereview'),
    'new_accounts', (SELECT COUNT(*) FROM public.users u, ny WHERE (u.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'openers', (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day = ny.today - 1),
    'openers_7d_avg', (SELECT ROUND(AVG(n)) FROM (SELECT day, COUNT(DISTINCT user_id) n FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day >= ny.today - 7 AND e.day < ny.today GROUP BY day) d),
    'shooters', (SELECT COUNT(DISTINCT user_id) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'photos', (SELECT COUNT(*) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'posts', (SELECT COUNT(*) FROM public.posts p, ny WHERE (p.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reactions', (SELECT COUNT(*) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'comments', (SELECT COUNT(*) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'follows', (SELECT COUNT(*) FROM public.follows f, ny WHERE (f.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'rolls_created', (SELECT COUNT(*) FROM public.rolls r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reveals_watched', (SELECT COUNT(*) FROM public.roll_reveal_views v, ny WHERE (v.viewed_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'invites_redeemed', (SELECT COUNT(*) FROM public.allowed_emails a, ny WHERE (a.added_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'founding_left', (SELECT 100 - COUNT(*) FROM public.users WHERE signup_ordinal IS NOT NULL AND username <> 'applereview'),
    'photos_missing_renditions_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour' AND (p.thumb_path IS NULL OR p.feed_path IS NULL)),
    'photos_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour'),
    'develop_pushes_unsent_over_1h', (SELECT COUNT(DISTINCT roll_id) FROM public.photos WHERE roll_id IS NOT NULL AND push_sent = FALSE AND develops_at < NOW() - INTERVAL '1 hour'),
    'push_deliveries_failed_terminal_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE NOT delivered AND attempts >= 3 AND updated_at > NOW() - INTERVAL '1 day'),
    'push_deliveries_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE updated_at > NOW() - INTERVAL '1 day'),
    'cron_failures_24h', (SELECT COUNT(*) FROM cron.job_run_details WHERE status <> 'succeeded' AND start_time > NOW() - INTERVAL '1 day'),
    'edge_non_200_24h', (SELECT COUNT(*) FROM net._http_response WHERE created > NOW() - INTERVAL '1 day' AND status_code <> 200),
    'ops_alerts_unsent', (SELECT COUNT(*) FROM public.ops_alerts WHERE NOT push_sent),
    'crash_rows_24h', (SELECT COUNT(*) FROM public.crash_diagnostics WHERE kind IN ('crash','hang') AND created_at > NOW() - INTERVAL '1 day'),
    'reports_open', (SELECT (SELECT COUNT(*) FROM public.photo_reports WHERE NOT push_sent) + (SELECT COUNT(*) FROM public.user_reports WHERE NOT push_sent)),
    'db_mb', (SELECT ROUND(pg_database_size(current_database()) / 1048576.0)),
    'storage_gb', (SELECT ROUND(COALESCE(SUM((metadata->>'size')::bigint), 0) / 1073741824.0, 2) FROM storage.objects WHERE bucket_id = 'photos')
);
$$;
REVOKE ALL ON FUNCTION public.nightly_numbers() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nightly_numbers() TO service_role;

-- The job's way to wake the owner: one ops_alerts row, which the social push turns into a push.
CREATE OR REPLACE FUNCTION public.raise_ops_alert(p_source TEXT, p_detail TEXT)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    INSERT INTO public.ops_alerts (source, detail) VALUES (p_source, LEFT(p_detail, 500));
$$;
REVOKE ALL ON FUNCTION public.raise_ops_alert(TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.raise_ops_alert(TEXT, TEXT) TO service_role;

-- Folded in from supabase/migrations/2026-09-14_audit3_measurement.sql (applied 2026-09-13).
-- Measurement fixes from the everyday-sharing audit (docs/EVERYDAY_SOCIAL_AUDIT_AND_PLAN_2026-09-13.md,
-- A3's metadata gap and A9), 2026-09-14.
--
-- 1. get_suggested_emoji's posted-photo branch asks the follower rule, the same as every other
--    post read since 2026-09-13. Without it a caller holding a photo id could read the suggested
--    emoji for a post it cannot open. Metadata, not bytes, but the boundary should be one rule.
CREATE OR REPLACE FUNCTION public.get_suggested_emoji(p_photo_ids UUID[])
RETURNS TABLE (photo_id UUID, suggested_emoji TEXT[])
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT s.photo_id, s.suggested_emoji
    FROM public.photo_suggested_emoji s
    JOIN public.photos p ON p.id = s.photo_id
    WHERE s.photo_id = ANY(p_photo_ids)
      AND NOT p.hidden
      AND (
            p.user_id = auth.uid()
            OR (
                p.roll_id IS NOT NULL
                AND public.is_roll_member(p.roll_id)
                AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)
                AND p.develops_at <= now()
              )
            OR EXISTS (
                SELECT 1 FROM public.posts po
                WHERE po.photo_id = p.id
                  AND NOT po.hidden
                  AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
                  AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
                  AND public.post_visible_to(auth.uid(), po.id, po.user_id)
              )
          );
$$;

-- 2. "People who posted and never got a response" only looked at posts older than a day, so
--    someone with one stale unanswered post and a fresh answered one was counted as never
--    answered. Now: has at least one aged post, and none of their posts (any age) was answered.
CREATE OR REPLACE FUNCTION public.first_response_stats(p_since DATE)
RETURNS TABLE (measure TEXT, value TEXT)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH posts AS (
    SELECT p.id, p.user_id, p.created_at FROM public.posts p
    WHERE p.created_at >= p_since AND NOT p.hidden
),
first_resp AS (
    SELECT p.id, p.user_id, p.created_at,
           (SELECT MIN(t) FROM (
               SELECT r.created_at AS t FROM public.post_reactions r WHERE r.post_id = p.id AND r.user_id <> p.user_id
               UNION ALL SELECT k.created_at FROM public.post_comments k WHERE k.post_id = p.id AND k.user_id <> p.user_id
           ) x) AS responded_at
    FROM posts p
),
answered AS (SELECT * FROM first_resp WHERE responded_at IS NOT NULL),
aged AS (SELECT * FROM first_resp WHERE created_at < NOW() - INTERVAL '1 day'),
never AS (
    SELECT user_id FROM first_resp GROUP BY user_id
    HAVING COUNT(responded_at) = 0 AND COUNT(*) FILTER (WHERE created_at < NOW() - INTERVAL '1 day') > 0
)
SELECT 'posts since', COUNT(*)::text FROM posts
UNION ALL SELECT 'posts answered', COUNT(*)::text FROM answered
UNION ALL SELECT 'median minutes to first response', ROUND(EXTRACT(EPOCH FROM PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY responded_at - created_at)) / 60)::text FROM answered
UNION ALL SELECT 'answered within an hour', COUNT(*)::text FROM answered WHERE responded_at - created_at <= INTERVAL '1 hour'
UNION ALL SELECT 'answered within a day', COUNT(*)::text FROM answered WHERE responded_at - created_at <= INTERVAL '1 day'
UNION ALL SELECT 'posts older than a day with no response', COUNT(*)::text FROM aged WHERE responded_at IS NULL
UNION ALL SELECT 'people who posted', COUNT(DISTINCT user_id)::text FROM posts
UNION ALL SELECT 'people who posted and never got a response', COUNT(*)::text FROM never
UNION ALL SELECT 'never answered, by username', COALESCE(STRING_AGG(u.username, ', ' ORDER BY u.username), '-') FROM never n JOIN public.users u ON u.id = n.user_id;
$$;

-- 3. The primary product outcome the audit proposed: pairs of people who each reacted to or
--    commented on the other's photos inside a rolling window. Personal posts and roll photos
--    are counted separately (a roll makes reciprocity cheap; a page does not) and the combined
--    number is a distinct-pair union, not a sum. Never a visible score: it is how the owner
--    knows whether people are connecting, not something the app shows anyone.
--
--   select * from public.reciprocal_pairs_detail(7);   -- posts / rolls / either
--   select public.reciprocal_pairs(7);                  -- the 'either' count alone
CREATE OR REPLACE FUNCTION public.reciprocal_pairs_detail(p_days INT)
RETURNS TABLE (context TEXT, pairs BIGINT)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH post_edges AS (
    SELECT DISTINCT r.user_id AS a, po.user_id AS b FROM public.post_reactions r JOIN public.posts po ON po.id = r.post_id
    WHERE r.created_at > NOW() - (p_days || ' days')::interval AND r.user_id <> po.user_id
    UNION
    SELECT DISTINCT k.user_id, po.user_id FROM public.post_comments k JOIN public.posts po ON po.id = k.post_id
    WHERE k.created_at > NOW() - (p_days || ' days')::interval AND k.user_id <> po.user_id
),
roll_edges AS (
    SELECT DISTINCT r.user_id AS a, ph.user_id AS b FROM public.photo_reactions r JOIN public.photos ph ON ph.id = r.photo_id
    WHERE r.created_at > NOW() - (p_days || ' days')::interval AND r.user_id <> ph.user_id
    UNION
    SELECT DISTINCT k.user_id, ph.user_id FROM public.photo_comments k JOIN public.photos ph ON ph.id = k.photo_id
    WHERE k.created_at > NOW() - (p_days || ' days')::interval AND k.user_id <> ph.user_id
),
post_pairs AS (SELECT LEAST(e.a, e.b) x, GREATEST(e.a, e.b) y FROM post_edges e JOIN post_edges o ON o.a = e.b AND o.b = e.a WHERE e.a < e.b),
roll_pairs AS (SELECT LEAST(e.a, e.b) x, GREATEST(e.a, e.b) y FROM roll_edges e JOIN roll_edges o ON o.a = e.b AND o.b = e.a WHERE e.a < e.b)
SELECT 'posts', COUNT(*) FROM post_pairs
UNION ALL SELECT 'rolls', COUNT(*) FROM roll_pairs
UNION ALL SELECT 'either', COUNT(*) FROM (SELECT x, y FROM post_pairs UNION SELECT x, y FROM roll_pairs) u;
$$;
REVOKE ALL ON FUNCTION public.reciprocal_pairs_detail(INT) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.reciprocal_pairs(p_days INT)
RETURNS BIGINT
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
    SELECT pairs FROM public.reciprocal_pairs_detail(p_days) WHERE context = 'either';
$$;
REVOKE ALL ON FUNCTION public.reciprocal_pairs(INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reciprocal_pairs(INT) TO service_role;

-- 5. The trailing-week opener average counted only days that had an opener; a day with none
--    was skipped instead of counted as zero. generate_series pins it to seven days.
CREATE OR REPLACE FUNCTION public.nightly_numbers()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH ny AS (SELECT (NOW() AT TIME ZONE 'America/New_York')::date AS today)
SELECT jsonb_build_object(
    'day', (SELECT (today - 1)::text FROM ny),
    'accounts', (SELECT COUNT(*) FROM public.users WHERE username <> 'applereview'),
    'new_accounts', (SELECT COUNT(*) FROM public.users u, ny WHERE (u.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'openers', (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day = ny.today - 1),
    'openers_7d_avg', (SELECT ROUND(AVG(n)) FROM (
        SELECT d, (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e WHERE e.event = 'app_open' AND e.day = d) n
        FROM ny, generate_series(ny.today - 7, ny.today - 1, INTERVAL '1 day') d) x),
    'shooters', (SELECT COUNT(DISTINCT user_id) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'photos', (SELECT COUNT(*) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'posts', (SELECT COUNT(*) FROM public.posts p, ny WHERE (p.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reactions', (SELECT COUNT(*) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'comments', (SELECT COUNT(*) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'follows', (SELECT COUNT(*) FROM public.follows f, ny WHERE (f.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'rolls_created', (SELECT COUNT(*) FROM public.rolls r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reveals_watched', (SELECT COUNT(*) FROM public.roll_reveal_views v, ny WHERE (v.viewed_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'invites_redeemed', (SELECT COUNT(*) FROM public.allowed_emails a, ny WHERE (a.added_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reciprocal_pairs_7d', (SELECT public.reciprocal_pairs(7)),
    'founding_left', (SELECT 100 - COUNT(*) FROM public.users WHERE signup_ordinal IS NOT NULL AND username <> 'applereview'),
    'photos_missing_renditions_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour' AND (p.thumb_path IS NULL OR p.feed_path IS NULL)),
    'photos_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour'),
    'develop_pushes_unsent_over_1h', (SELECT COUNT(DISTINCT roll_id) FROM public.photos WHERE roll_id IS NOT NULL AND push_sent = FALSE AND develops_at < NOW() - INTERVAL '1 hour'),
    'push_deliveries_failed_terminal_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE NOT delivered AND attempts >= 3 AND updated_at > NOW() - INTERVAL '1 day'),
    'push_deliveries_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE updated_at > NOW() - INTERVAL '1 day'),
    'cron_failures_24h', (SELECT COUNT(*) FROM cron.job_run_details WHERE status <> 'succeeded' AND start_time > NOW() - INTERVAL '1 day'),
    'edge_non_200_24h', (SELECT COUNT(*) FROM net._http_response WHERE created > NOW() - INTERVAL '1 day' AND status_code <> 200),
    'ops_alerts_unsent', (SELECT COUNT(*) FROM public.ops_alerts WHERE NOT push_sent),
    'crash_rows_24h', (SELECT COUNT(*) FROM public.crash_diagnostics WHERE kind IN ('crash','hang') AND created_at > NOW() - INTERVAL '1 day'),
    'reports_unnotified', (SELECT (SELECT COUNT(*) FROM public.photo_reports WHERE NOT push_sent) + (SELECT COUNT(*) FROM public.user_reports WHERE NOT push_sent)),
    'db_mb', (SELECT ROUND(pg_database_size(current_database()) / 1048576.0)),
    'storage_gb', (SELECT ROUND(COALESCE(SUM((metadata->>'size')::bigint), 0) / 1073741824.0, 2) FROM storage.objects WHERE bucket_id = 'photos')
);
$$;

-- Folded in from supabase/migrations/2026-09-15_post_release_ops.sql (applied 2026-09-15).
-- Post-1.5.3 ops fixes (2026-09-15).
--
-- 1. pg_net keeps responses for 6 hours (pg_net.ttl is a sighup parameter Supabase does not
--    let us change), so every "24h" counter the nightly numbers read from net._http_response was
--    really a 6-hour window, and a run GitHub delayed past the morning saw a different day than
--    the one it named. An hourly cron copies the rows worth keeping (anything not 200/204,
--    timeouts included) into a small ledger the counters read instead. Two weeks kept.
CREATE TABLE IF NOT EXISTS public.edge_response_log (
    id          BIGINT PRIMARY KEY,
    created     TIMESTAMPTZ NOT NULL,
    status_code INT,
    error_msg   TEXT,
    content     TEXT
);
ALTER TABLE public.edge_response_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.edge_response_log FROM PUBLIC, anon, authenticated;
CREATE INDEX IF NOT EXISTS edge_response_log_created_idx ON public.edge_response_log (created);

CREATE OR REPLACE FUNCTION public.copy_edge_failures()
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE n INT;
BEGIN
    INSERT INTO public.edge_response_log (id, created, status_code, error_msg, content)
    SELECT r.id, r.created, r.status_code, r.error_msg, LEFT(r.content::text, 300)
    FROM net._http_response r
    WHERE (r.status_code IS NULL OR r.status_code NOT IN (200, 204))
      AND r.id > COALESCE((SELECT MAX(id) FROM public.edge_response_log), 0)
    ON CONFLICT (id) DO NOTHING;
    GET DIAGNOSTICS n = ROW_COUNT;
    DELETE FROM public.edge_response_log WHERE created < NOW() - INTERVAL '14 days';
    RETURN n;
END;
$$;
REVOKE ALL ON FUNCTION public.copy_edge_failures() FROM PUBLIC, anon, authenticated;
SELECT cron.schedule('flim-edge-ledger', '40 * * * *', $$SELECT public.copy_edge_failures()$$);

-- 2. Timeouts are a null status_code, which "status_code <> 200" never counted. Counted on
--    their own, from the ledger: a timeout is pg_net giving up on the reply (the function keeps running; the
--    social push can take 200s when it has work), so it is a number to watch, not an alert.
CREATE OR REPLACE FUNCTION public.nightly_numbers()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH ny AS (SELECT (NOW() AT TIME ZONE 'America/New_York')::date AS today)
SELECT jsonb_build_object(
    'day', (SELECT (today - 1)::text FROM ny),
    'accounts', (SELECT COUNT(*) FROM public.users WHERE username <> 'applereview'),
    'new_accounts', (SELECT COUNT(*) FROM public.users u, ny WHERE (u.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'openers', (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day = ny.today - 1),
    'openers_7d_avg', (SELECT ROUND(AVG(n)) FROM (
        SELECT d, (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e WHERE e.event = 'app_open' AND e.day = d) n
        FROM ny, generate_series(ny.today - 7, ny.today - 1, INTERVAL '1 day') d) x),
    'shooters', (SELECT COUNT(DISTINCT user_id) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'photos', (SELECT COUNT(*) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'posts', (SELECT COUNT(*) FROM public.posts p, ny WHERE (p.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reactions', (SELECT COUNT(*) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'comments', (SELECT COUNT(*) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'follows', (SELECT COUNT(*) FROM public.follows f, ny WHERE (f.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'rolls_created', (SELECT COUNT(*) FROM public.rolls r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reveals_watched', (SELECT COUNT(*) FROM public.roll_reveal_views v, ny WHERE (v.viewed_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'invites_redeemed', (SELECT COUNT(*) FROM public.allowed_emails a, ny WHERE (a.added_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reciprocal_pairs_7d', (SELECT public.reciprocal_pairs(7)),
    'founding_left', (SELECT 100 - COUNT(*) FROM public.users WHERE signup_ordinal IS NOT NULL AND username <> 'applereview'),
    'photos_missing_renditions_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour' AND (p.thumb_path IS NULL OR p.feed_path IS NULL)),
    'photos_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour'),
    'develop_pushes_unsent_over_1h', (SELECT COUNT(DISTINCT roll_id) FROM public.photos WHERE roll_id IS NOT NULL AND push_sent = FALSE AND develops_at < NOW() - INTERVAL '1 hour'),
    'push_deliveries_failed_terminal_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE NOT delivered AND attempts >= 3 AND updated_at > NOW() - INTERVAL '1 day'),
    'push_deliveries_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE updated_at > NOW() - INTERVAL '1 day'),
    'cron_failures_24h', (SELECT COUNT(*) FROM cron.job_run_details WHERE status <> 'succeeded' AND start_time > NOW() - INTERVAL '1 day'),
    'edge_non_200_24h', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '1 day' AND status_code IS NOT NULL),
    'edge_timeouts_24h', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '1 day' AND status_code IS NULL),
    'ops_alerts_unsent', (SELECT COUNT(*) FROM public.ops_alerts WHERE NOT push_sent),
    'crash_rows_24h', (SELECT COUNT(*) FROM public.crash_diagnostics WHERE kind IN ('crash','hang') AND created_at > NOW() - INTERVAL '1 day'),
    'reports_unnotified', (SELECT (SELECT COUNT(*) FROM public.photo_reports WHERE NOT push_sent) + (SELECT COUNT(*) FROM public.user_reports WHERE NOT push_sent)),
    'db_mb', (SELECT ROUND(pg_database_size(current_database()) / 1048576.0)),
    'storage_gb', (SELECT ROUND(COALESCE(SUM((metadata->>'size')::bigint), 0) / 1073741824.0, 2) FROM storage.objects WHERE bucket_id = 'photos')
);
$$;

-- Folded in from supabase/migrations/2026-09-15_pi_hooks.sql (the owner's file; applied 2026-09-15).
-- Real-time event hooks to the owner's Raspberry Pi (see docs/ROUTINES.md).
-- On INSERT into a few tables, POST the row to https://hooks.flim-app.com/supabase via pg_net.
-- The shared secret is NOT in this file: it lives in one row of private.pi_hook_settings, inserted by
-- hand in the SQL editor (see the bottom). With no secret row, the triggers are no-ops.
--
-- Idempotent. Mirrors what was first applied by hand on 2026-09-14 (which put the secret inline in
-- the function body); this version replaces that function.

create extension if not exists pg_net;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.pi_hook_settings (
    key   text primary key,
    value text not null
);
revoke all on private.pi_hook_settings from public, anon, authenticated;
alter table private.pi_hook_settings enable row level security;   -- belt and braces; the schema is not API-exposed

create or replace function public.pi_hook_notify()
returns trigger
language plpgsql
security definer
set search_path = public, private, net
as $$
declare
  secret text;
  target text;
begin
  select value into secret from private.pi_hook_settings where key = 'secret';
  select value into target from private.pi_hook_settings where key = 'url';
  if secret is null then
    return NEW;   -- not configured on this database (e.g. the bootstrap test schema)
  end if;
  perform net.http_post(
    url     := coalesce(target, 'https://hooks.flim-app.com/supabase'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'X-Hook-Secret', secret),
    body    := jsonb_build_object(
                 'type', TG_OP, 'table', TG_TABLE_NAME, 'schema', TG_TABLE_SCHEMA,
                 'record', to_jsonb(NEW), 'old_record', null),
    timeout_milliseconds := 5000);
  return NEW;
end $$;

revoke all on function public.pi_hook_notify() from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['crash_diagnostics','ops_alerts','user_reports','users','activation_events'] loop
    execute format('drop trigger if exists pi_hook_%1$s on public.%1$s', t);
    execute format('create trigger pi_hook_%1$s after insert on public.%1$s for each row execute function public.pi_hook_notify()', t);
  end loop;
end $$;

-- One-time, by hand, production only (NOT in this file, NOT in the repo):
--   insert into private.pi_hook_settings (key, value) values ('secret', '<from ~/.ssh/pi-hooks-secret on the Mac>')
--     on conflict (key) do update set value = excluded.value;
-- Verify: select tgname, tgrelid::regclass from pg_trigger where tgname like 'pi_hook_%';   -- 5 rows

-- Folded in from supabase/migrations/2026-09-16_post_seen.sql (applied 2026-09-16).
-- Feed seen-marks follow the account (2026-09-16, owner's ask after a reinstall showed "16 shots
-- from 8 friends" he had already read). Until now the marks were device-only by design; they
-- now also live here, one row per (person, post), readable and writable ONLY by that person.
-- The author of a post can never learn who reached it: there is no SELECT path for anyone but
-- the viewer, and nothing aggregates this table. Written in small batches by the client, read
-- once at sign-in to seed a fresh install. Rows go with the post or the account.
CREATE TABLE IF NOT EXISTS public.post_seen (
    user_id  uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    post_id  uuid NOT NULL REFERENCES public.posts(id) ON DELETE CASCADE,
    seen_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, post_id)
);
ALTER TABLE public.post_seen ENABLE ROW LEVEL SECURITY;
CREATE INDEX IF NOT EXISTS post_seen_user_seen_idx ON public.post_seen (user_id, seen_at DESC);

DROP POLICY IF EXISTS "post_seen: own rows" ON public.post_seen;
CREATE POLICY "post_seen: own rows"
    ON public.post_seen FOR SELECT TO authenticated
    USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "post_seen: record own" ON public.post_seen;
CREATE POLICY "post_seen: record own"
    ON public.post_seen FOR INSERT TO authenticated
    WITH CHECK (auth.uid() = user_id);

REVOKE ALL ON public.post_seen FROM PUBLIC, anon;
GRANT SELECT, INSERT ON public.post_seen TO authenticated;
-- Folded in from supabase/migrations/2026-09-15_invite_preview_kind.sql (applied 2026-09-15).
-- invite_preview says what KIND of code it resolved (2026-09-15, v2 batch 4): 'personal' (a
-- person's own code), 'campaign' (a time-boxed cohort code, whose "inviter" is whoever made it
-- but who did not invite this person in particular), or 'roll'. Additive fifth column; older
-- clients decode by name and never see it. The client uses it to give a campaign arrival the
-- honest first visit: nobody knows them yet, so Find friends opens first.
DROP FUNCTION IF EXISTS public.invite_preview(text);
CREATE OR REPLACE FUNCTION public.invite_preview(p_code text)
 RETURNS TABLE(inviter_id uuid, username text, display_name text, roll_name text, kind text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_code TEXT := UPPER(TRIM(p_code));
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;
    PERFORM public.bump_invite_rate('global', 300);
    PERFORM public.bump_invite_rate('preview:code:' || v_code, 40);
    RETURN QUERY
    SELECT u.id, u.username, u.display_name, NULL::TEXT, 'personal'::TEXT
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    UNION ALL
    SELECT u.id, u.username, u.display_name, NULL::TEXT, 'campaign'::TEXT
    FROM public.invite_campaigns c
    JOIN public.users u ON u.id = c.inviter_id
    WHERE c.code = v_code
      AND NOW() >= c.valid_from AND NOW() < c.valid_until
      AND (c.max_uses IS NULL OR c.uses < c.max_uses)
    UNION ALL
    SELECT u.id, u.username, u.display_name, r.name, 'roll'::TEXT
    FROM public.rolls r
    JOIN public.users u ON u.id = r.created_by
    WHERE r.invite_code = v_code
      AND NOT public.is_roll_developed(r.id)
    LIMIT 1;
END;
$function$;
REVOKE ALL ON FUNCTION public.invite_preview(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_preview(text) TO anon, authenticated;

-- Folded in from supabase/migrations/2026-08-21_client_versions.sql (applied 2026-08-21; found missing by the 2026-09-18 audit).
-- ============================================================
-- Migration: per-user client version (client_versions table,
-- report_client_version RPC, admin_versions dashboard RPC).
-- Paste into Supabase Dashboard -> SQL Editor and run. Safe to re-run.
-- Requires 2026-08-07_admin_dashboard.sql (public.is_owner()).
-- ⚠️ run this BEFORE releasing the Swift client that calls
--    report_client_version (the client call is try?-swallowed, so nothing
--    breaks either way, but rows only start appearing once this is live).
--
-- WHY: "how many users are on the latest version" was unanswerable on
-- 2026-08-21, the day after 1.4.2 released. The only tables carrying
-- app_version were crash_diagnostics and feedback, both biased slivers.
-- App Store Connect's version analytics cover only the ~third of users who
-- opted into sharing, and lag a day. One row per user, overwritten on every
-- launch, is a census instead of a sample.
--
-- PRIVACY: one current version string per account, no history. Which version
-- someone runs is already collected (linked to identity) by every crash row
-- and feedback row; this adds no new category to the nutrition label
-- (Usage Data > Product Interaction / Diagnostics, already declared).
-- Deliberately NOT an event stream and deliberately no per-day history:
-- the question is "who is behind today", never "when did they update".
-- ============================================================

-- ------------------------------------------------------------
-- 1. The table. One row per user, latest wins. `build` kept beside
--    `version` because TestFlight testers all share a version string and
--    differ only by build, and the dashboard should say so.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.client_versions (
    user_id    UUID NOT NULL PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
    version    TEXT NOT NULL,
    build      TEXT,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ------------------------------------------------------------
-- 2. RLS. Same posture as usage_events: owner-read, and deliberately NO
--    insert/update policy for authenticated. The only writer is the
--    SECURITY DEFINER function below, so a client cannot claim a version
--    it is not running (harmless-looking, but a forged "everyone updated"
--    would hide a broken rollout).
-- ------------------------------------------------------------
ALTER TABLE public.client_versions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "client_versions: owner reads" ON public.client_versions;
CREATE POLICY "client_versions: owner reads"
    ON public.client_versions FOR SELECT TO authenticated
    USING (public.is_owner());

-- ------------------------------------------------------------
-- 3. report_client_version. Same carelessness contract as log_usage_event:
--    no-ops when signed out, fire on every launch, the upsert makes repeats
--    free. Length caps reject junk without ever failing the app (the client
--    call is try?-swallowed anyway).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.report_client_version(p_version TEXT, p_build TEXT DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN;
    END IF;
    IF p_version IS NULL OR length(p_version) = 0 OR length(p_version) > 32
       OR length(COALESCE(p_build, '')) > 32 THEN
        RETURN;
    END IF;

    INSERT INTO public.client_versions (user_id, version, build, updated_at)
    VALUES (auth.uid(), p_version, p_build, now())
    ON CONFLICT (user_id)
    DO UPDATE SET version = EXCLUDED.version,
                  build   = EXCLUDED.build,
                  updated_at = now();
END;
$$;

REVOKE ALL ON FUNCTION public.report_client_version(TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.report_client_version(TEXT, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.report_client_version(TEXT, TEXT) TO authenticated;

-- ------------------------------------------------------------
-- 4. admin_versions, for the dashboard's Versions panel. Owner-gated like
--    every admin_* function: the gate is repeated here, never assumed.
--    `unreported` is the honest bucket: accounts that have not yet opened a
--    build that reports (or have not opened the app at all since this
--    shipped). It stays large at first and drains as people update; reading
--    it as "on an old version" is wrong for the first weeks.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_versions()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH gate AS (SELECT public.is_owner() AS ok)
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'accounts', (SELECT count(*) FROM public.users),
    'reported', (SELECT count(*) FROM public.client_versions),
    'unreported', (SELECT count(*) FROM public.users u
                    WHERE NOT EXISTS (SELECT 1 FROM public.client_versions c
                                       WHERE c.user_id = u.id)),
    'versions', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'version', v.version,
               'users', v.users,
               'builds', v.builds,
               'last_seen', v.last_seen
             ) ORDER BY v.users DESC, v.version DESC), '[]'::jsonb)
      FROM (
        SELECT version,
               count(*) AS users,
               string_agg(DISTINCT COALESCE(build, '?'), ', ' ORDER BY COALESCE(build, '?')) AS builds,
               max(updated_at) AS last_seen
        FROM public.client_versions
        GROUP BY version
      ) v
    )
  ) ELSE NULL END;
$$;

REVOKE ALL ON FUNCTION public.admin_versions() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_versions() FROM anon;
GRANT EXECUTE ON FUNCTION public.admin_versions() TO authenticated;

-- ------------------------------------------------------------
-- 5. No backfill. Nothing has ever recorded a per-user version, so the
--    table starts empty and fills as reporting clients launch. The first
--    honest read of "who is behind" is roughly a week after the first
--    reporting build reaches the App Store.
-- ------------------------------------------------------------

-- Folded in from supabase/migrations/2026-09-16_admin_versions_active_unreported.sql (applied 2026-09-16).
-- The version census tells "not yet reported" apart from "active on a build too old to report"
-- (2026-09-16). An account with no client_versions row but a reaction, comment, post or photo in
-- the last 30 days is running something older than 1.4.3 (the census shipped 2026-08-21) with
-- automatic updates off; one such account had left 35 reactions while every panel called it
-- dark. Named, because the fix is a text message from the owner, not a push.
CREATE OR REPLACE FUNCTION public.admin_versions()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH gate AS (SELECT public.is_owner() AS ok),
  unreported AS (
    SELECT u.id, u.username,
           GREATEST(
             (SELECT max(created_at) FROM public.post_reactions r WHERE r.user_id = u.id),
             (SELECT max(created_at) FROM public.post_comments c WHERE c.user_id = u.id),
             (SELECT max(created_at) FROM public.posts p WHERE p.user_id = u.id),
             (SELECT max(taken_at) FROM public.photos ph WHERE ph.user_id = u.id)
           ) AS last_activity
    FROM public.users u
    WHERE NOT EXISTS (SELECT 1 FROM public.client_versions c WHERE c.user_id = u.id)
  )
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'accounts', (SELECT count(*) FROM public.users),
    'reported', (SELECT count(*) FROM public.client_versions),
    'unreported', (SELECT count(*) FROM unreported),
    'unreported_active', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('username', username, 'last_activity', last_activity)
                                ORDER BY last_activity DESC), '[]'::jsonb)
      FROM unreported WHERE last_activity > now() - interval '30 days'),
    'versions', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'version', v.version,
               'users', v.users,
               'builds', v.builds,
               'last_seen', v.last_seen
             ) ORDER BY v.users DESC, v.version DESC), '[]'::jsonb)
      FROM (
        SELECT version,
               count(*) AS users,
               string_agg(DISTINCT COALESCE(build, '?'), ', ' ORDER BY COALESCE(build, '?')) AS builds,
               max(updated_at) AS last_seen
        FROM public.client_versions
        GROUP BY version
      ) v
    )
  ) ELSE NULL END;
$function$;

-- Folded in from supabase/migrations/2026-09-17_feed_unseen_count.sql (applied 2026-09-17).
-- The feed header's count, from the server (2026-09-17). The client's ledger counted only the
-- posts it had loaded, so "5 shots from 1 friend" grew to 18 as pages arrived. This counts the
-- whole seven-day window in one query: posts by people you follow (posts RLS applies, this is
-- SECURITY INVOKER), not your own, minus the ones your account has reached (post_seen). The
-- client uploads any device-only marks before asking, so the two agree.
CREATE OR REPLACE FUNCTION public.feed_unseen_count()
RETURNS TABLE (shots BIGINT, friends BIGINT)
LANGUAGE sql
SECURITY INVOKER
STABLE
SET search_path = public
AS $$
    SELECT COUNT(*)::bigint, COUNT(DISTINCT p.user_id)::bigint
    FROM public.posts p
    WHERE p.user_id <> auth.uid()
      AND p.created_at > NOW() - INTERVAL '7 days'
      AND EXISTS (SELECT 1 FROM public.follows f WHERE f.follower_id = auth.uid() AND f.following_id = p.user_id)
      AND NOT EXISTS (SELECT 1 FROM public.post_seen s WHERE s.user_id = auth.uid() AND s.post_id = p.id);
$$;
REVOKE ALL ON FUNCTION public.feed_unseen_count() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.feed_unseen_count() TO authenticated;

-- Folded in from supabase/migrations/2026-09-17_bali26_cohort.sql (applied 2026-09-17).
-- BALI26 (2026-09-17): the cohort code on the Bali promo card. 24 seats, one week, attributed
-- to the owner, so an arrival follows him and, on 1.5.4, lands on Find friends. 24 rather than
-- the 29 Founding spots left, the owner's number: the card says "Next cohort, 24 seats", and a
-- code that fills is the honest scarcity the Founding 100 badge already carries.
-- SELECT from users rather than VALUES, so a fresh bootstrap (no owner row) inserts nothing
-- instead of failing the foreign key.
-- valid_from is the fixed start, not NOW(): once the code ended, NOW() fell after valid_until and
-- the CHECK failed before ON CONFLICT could skip the row, stopping a schema.sql rerun here.
INSERT INTO public.invite_campaigns (code, inviter_id, valid_from, valid_until, max_uses, note)
SELECT 'BALI26', u.id, timestamptz '2026-09-17 00:00 America/New_York', timestamptz '2026-09-25 00:00 America/New_York', 24,
       'Bali promo cohort, 2026-09-17 through 2026-09-24, 24 seats, attributed to the owner'
FROM public.users u WHERE u.id = 'f43287d4-f239-415b-af45-650bbee62e83'
ON CONFLICT (code) DO NOTHING;

-- Folded from production on 2026-09-18 (database boundary audit): fourteen functions and one table
-- that lived only in dated migrations, so a fresh bootstrap lacked the admin dashboard, the darkroom
-- month RPCs, the version census writer and the one-shot push ledger. Definitions are
-- pg_get_functiondef output; grants restated from production's routine_privileges.
CREATE TABLE IF NOT EXISTS public.one_shot_push (
    campaign text NOT NULL,
    user_id uuid NOT NULL,
    claimed_at timestamptz NOT NULL DEFAULT now(),
    sent_at timestamptz,
    PRIMARY KEY (campaign, user_id),
    FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE
);
ALTER TABLE public.one_shot_push ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.one_shot_push FROM PUBLIC, anon, authenticated;
-- policies in production: []
CREATE OR REPLACE FUNCTION public.account_inventory()
 RETURNS TABLE(photos bigint, rolls_created bigint, posts bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    SELECT
        (SELECT count(*) FROM public.photos WHERE user_id = auth.uid()),
        (SELECT count(*) FROM public.rolls  WHERE created_by = auth.uid()),
        (SELECT count(*) FROM public.posts  WHERE user_id = auth.uid());
$function$;
REVOKE ALL ON FUNCTION public.account_inventory() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.account_inventory() TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_campaigns()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with gate as (select public.is_owner() as ok)
  select case when (select ok from gate) then coalesce((
    select jsonb_agg(jsonb_build_object(
      'campaign', campaign,
      'claimed', claimed,
      'delivered', delivered,
      'first_sent', first_sent,
      -- Did it work: how many of the people contacted have shot since being contacted.
      'shot_after', shot_after
    ) order by first_sent desc)
    from (
      select o.campaign,
             count(*) as claimed,
             count(*) filter (where o.sent_at is not null) as delivered,
             min(o.sent_at) as first_sent,
             count(*) filter (where exists (
               select 1 from public.photos x
                where x.user_id = o.user_id and x.taken_at > o.sent_at)) as shot_after
      from public.one_shot_push o group by o.campaign
    ) t
  ), '[]'::jsonb) else null end;
$function$;
REVOKE ALL ON FUNCTION public.admin_campaigns() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_campaigns() TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_funnel(p_since timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with gate as (select public.is_owner() as ok),
  starts as (
    select event, min(created_at) as first_seen
    from public.activation_events group by event
  ),
  since as (
    select coalesce(
      p_since,
      (select max(first_seen) from starts where first_seen <= now() - interval '7 days'),
      (select min(first_seen) from starts)
    ) as d
  ),
  cohort as (
    select id from auth.users where created_at >= (select d from since)
  ),
  steps(step, ord) as (values
    ('first_launch',1),('onboarding_finished',2),('camera_authorized',3),
    ('camera_ready',4),('shutter_tapped',5),('first_shot',6),
    ('notifications_authorized',7),('roll_joined',8),('post_shared',9),('reveal_watched',10))
  select case when (select ok from gate) then jsonb_build_object(
    'since', (select d from since),
    'cohort_size', (select count(*) from cohort),
    'derived', p_since is null,
    'steps', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'step', s.step, 'ord', s.ord,
               'reached', (select count(distinct a.user_id) from public.activation_events a
                            where a.event = s.step and a.user_id in (select id from cohort)),
               'logging_since', (select first_seen from starts where starts.event = s.step),
               -- False when this step began logging after the cohort started, or has never
               -- logged at all. Its number is then a floor, not a measurement.
               'comparable', coalesce(
                 (select first_seen from starts where starts.event = s.step) <= (select d from since),
                 false)
             ) order by s.ord), '[]'::jsonb)
      from steps s
    )
  ) else null end;
$function$;
REVOKE ALL ON FUNCTION public.admin_funnel(p_since timestamp with time zone) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_funnel(p_since timestamp with time zone) TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_overview()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH gate AS (SELECT public.is_owner() AS ok),
  w AS (
    SELECT now() AS t_now,
           now() - interval '7 days'  AS t0,
           now() - interval '14 days' AS t1,
           (current_date - 7)  AS d0,
           (current_date - 14) AS d1
  )
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'generated_at', (SELECT t_now FROM w),

    'totals', jsonb_build_object(
      'users',     (SELECT count(*) FROM public.users),
      'ever_shot', (SELECT count(DISTINCT user_id) FROM public.photos),
      'photos',    (SELECT count(*) FROM public.photos),
      'rolls',     (SELECT count(*) FROM public.rolls)
    ),

    'week', jsonb_build_object(
      'new_users', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.users, w WHERE created_at >= t0),
        'prev', (SELECT count(*) FROM public.users, w WHERE created_at >= t1 AND created_at < t0)),
      'active_shooters', jsonb_build_object(
        'now',  (SELECT count(DISTINCT user_id) FROM public.photos, w WHERE taken_at >= t0),
        'prev', (SELECT count(DISTINCT user_id) FROM public.photos, w WHERE taken_at >= t1 AND taken_at < t0)),
      'shots', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.photos, w WHERE taken_at >= t0),
        'prev', (SELECT count(*) FROM public.photos, w WHERE taken_at >= t1 AND taken_at < t0)),
      'posts', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.posts, w WHERE created_at >= t0),
        'prev', (SELECT count(*) FROM public.posts, w WHERE created_at >= t1 AND created_at < t0)),
      'reveals', jsonb_build_object(
        'now',  (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events, w
                  WHERE event = 'reveal_watched' AND day >= d0),
        'prev', (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events, w
                  WHERE event = 'reveal_watched' AND day >= d1 AND day < d0)),
      'invites_redeemed', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.allowed_emails, w
                  WHERE note LIKE 'invited_by:%' AND added_at >= t0),
        'prev', (SELECT count(*) FROM public.allowed_emails, w
                  WHERE note LIKE 'invited_by:%' AND added_at >= t1 AND added_at < t0))
    ),

    -- NEW: which surface an invite share came from. All-time volume, since the
    -- question is "does the reveal placement get used at all", not this week only.
    'invite_sources', jsonb_build_object(
      'profile', (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events WHERE event = 'invite_shared_profile'),
      'feed',    (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events WHERE event = 'invite_shared_feed'),
      'reveal',  (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events WHERE event = 'invite_shared_reveal')
    ),

    -- NEW: new users per day, oldest first, last 14 days. A trend strip for the panel.
    'signups_daily', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
               'day', to_char(dd, 'MM-DD'),
               'n',   (SELECT count(*) FROM public.users u
                        WHERE u.created_at >= dd AND u.created_at < dd + interval '1 day'))
             ORDER BY dd), '[]'::jsonb)
      FROM generate_series((current_date - 13)::timestamptz, current_date::timestamptz, interval '1 day') dd
    ),

    'attention', jsonb_build_object(
      'never_asked_notifications', (
        SELECT count(*) FROM public.users u
        WHERE NOT EXISTS (SELECT 1 FROM public.device_tokens d WHERE d.user_id = u.id)
          AND NOT EXISTS (SELECT 1 FROM public.activation_events a
                          WHERE a.user_id = u.id
                            AND a.event IN ('notifications_authorized', 'notifications_denied'))),
      'invite_senders_ever', (
        SELECT count(DISTINCT substring(note FROM 12))
        FROM public.allowed_emails WHERE note LIKE 'invited_by:%'),
      'days_since_last_roll', (
        SELECT floor(extract(epoch FROM now() - max(created_at)) / 86400)::int
        FROM public.rolls)
    )
  ) ELSE NULL END;
$function$;
REVOKE ALL ON FUNCTION public.admin_overview() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_overview() TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_pulse(p_days integer DEFAULT 21)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with gate as (select public.is_owner() as ok),
  days as (
    select generate_series(
      (current_date - (least(greatest(p_days, 1), 90) - 1))::date, current_date, '1 day'
    )::date as d
  )
  select case when (select ok from gate) then coalesce((
    select jsonb_agg(jsonb_build_object(
      'day', days.d,
      'signups', (select count(*) from auth.users u where u.created_at::date = days.d),
      'shots', (select count(*) from public.photos x where x.taken_at::date = days.d),
      'posts', (select count(*) from public.posts po where po.created_at::date = days.d),
      'reactions', (select count(*) from public.post_reactions r where r.created_at::date = days.d),
      'shooters', (select count(distinct x.user_id) from public.photos x where x.taken_at::date = days.d)
    ) order by days.d) from days
  ), '[]'::jsonb) else null end;
$function$;
REVOKE ALL ON FUNCTION public.admin_pulse(p_days integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_pulse(p_days integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_reach()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with gate as (select public.is_owner() as ok),
  people as (
    select u.id,
           exists(select 1 from public.device_tokens d where d.user_id = u.id) as has_token,
           exists(select 1 from public.activation_events a
                   where a.user_id = u.id and a.event = 'notifications_authorized') as said_yes,
           exists(select 1 from public.activation_events a
                   where a.user_id = u.id and a.event = 'notifications_denied') as said_no
    from auth.users u
  )
  select case when (select ok from gate) then jsonb_build_object(
    'accounts', (select count(*) from people),
    'with_token', (select count(*) from people where has_token),
    'authorized', (select count(*) from people where said_yes),
    'denied', (select count(*) from people where said_no and not said_yes),
    -- The actionable bucket. Not a recorded state: it is everyone the prompt never reached.
    'never_asked', (select count(*) from people where not said_yes and not said_no),
    'tokens', (select count(*) from public.device_tokens),
    'newest_token', (select max(updated_at) from public.device_tokens)
  ) else null end;
$function$;
REVOKE ALL ON FUNCTION public.admin_reach() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_reach() TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_retention()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with gate as (select public.is_owner() as ok),
  cohorts as (
    select u.id, date_trunc('week', u.created_at)::date as wk, u.created_at
    from auth.users u
  ),
  acts as (
    select user_id, taken_at as at from public.photos
    union all select user_id, created_at from public.posts
    union all select user_id, created_at from public.post_reactions
  )
  select case when (select ok from gate) then coalesce((
    select jsonb_agg(jsonb_build_object(
      'week', wk,
      'size', size,
      'd1', d1, 'd7', d7, 'd14', d14
    ) order by wk) from (
      select c.wk,
             count(distinct c.id) as size,
             count(distinct c.id) filter (where exists (
               select 1 from acts a where a.user_id = c.id
                 and a.at >= c.created_at + interval '1 day'
                 and a.at <  c.created_at + interval '2 days')) as d1,
             count(distinct c.id) filter (where exists (
               select 1 from acts a where a.user_id = c.id
                 and a.at >= c.created_at + interval '7 days'
                 and a.at <  c.created_at + interval '8 days')) as d7,
             count(distinct c.id) filter (where exists (
               select 1 from acts a where a.user_id = c.id
                 and a.at >= c.created_at + interval '14 days'
                 and a.at <  c.created_at + interval '15 days')) as d14
      from cohorts c group by c.wk
    ) t
  ), '[]'::jsonb) else null end;
$function$;
REVOKE ALL ON FUNCTION public.admin_retention() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_retention() TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_storage()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with gate as (select public.is_owner() as ok)
  select case when (select ok from gate) then jsonb_build_object(
    'photos', (select count(*) from public.photos),
    'photos_7d', (select count(*) from public.photos where taken_at > now() - interval '7 days'),
    'missing_thumb', (select count(*) from public.photos where thumb_path is null),
    'missing_feed', (select count(*) from public.photos where feed_path is null),
    'posts', (select count(*) from public.posts),
    'reactions', (select count(*) from public.post_reactions),
    'comments', (select count(*) from public.post_comments),
    'rolls', (select count(*) from public.rolls),
    'rolls_developing', (select count(*) from public.rolls
                          where created_at + interval '12 hours' > now()),
    'storage_bytes', (select coalesce(sum((metadata->>'size')::bigint), 0)
                        from storage.objects where bucket_id = 'photos'),
    'storage_bytes_14d', (select coalesce(sum((metadata->>'size')::bigint), 0)
                            from storage.objects
                           where bucket_id = 'photos'
                             and created_at > now() - interval '14 days'),
    'app_opens_7d', (select coalesce(sum(occurrences), 0) from public.usage_events
                      where event = 'app_open' and day > current_date - 7)
  ) else null end;
$function$;
REVOKE ALL ON FUNCTION public.admin_storage() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_storage() TO authenticated;
CREATE OR REPLACE FUNCTION public.admin_stuck()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with gate as (select public.is_owner() as ok),
  p as (
    select pr.id, pr.username, pr.created_at,
           (select count(*) from public.photos x where x.user_id = pr.id) as photos,
           (select count(*) from public.photos x where x.user_id = pr.id and not x.is_sorted) as to_sort,
           (select min(x.taken_at) from public.photos x where x.user_id = pr.id and not x.is_sorted) as oldest_unsorted,
           (select count(*) from public.posts po where po.user_id = pr.id) as posts,
           exists(select 1 from public.device_tokens d where d.user_id = pr.id) as reachable
    from public.profiles pr
  )
  select case when (select ok from gate) then jsonb_build_object(
    'never_shot', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'username', username, 'joined', created_at::date, 'reachable', reachable
      ) order by created_at), '[]'::jsonb) from p where photos = 0),
    'shot_never_posted', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'username', username, 'photos', photos, 'to_sort', to_sort, 'reachable', reachable
      ) order by photos desc), '[]'::jsonb) from p where photos > 0 and posts = 0),
    -- Two days, and the floor is the point: somebody actively shooting today has a deck because
    -- they are using the app, and telling them it is waiting describes their afternoon back.
    'deck_sitting', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'username', username, 'to_sort', to_sort,
        'oldest', oldest_unsorted::date, 'reachable', reachable
      ) order by to_sort desc), '[]'::jsonb)
      from p where to_sort > 0 and oldest_unsorted < now() - interval '48 hours')
  ) else null end;
$function$;
REVOKE ALL ON FUNCTION public.admin_stuck() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_stuck() TO authenticated;
CREATE OR REPLACE FUNCTION public.darkroom_month_counts(p_timezone text)
 RETURNS TABLE(month_start date, photo_count integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
DECLARE
    v_tz TEXT;
BEGIN
    SELECT name INTO v_tz FROM pg_timezone_names WHERE name = p_timezone;
    IF v_tz IS NULL THEN
        v_tz := 'UTC';
    END IF;

    RETURN QUERY
    SELECT
        date_trunc('month', (p.taken_at - interval '4 hours') AT TIME ZONE v_tz)::date AS month_start,
        count(*)::integer AS photo_count
    FROM public.photos p
    WHERE p.user_id = auth.uid()
      AND p.is_sorted = true
    GROUP BY 1
    ORDER BY 1;
END;
$function$;
REVOKE ALL ON FUNCTION public.darkroom_month_counts(p_timezone text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.darkroom_month_counts(p_timezone text) TO authenticated;
CREATE OR REPLACE FUNCTION public.darkroom_month_summary(p_timezone text, p_covers integer DEFAULT 4)
 RETURNS TABLE(month_start date, shot_count integer, night_count integer, developing_count integer, cover_paths text[])
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
DECLARE
    v_tz TEXT;
    v_covers INT;
BEGIN
    SELECT name INTO v_tz FROM pg_timezone_names WHERE name = p_timezone;
    IF v_tz IS NULL THEN
        v_tz := 'UTC';
    END IF;

    v_covers := LEAST(GREATEST(COALESCE(p_covers, 4), 1), 12);

    RETURN QUERY
    WITH shifted AS (
        SELECT
            p.taken_at,
            p.develops_at,
            COALESCE(p.thumb_path, p.storage_path) AS display_path,
            (p.taken_at - interval '4 hours') AT TIME ZONE v_tz AS local_ts
        FROM public.photos p
        WHERE p.user_id = auth.uid()
          AND p.is_sorted = true
    ),
    bucketed AS (
        SELECT
            date_trunc('month', local_ts)::date AS bucket_month,
            date_trunc('day', local_ts)::date AS night_start,
            taken_at,
            develops_at,
            display_path
        FROM shifted
    ),
    month_agg AS (
        SELECT
            bucket_month,
            count(*)::integer AS agg_shots,
            count(DISTINCT night_start)::integer AS agg_nights,
            count(*) FILTER (WHERE develops_at > now())::integer AS agg_developing
        FROM bucketed
        GROUP BY bucket_month
    ),
    night_first_shot AS (
        SELECT
            bucket_month,
            night_start,
            display_path,
            row_number() OVER (
                PARTITION BY bucket_month, night_start
                ORDER BY taken_at ASC
            ) AS rn_in_night
        FROM bucketed
    ),
    night_ranked AS (
        SELECT
            bucket_month,
            night_start,
            display_path,
            row_number() OVER (
                PARTITION BY bucket_month
                ORDER BY night_start ASC
            ) AS night_rank
        FROM night_first_shot
        WHERE rn_in_night = 1
    ),
    month_covers AS (
        SELECT
            bucket_month,
            array_agg(display_path ORDER BY night_start ASC) AS agg_covers
        FROM night_ranked
        WHERE night_rank <= v_covers
        GROUP BY bucket_month
    )
    SELECT
        m.bucket_month,
        m.agg_shots,
        m.agg_nights,
        m.agg_developing,
        COALESCE(c.agg_covers, ARRAY[]::text[])
    FROM month_agg m
    LEFT JOIN month_covers c ON c.bucket_month = m.bucket_month
    ORDER BY m.bucket_month;
END;
$function$;
REVOKE ALL ON FUNCTION public.darkroom_month_summary(p_timezone text, p_covers integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.darkroom_month_summary(p_timezone text, p_covers integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.darkroom_month_summary_v2(p_timezone text, p_covers integer DEFAULT 4)
 RETURNS TABLE(month_start date, shot_count integer, night_count integer, developing_count integer, cover_paths text[], top_cover_path text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
DECLARE
    v_tz TEXT;
    v_covers INT;
BEGIN
    SELECT name INTO v_tz FROM pg_timezone_names WHERE name = p_timezone;
    IF v_tz IS NULL THEN
        v_tz := 'UTC';
    END IF;

    v_covers := LEAST(GREATEST(COALESCE(p_covers, 4), 1), 12);

    RETURN QUERY
    WITH shifted AS (
        SELECT
            p.id AS photo_id,
            p.taken_at,
            p.develops_at,
            COALESCE(p.thumb_path, p.storage_path) AS display_path,
            (p.taken_at - interval '4 hours') AT TIME ZONE v_tz AS local_ts
        FROM public.photos p
        WHERE p.user_id = auth.uid()
          AND p.is_sorted = true
    ),
    bucketed AS (
        SELECT
            photo_id,
            date_trunc('month', local_ts)::date AS bucket_month,
            date_trunc('day', local_ts)::date AS night_start,
            taken_at,
            develops_at,
            display_path
        FROM shifted
    ),
    month_agg AS (
        SELECT
            bucket_month,
            count(*)::integer AS agg_shots,
            count(DISTINCT night_start)::integer AS agg_nights,
            count(*) FILTER (WHERE develops_at > now())::integer AS agg_developing
        FROM bucketed
        GROUP BY bucket_month
    ),
    reaction_counts AS (
        SELECT
            b.photo_id,
            b.bucket_month,
            b.taken_at,
            b.display_path,
            (COALESCE(pr.cnt, 0) + COALESCE(po.cnt, 0))::integer AS agg_reactions
        FROM bucketed b
        LEFT JOIN LATERAL (
            SELECT count(*) AS cnt
            FROM public.photo_reactions r
            WHERE r.photo_id = b.photo_id
        ) pr ON true
        LEFT JOIN LATERAL (
            SELECT count(*) AS cnt
            FROM public.posts po2
            JOIN public.post_reactions r2 ON r2.post_id = po2.id
            WHERE po2.photo_id = b.photo_id
        ) po ON true
    ),
    reacted_ranked AS (
        SELECT
            photo_id,
            bucket_month,
            taken_at,
            display_path,
            agg_reactions,
            row_number() OVER (
                PARTITION BY bucket_month
                ORDER BY agg_reactions DESC, taken_at DESC
            ) AS agg_reacted_rank
        FROM reaction_counts
        WHERE agg_reactions > 0
    ),
    top_reacted AS (
        SELECT photo_id, bucket_month, taken_at, display_path, agg_reacted_rank
        FROM reacted_ranked
        WHERE agg_reacted_rank <= v_covers
    ),
    reacted_selected_counts AS (
        SELECT bucket_month, count(*)::integer AS agg_reacted_selected
        FROM top_reacted
        GROUP BY bucket_month
    ),
    backfill_quota AS (
        SELECT
            m.bucket_month,
            (v_covers - COALESCE(rsc.agg_reacted_selected, 0)) AS agg_needed
        FROM month_agg m
        LEFT JOIN reacted_selected_counts rsc ON rsc.bucket_month = m.bucket_month
    ),
    backfill_pool AS (
        SELECT rc.photo_id, rc.bucket_month, rc.taken_at, rc.display_path
        FROM reaction_counts rc
        WHERE NOT EXISTS (
            SELECT 1 FROM top_reacted tr WHERE tr.photo_id = rc.photo_id
        )
    ),
    backfill_ranked AS (
        SELECT
            photo_id,
            bucket_month,
            taken_at,
            display_path,
            row_number() OVER (
                PARTITION BY bucket_month
                ORDER BY taken_at ASC
            ) AS agg_backfill_rank
        FROM backfill_pool
    ),
    backfill_selected AS (
        SELECT br.photo_id, br.bucket_month, br.taken_at, br.display_path, br.agg_backfill_rank
        FROM backfill_ranked br
        JOIN backfill_quota bq ON bq.bucket_month = br.bucket_month
        WHERE br.agg_backfill_rank <= bq.agg_needed
    ),
    final_covers AS (
        SELECT
            bucket_month, photo_id, taken_at, display_path,
            agg_reacted_rank AS agg_selection_order
        FROM top_reacted
        UNION ALL
        SELECT
            bucket_month, photo_id, taken_at, display_path,
            (v_covers + agg_backfill_rank) AS agg_selection_order
        FROM backfill_selected
    ),
    month_covers AS (
        SELECT
            bucket_month,
            array_agg(display_path ORDER BY taken_at ASC) AS agg_covers
        FROM final_covers
        GROUP BY bucket_month
    ),
    month_top_cover AS (
        SELECT bucket_month, display_path AS agg_top_cover
        FROM (
            SELECT
                bucket_month,
                display_path,
                row_number() OVER (
                    PARTITION BY bucket_month
                    ORDER BY agg_selection_order ASC
                ) AS agg_top_rank
            FROM final_covers
        ) ranked_final
        WHERE agg_top_rank = 1
    )
    SELECT
        m.bucket_month,
        m.agg_shots,
        m.agg_nights,
        m.agg_developing,
        COALESCE(c.agg_covers, ARRAY[]::text[]),
        tc.agg_top_cover
    FROM month_agg m
    LEFT JOIN month_covers c ON c.bucket_month = m.bucket_month
    LEFT JOIN month_top_cover tc ON tc.bucket_month = m.bucket_month
    ORDER BY m.bucket_month;
END;
$function$;
REVOKE ALL ON FUNCTION public.darkroom_month_summary_v2(p_timezone text, p_covers integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.darkroom_month_summary_v2(p_timezone text, p_covers integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.r2_watch_numbers()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'storage_bytes', (select coalesce(sum((metadata->>'size')::bigint),0)
                        from storage.objects where bucket_id='photos'),
    'storage_bytes_14d', (select coalesce(sum((metadata->>'size')::bigint),0)
                            from storage.objects
                           where bucket_id='photos' and created_at > now() - interval '14 days'),
    'app_opens_7d', (select coalesce(sum(occurrences),0) from public.usage_events
                      where event='app_open' and day > current_date - 7)
  );
$function$;
REVOKE ALL ON FUNCTION public.r2_watch_numbers() FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.report_client_version(p_version text, p_build text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN;
    END IF;
    IF p_version IS NULL OR length(p_version) = 0 OR length(p_version) > 32
       OR length(COALESCE(p_build, '')) > 32 THEN
        RETURN;
    END IF;

    INSERT INTO public.client_versions (user_id, version, build, updated_at)
    VALUES (auth.uid(), p_version, p_build, now())
    ON CONFLICT (user_id)
    DO UPDATE SET version = EXCLUDED.version,
                  build   = EXCLUDED.build,
                  updated_at = now();
END;
$function$;
REVOKE ALL ON FUNCTION public.report_client_version(p_version text, p_build text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.report_client_version(p_version text, p_build text) TO authenticated;

-- admin_versions was re-created on 2026-09-16 without restating its grants; a fresh bootstrap would
-- otherwise leave it executable by PUBLIC (harmless, it null-gates on is_owner, but wrong).
REVOKE ALL ON FUNCTION public.admin_versions() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_versions() TO authenticated;

-- Folded in from supabase/migrations/2026-09-19_path_indexes.sql (applied 2026-09-19 via service key).
-- The storage policies match objects by path across photos, posts and users, and none of those
-- columns had an index (scale audit, 2026-09-19): every signed-URL batch was a sequential scan
-- per object, fine at 3,000 photos and the top CPU cost near 50,000. Eight btrees.
CREATE INDEX IF NOT EXISTS photos_storage_path_idx ON public.photos (storage_path);
CREATE INDEX IF NOT EXISTS photos_thumb_path_idx   ON public.photos (thumb_path);
CREATE INDEX IF NOT EXISTS photos_feed_path_idx    ON public.photos (feed_path);
CREATE INDEX IF NOT EXISTS posts_storage_path_idx  ON public.posts (storage_path);
CREATE INDEX IF NOT EXISTS posts_thumb_path_idx    ON public.posts (thumb_path);
CREATE INDEX IF NOT EXISTS posts_feed_path_idx     ON public.posts (feed_path);
CREATE INDEX IF NOT EXISTS users_avatar_path_idx   ON public.users (avatar_path);
CREATE INDEX IF NOT EXISTS users_cover_path_idx    ON public.users (cover_path);

-- Folded in from supabase/migrations/2026-09-21_reveal_completion.sql (applied 2026-09-21).
-- Reveal completion, not just opened (audit item 1, 2026-09-21).
--
-- roll_reveal_views.viewed_at is written the moment a reveal deck opens. Every reader that feeds
-- "am I done with this roll" (rollRevealSeen, the Rolls dot, the widget, save-on-develop) is
-- downstream of that row existing, so opening a reveal and bailing at frame two reads exactly
-- like finishing it. completed_at is a second timestamp, set only once the reveal actually
-- finishes, so a client can seed its local seen flag from completion instead of the open.
ALTER TABLE public.roll_reveal_views ADD COLUMN IF NOT EXISTS completed_at timestamptz;

-- Every historical open is treated as watched, because replaying every reveal for everyone would be worse.
-- Only opens from before the feature shipped (2026-09-22 00:00 UTC): a re-run of this file must not
-- mark a later open-and-bail as completed, which is the exact distinction completed_at exists for.
UPDATE public.roll_reveal_views SET completed_at = viewed_at
WHERE completed_at IS NULL AND viewed_at < TIMESTAMPTZ '2026-09-22 00:00:00+00';

-- A member's own row used to be readable only through "read for member rolls"
-- (is_roll_member(roll_id)), which stops being true the moment they leave the roll
-- ("roll_members: leave or creator removes" lets a member delete their own membership). Their
-- roll_reveal_views row survives that delete (no cascade from roll_members), so without this a
-- departed member's own completion could no longer be read back, even by themselves.
DROP POLICY IF EXISTS "reveal_views: read own" ON public.roll_reveal_views;
CREATE POLICY "reveal_views: read own"
    ON public.roll_reveal_views FOR SELECT TO authenticated
    USING (user_id = auth.uid());

-- Records (or completes) the caller's own reveal view. Called once a reveal deck actually
-- finishes, distinct from the open recorded elsewhere. Upserts rather than requiring the open to
-- have happened first: a reveal that somehow finishes without an earlier open-row still gets one.
-- completed_at only ever moves from NULL to a timestamp, never back, and never forward once set.
CREATE OR REPLACE FUNCTION public.complete_reveal_view(p_roll_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM public.roll_members
        WHERE roll_id = p_roll_id AND user_id = auth.uid()
    ) THEN
        RAISE EXCEPTION 'not a member of this roll';
    END IF;

    INSERT INTO public.roll_reveal_views (roll_id, user_id, viewed_at, completed_at)
    VALUES (p_roll_id, auth.uid(), now(), now())
    ON CONFLICT (roll_id, user_id) DO UPDATE
        SET completed_at = COALESCE(public.roll_reveal_views.completed_at, now());
END;
$$;

REVOKE ALL ON FUNCTION public.complete_reveal_view(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_reveal_view(uuid) TO authenticated;

-- Folded in from supabase/migrations/2026-09-21_roll_covers.sql (applied 2026-09-21).
-- Roll covers, batched (audit item 9, 2026-09-21).
--
-- One row per developed photo, capped at PostgREST's 1000-row default, was how roll covers got
-- picked client-side: the oldest rolls (past the cap) lost their cover and the client fell back
-- to the master. SECURITY INVOKER (not DEFINER): photos RLS still decides what each caller can
-- see, this just does the per-roll "latest visible photo" pick server-side, in one round trip for
-- however many roll ids the caller asks about.
CREATE OR REPLACE FUNCTION public.roll_covers(p_roll_ids uuid[])
RETURNS TABLE (roll_id uuid, storage_path text, thumb_path text)
LANGUAGE sql
SECURITY INVOKER
STABLE
SET search_path = public
AS $$
    SELECT DISTINCT ON (roll_id) roll_id, storage_path, thumb_path
    FROM public.photos
    WHERE roll_id = ANY(p_roll_ids)
      AND hidden = false
      AND develops_at <= now()
    ORDER BY roll_id, taken_at DESC;
$$;

REVOKE ALL ON FUNCTION public.roll_covers(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.roll_covers(uuid[]) TO authenticated;

-- photos_roll_idx is (roll_id, develops_at DESC), which does not serve this query's
-- ORDER BY roll_id, taken_at DESC. Partial on hidden = false since every reader of this
-- function excludes hidden rows.
CREATE INDEX IF NOT EXISTS photos_roll_taken_idx
    ON public.photos (roll_id, taken_at DESC)
    WHERE hidden = false;

-- Folded in from supabase/migrations/2026-09-21_nightly_numbers_day_bound.sql (applied 2026-09-21).
-- nightly_numbers: two column fixes, day-bounded (audit item 10, 2026-09-21).
--
-- 1. accounts counted every row in public.users at the moment the function ran, a running total
--    as of "now", while new_accounts names a specific day (today - 1 in New York). A run any
--    time after midnight already includes accounts created since that boundary, so Sep 18 could
--    show +2 accounts with 0 new_accounts: both numbers were true, they just did not name the
--    same day. accounts now counts everyone created before that same boundary, so it agrees
--    with new_accounts.
-- 2. reveals_watched counted viewed_at (the open), which the reveal-completion change above
--    retires as the "watched" signal everywhere else. Counts completed_at on the named day
--    instead.
--
-- Every other column is byte-identical to the definition this replaces. docs/NUMBERS.md's
-- header describes the shape of the payload, not these two columns' exact source column, so it
-- does not change.
CREATE OR REPLACE FUNCTION public.nightly_numbers()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH ny AS (SELECT (NOW() AT TIME ZONE 'America/New_York')::date AS today)
SELECT jsonb_build_object(
    'day', (SELECT (today - 1)::text FROM ny),
    'accounts', (SELECT COUNT(*) FROM public.users u, ny WHERE (u.created_at AT TIME ZONE 'America/New_York')::date < ny.today AND u.username <> 'applereview'),
    'new_accounts', (SELECT COUNT(*) FROM public.users u, ny WHERE (u.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'openers', (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day = ny.today - 1),
    'openers_7d_avg', (SELECT ROUND(AVG(n)) FROM (
        SELECT d, (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e WHERE e.event = 'app_open' AND e.day = d) n
        FROM ny, generate_series(ny.today - 7, ny.today - 1, INTERVAL '1 day') d) x),
    'shooters', (SELECT COUNT(DISTINCT user_id) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'photos', (SELECT COUNT(*) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'posts', (SELECT COUNT(*) FROM public.posts p, ny WHERE (p.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reactions', (SELECT COUNT(*) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'comments', (SELECT COUNT(*) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'follows', (SELECT COUNT(*) FROM public.follows f, ny WHERE (f.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'rolls_created', (SELECT COUNT(*) FROM public.rolls r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reveals_watched', (SELECT COUNT(*) FROM public.roll_reveal_views v, ny WHERE (v.completed_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'invites_redeemed', (SELECT COUNT(*) FROM public.allowed_emails a, ny WHERE (a.added_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reciprocal_pairs_7d', (SELECT public.reciprocal_pairs(7)),
    'founding_left', (SELECT 100 - COUNT(*) FROM public.users WHERE signup_ordinal IS NOT NULL AND username <> 'applereview'),
    'photos_missing_renditions_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour' AND (p.thumb_path IS NULL OR p.feed_path IS NULL)),
    'photos_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour'),
    'develop_pushes_unsent_over_1h', (SELECT COUNT(DISTINCT roll_id) FROM public.photos WHERE roll_id IS NOT NULL AND push_sent = FALSE AND develops_at < NOW() - INTERVAL '1 hour'),
    'push_deliveries_failed_terminal_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE NOT delivered AND attempts >= 3 AND updated_at > NOW() - INTERVAL '1 day'),
    'push_deliveries_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE updated_at > NOW() - INTERVAL '1 day'),
    'cron_failures_24h', (SELECT COUNT(*) FROM cron.job_run_details WHERE status <> 'succeeded' AND start_time > NOW() - INTERVAL '1 day'),
    'edge_non_200_24h', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '1 day' AND status_code IS NOT NULL),
    'edge_timeouts_24h', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '1 day' AND status_code IS NULL),
    'ops_alerts_unsent', (SELECT COUNT(*) FROM public.ops_alerts WHERE NOT push_sent),
    'crash_rows_24h', (SELECT COUNT(*) FROM public.crash_diagnostics WHERE kind IN ('crash','hang') AND created_at > NOW() - INTERVAL '1 day'),
    'reports_unnotified', (SELECT (SELECT COUNT(*) FROM public.photo_reports WHERE NOT push_sent) + (SELECT COUNT(*) FROM public.user_reports WHERE NOT push_sent)),
    'db_mb', (SELECT ROUND(pg_database_size(current_database()) / 1048576.0)),
    'storage_gb', (SELECT ROUND(COALESCE(SUM((metadata->>'size')::bigint), 0) / 1073741824.0, 2) FROM storage.objects WHERE bucket_id = 'photos')
);
$$;

-- ============================================================
-- Cron schedules, folded in as one block (audit item 6, 2026-09-21). These seven jobs were
-- scheduled against production by hand from six dated migrations
-- (2026-08-06_authenticate_cron_invocations.sql: flim-social-push, flim-develop-push,
-- flim-daily-digest; 2026-08-08_schedule_storage_sweep.sql: flim-storage-sweep;
-- 2026-08-24_disk_io_cron_hygiene.sql: flim-cron-cleanup; 2026-08-28_cron_hygiene.sql:
-- flim-mark-developed; 2026-09-05_pg_net_vacuum_cron.sql: flim-net-response-vacuum), so a fresh
-- bootstrap never got them even though production has run them for weeks (audit item 10,
-- 2026-09-21: "SEVEN cron schedules live only in dated migrations"). Guarded so a Postgres image
-- without pg_cron installed (this project's own local bootstrap image has it; a bare Postgres
-- does not) does not fail the whole file. The two push jobs carry the cadences production has
-- run since 2026-08-24_disk_io_cron_hygiene.sql altered them in place (*/2 and */5), not the
-- per-minute schedules the 2026-08-06 migration first gave them.
--
-- THE FOUR HTTP JOBS ARE SCHEDULED ONLY WHEN MISSING, AND NEVER REPLACED (audit 1.6.1, B-1).
-- flim-social-push, flim-develop-push, flim-daily-digest and flim-storage-sweep call edge
-- functions that refuse any request without the scheduler's secret in an x-cron-secret header
-- (trust batch, 2026-09-09; the value is CRON_SECRET, the owner's ~/.flim-cron-secret). That
-- secret, the bearer and the sweep's confirm token were written into production's cron.job rows
-- by hand; they are not in Vault and must never be in this file. This block used to unschedule
-- and reschedule every job on each run, so one routine re-apply of schema.sql replaced
-- production's real commands with the placeholders below: social, develop, digest and sweep
-- would all have answered 401, silently, until someone repaired four jobs by hand. Now an
-- existing job is left exactly as it is, whatever its command holds. A job created here (a fresh
-- environment only) is created PAUSED, because its command still holds placeholders: a paused
-- job never fires, so a staging copy never calls production's functions with a fake key.
--
-- AFTER A FRESH APPLY, FILL IN AND UNPAUSE EACH OF THE FOUR BY HAND:
--   <SERVICE_ROLE_KEY>     Dashboard, Project Settings, API keys, service_role
--   <ANON_KEY>             the same page, anon (the sweep's gateway bearer)
--   <CRON_SECRET>          the edge functions' CRON_SECRET secret (owner: ~/.flim-cron-secret)
--   <SWEEP_CONFIRM_TOKEN>  sweep-orphaned-storage's confirm token
-- e.g.
--   SELECT cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'flim-social-push'),
--       command := $job$ SELECT net.http_post(url := '...', headers := jsonb_build_object(
--       'Content-Type', 'application/json', 'Authorization', 'Bearer <real key>',
--       'x-cron-secret', '<real secret>'), timeout_milliseconds := 60000); $job$,
--       active := true);
-- To change one of these four jobs later, write a dated migration that calls cron.alter_job
-- with only the field that changes (schedule := ...), the way 2026-08-24 moved the cadences;
-- never unschedule and reschedule it.
--
-- The three jobs with no secret in them (flim-mark-developed, flim-cron-cleanup,
-- flim-net-response-vacuum) go through cron.schedule by name, which updates an existing job in
-- place (same jobid, same run history) and never unschedules it; their commands here are the
-- ones production runs, so a re-apply changes nothing.
-- ============================================================
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'flim-social-push') THEN
            PERFORM cron.schedule('flim-social-push', '*/2 * * * *', $job$
              SELECT net.http_post(
                url := 'https://wxvwamwrjlrvqmuaafjv.supabase.co/functions/v1/send-social-push',
                headers := jsonb_build_object(
                  'Content-Type', 'application/json',
                  'Authorization', 'Bearer <SERVICE_ROLE_KEY>',
                  'x-cron-secret', '<CRON_SECRET>'
                ),
                timeout_milliseconds := 60000
              );
            $job$);
            PERFORM cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'flim-social-push'), active := false);
        END IF;

        IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'flim-develop-push') THEN
            PERFORM cron.schedule('flim-develop-push', '*/5 * * * *', $job$
              SELECT net.http_post(
                url := 'https://wxvwamwrjlrvqmuaafjv.supabase.co/functions/v1/send-develop-push',
                headers := jsonb_build_object(
                  'Content-Type', 'application/json',
                  'Authorization', 'Bearer <SERVICE_ROLE_KEY>',
                  'x-cron-secret', '<CRON_SECRET>'
                ),
                timeout_milliseconds := 60000
              );
            $job$);
            PERFORM cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'flim-develop-push'), active := false);
        END IF;

        IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'flim-daily-digest') THEN
            PERFORM cron.schedule('flim-daily-digest', '0 14-23,0-1 * * *', $job$
              SELECT net.http_post(
                url := 'https://wxvwamwrjlrvqmuaafjv.supabase.co/functions/v1/send-daily-digest',
                headers := jsonb_build_object(
                  'Content-Type', 'application/json',
                  'Authorization', 'Bearer <SERVICE_ROLE_KEY>',
                  'x-cron-secret', '<CRON_SECRET>'
                ),
                timeout_milliseconds := 60000
              );
            $job$);
            PERFORM cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'flim-daily-digest'), active := false);
        END IF;

        IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'flim-storage-sweep') THEN
            PERFORM cron.schedule('flim-storage-sweep', '17 9 * * *', $job$
              SELECT net.http_post(
                url := 'https://wxvwamwrjlrvqmuaafjv.supabase.co/functions/v1/sweep-orphaned-storage',
                headers := jsonb_build_object(
                  'Content-Type', 'application/json',
                  'Authorization', 'Bearer <ANON_KEY>',
                  'x-cron-secret', '<CRON_SECRET>'
                ),
                body := jsonb_build_object(
                  'dryRun', false,
                  'confirm', '<SWEEP_CONFIRM_TOKEN>'
                ),
                timeout_milliseconds := 60000
              );
            $job$);
            PERFORM cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'flim-storage-sweep'), active := false);
        END IF;

        PERFORM cron.schedule('flim-mark-developed', '*/5 * * * *', 'SELECT public.mark_developed_photos()');

        PERFORM cron.schedule('flim-cron-cleanup', '20 8 * * *',
            $job$DELETE FROM cron.job_run_details WHERE end_time < now() - interval '3 days'$job$);

        PERFORM cron.schedule('flim-net-response-vacuum', '0 9 * * 0',
            $job$VACUUM (FULL, ANALYZE) net._http_response$job$);
    END IF;
END $$;

-- Folded in from supabase/migrations/2026-09-22_pi_reader.sql (applied 2026-09-22).
-- The Pi's read-only database role, fixed (docs/reviews/2026-09-22.md finding 1).
--
-- docs/sql/flim_reader_role.sql, written last night, granted flim_reader plain table SELECT.
-- That role connects as a bare Postgres login over the session pooler, never through
-- PostgREST/GoTrue, so auth.uid() is NULL in its session. Every table it needs is RLS-gated on
-- auth.uid() or scoped TO authenticated, so every query it runs succeeds and returns zero rows,
-- with nothing logged as an error. On Supabase the postgres role cannot grant BYPASSRLS, so the
-- table-grant approach can never work here.
--
-- The fix is the pattern public.nightly_numbers() already uses: a SECURITY DEFINER function
-- owned by postgres, which runs with the owner's privileges regardless of the caller's RLS
-- context, computing exactly what the caller needs and nothing else. flim_reader gets EXECUTE on
-- two such functions and no table grants at all; there is nothing else it can read.
--
-- Confirmed before writing this: nothing in supabase/bootstrap/platform.sql or schema.sql runs
-- ALTER DEFAULT PRIVILEGES ... TO PUBLIC (grep came back empty), and CREATE TABLE never grants
-- to PUBLIC on its own, so a freshly created role gets no table access until something grants it
-- by name. flim_reader is never named in any table grant anywhere in this file.

-- ------------------------------------------------------------
-- 1. The role. NOINHERIT: it should never pick up privileges through group membership later
--    without that being an explicit, visible grant. No password here and no BYPASSRLS (Supabase
--    does not allow postgres to grant that). The password is set once by the owner, by hand, in
--    docs/sql/flim_reader_role.sql; it never belongs in a migration that lives in git history.
-- ------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'flim_reader') THEN
        CREATE ROLE flim_reader LOGIN NOINHERIT;
    END IF;
END $$;

GRANT USAGE ON SCHEMA public TO flim_reader;

-- ------------------------------------------------------------
-- 2. memo_snapshot(): the Monday memo's "What the database says" section, one JSON document,
--    every count a COUNT(*) in SQL, never a fetched-row count (PostgREST's 1000-row cap has
--    already bitten this codebase once, 2026-09-02, a one-shot push cohort silently truncated).
--
--    Sourced from docs/METRICS.md's tested queries and the admin_* functions in
--    2026-08-19_admin_analytics.sql, reshaped to answer the eleven questions the 2026-09-21 data
--    pass defined (docs/PENDING.md, "done 2026-09-21"). Excludes the applereview username in the
--    same narrow spots nightly_numbers() does: durable per-account classifications (who counts
--    as a real account for a cohort or an adoption denominator), never a per-day event count,
--    matching nightly_numbers' own accounts / founding_left split from new_accounts / shooters.
--
--    Not owner-gated with is_owner(): that check reads auth.uid(), which is NULL for a plain
--    login role exactly like the problem this migration exists to fix. This function's only gate
--    is its EXECUTE grant, to flim_reader and service_role alone, at the bottom of this file.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.memo_snapshot()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH ny AS (
    SELECT (NOW() AT TIME ZONE 'America/New_York')::date AS today
),
days14 AS (
    SELECT (ny.today - g)::date AS d FROM ny, generate_series(0, 13) g
),
actives7 AS (
    SELECT DISTINCT e.user_id
    FROM public.usage_events e, ny
    WHERE e.event = 'app_open' AND e.day >= ny.today - 7
),
gate AS (
    SELECT latest_version FROM public.app_release_gate WHERE id = TRUE
),
retention_cohort AS (
    SELECT ae.user_id AS user_id, MIN(ae.created_at) AS first_open
    FROM public.activation_events ae
    JOIN public.users u ON u.id = ae.user_id AND u.username <> 'applereview'
    WHERE ae.event = 'first_launch' AND ae.created_at >= '2026-08-10'
    GROUP BY ae.user_id
),
retention_acts AS (
    SELECT user_id, taken_at AS at FROM public.photos
    UNION ALL SELECT user_id, created_at FROM public.posts
    UNION ALL SELECT user_id, created_at FROM public.post_reactions
    UNION ALL SELECT user_id, created_at FROM public.post_comments
),
recip_post_edges AS (
    SELECT DISTINCT r.user_id AS a, po.user_id AS b FROM public.post_reactions r JOIN public.posts po ON po.id = r.post_id
    WHERE r.created_at > NOW() - INTERVAL '7 days' AND r.user_id <> po.user_id
    UNION
    SELECT DISTINCT k.user_id, po.user_id FROM public.post_comments k JOIN public.posts po ON po.id = k.post_id
    WHERE k.created_at > NOW() - INTERVAL '7 days' AND k.user_id <> po.user_id
),
recip_roll_edges AS (
    SELECT DISTINCT r.user_id AS a, ph.user_id AS b FROM public.photo_reactions r JOIN public.photos ph ON ph.id = r.photo_id
    WHERE r.created_at > NOW() - INTERVAL '7 days' AND r.user_id <> ph.user_id
    UNION
    SELECT DISTINCT k.user_id, ph.user_id FROM public.photo_comments k JOIN public.photos ph ON ph.id = k.photo_id
    WHERE k.created_at > NOW() - INTERVAL '7 days' AND k.user_id <> ph.user_id
),
recip_post_pairs AS (
    SELECT LEAST(e.a, e.b) x, GREATEST(e.a, e.b) y FROM recip_post_edges e JOIN recip_post_edges o ON o.a = e.b AND o.b = e.a WHERE e.a < e.b
),
recip_roll_pairs AS (
    SELECT LEAST(e.a, e.b) x, GREATEST(e.a, e.b) y FROM recip_roll_edges e JOIN recip_roll_edges o ON o.a = e.b AND o.b = e.a WHERE e.a < e.b
),
recip_either AS (
    SELECT x, y FROM recip_post_pairs UNION SELECT x, y FROM recip_roll_pairs
)
SELECT jsonb_build_object(
    'generated_at', NOW(),

    'weekly', jsonb_build_object(
        'this_week', jsonb_build_object(
            'openers',    (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day >= ny.today - 7 AND e.day < ny.today),
            'shooters',   (SELECT COUNT(DISTINCT user_id) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date >= ny.today - 7 AND (p.taken_at AT TIME ZONE 'America/New_York')::date < ny.today),
            'posters',    (SELECT COUNT(DISTINCT user_id) FROM public.posts po, ny WHERE (po.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 7 AND (po.created_at AT TIME ZONE 'America/New_York')::date < ny.today),
            'reactors',   (SELECT COUNT(DISTINCT user_id) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 7 AND (r.created_at AT TIME ZONE 'America/New_York')::date < ny.today),
            'commenters', (SELECT COUNT(DISTINCT user_id) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 7 AND (c.created_at AT TIME ZONE 'America/New_York')::date < ny.today),
            'posts',      (SELECT COUNT(*) FROM public.posts po, ny WHERE (po.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 7 AND (po.created_at AT TIME ZONE 'America/New_York')::date < ny.today),
            'reactions',  (SELECT COUNT(*) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 7 AND (r.created_at AT TIME ZONE 'America/New_York')::date < ny.today),
            'comments',   (SELECT COUNT(*) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 7 AND (c.created_at AT TIME ZONE 'America/New_York')::date < ny.today)
        ),
        'last_week', jsonb_build_object(
            'openers',    (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day >= ny.today - 14 AND e.day < ny.today - 7),
            'shooters',   (SELECT COUNT(DISTINCT user_id) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date >= ny.today - 14 AND (p.taken_at AT TIME ZONE 'America/New_York')::date < ny.today - 7),
            'posters',    (SELECT COUNT(DISTINCT user_id) FROM public.posts po, ny WHERE (po.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 14 AND (po.created_at AT TIME ZONE 'America/New_York')::date < ny.today - 7),
            'reactors',   (SELECT COUNT(DISTINCT user_id) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 14 AND (r.created_at AT TIME ZONE 'America/New_York')::date < ny.today - 7),
            'commenters', (SELECT COUNT(DISTINCT user_id) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 14 AND (c.created_at AT TIME ZONE 'America/New_York')::date < ny.today - 7),
            'posts',      (SELECT COUNT(*) FROM public.posts po, ny WHERE (po.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 14 AND (po.created_at AT TIME ZONE 'America/New_York')::date < ny.today - 7),
            'reactions',  (SELECT COUNT(*) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 14 AND (r.created_at AT TIME ZONE 'America/New_York')::date < ny.today - 7),
            'comments',   (SELECT COUNT(*) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date >= ny.today - 14 AND (c.created_at AT TIME ZONE 'America/New_York')::date < ny.today - 7)
        )
    ),

    -- First-open (activation_events.first_launch) weekly cohorts since 2026-08-10, the day that
    -- event started logging (docs/METRICS.md, the activation funnel's own caveat table). "Active"
    -- reuses admin_retention()'s signal (a shot, a post or a reaction) plus a comment, in the
    -- week-after-signup window named by each column, not a running total.
    'retention', jsonb_build_object(
        'since', '2026-08-10',
        'cohorts', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'week', wk, 'size', size,
                'week1_active', w1, 'week1_pct', CASE WHEN size > 0 THEN ROUND(100.0 * w1 / size, 1) ELSE 0 END,
                'week2_active', w2, 'week2_pct', CASE WHEN size > 0 THEN ROUND(100.0 * w2 / size, 1) ELSE 0 END,
                'week3_active', w3, 'week3_pct', CASE WHEN size > 0 THEN ROUND(100.0 * w3 / size, 1) ELSE 0 END,
                'week4_active', w4, 'week4_pct', CASE WHEN size > 0 THEN ROUND(100.0 * w4 / size, 1) ELSE 0 END
            ) ORDER BY wk)
            FROM (
                SELECT date_trunc('week', c.first_open)::date AS wk,
                       COUNT(DISTINCT c.user_id) AS size,
                       COUNT(DISTINCT c.user_id) FILTER (WHERE EXISTS (
                           SELECT 1 FROM retention_acts a WHERE a.user_id = c.user_id
                             AND a.at >= c.first_open + INTERVAL '7 days' AND a.at < c.first_open + INTERVAL '14 days')) AS w1,
                       COUNT(DISTINCT c.user_id) FILTER (WHERE EXISTS (
                           SELECT 1 FROM retention_acts a WHERE a.user_id = c.user_id
                             AND a.at >= c.first_open + INTERVAL '14 days' AND a.at < c.first_open + INTERVAL '21 days')) AS w2,
                       COUNT(DISTINCT c.user_id) FILTER (WHERE EXISTS (
                           SELECT 1 FROM retention_acts a WHERE a.user_id = c.user_id
                             AND a.at >= c.first_open + INTERVAL '21 days' AND a.at < c.first_open + INTERVAL '28 days')) AS w3,
                       COUNT(DISTINCT c.user_id) FILTER (WHERE EXISTS (
                           SELECT 1 FROM retention_acts a WHERE a.user_id = c.user_id
                             AND a.at >= c.first_open + INTERVAL '28 days' AND a.at < c.first_open + INTERVAL '35 days')) AS w4
                FROM retention_cohort c GROUP BY 1
            ) t
        ), '[]'::jsonb)
    ),

    -- client_versions by version and build (admin_versions()'s own shape), plus how many of the
    -- last 7 days' actives are behind app_release_gate.latest_version. Version compare tries a
    -- numeric dotted-triple first and falls back to a plain inequality for anything that does not
    -- parse, so a malformed version string can never raise inside this function.
    'adoption', jsonb_build_object(
        'versions', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'version', v.version, 'users', v.users, 'builds', v.builds, 'last_seen', v.last_seen
            ) ORDER BY v.users DESC, v.version DESC), '[]'::jsonb)
            FROM (
                SELECT version, COUNT(*) AS users,
                       string_agg(DISTINCT COALESCE(build, '?'), ', ' ORDER BY COALESCE(build, '?')) AS builds,
                       MAX(updated_at) AS last_seen
                FROM public.client_versions GROUP BY version
            ) v
        ),
        'latest_version', (SELECT latest_version FROM gate),
        'actives_7d_behind_latest', (
            SELECT COUNT(*)
            FROM actives7 a
            JOIN public.users u ON u.id = a.user_id AND u.username <> 'applereview'
            JOIN public.client_versions c ON c.user_id = a.user_id
            CROSS JOIN gate g
            WHERE CASE
                WHEN c.version ~ '^[0-9]+(\.[0-9]+){0,2}$' AND g.latest_version ~ '^[0-9]+(\.[0-9]+){0,2}$'
                THEN (string_to_array(c.version, '.') || ARRAY['0','0','0'])[1:3]::int[]
                     < (string_to_array(g.latest_version, '.') || ARRAY['0','0','0'])[1:3]::int[]
                ELSE c.version <> g.latest_version
            END
        )
    ),

    'rolls', jsonb_build_object(
        'created_7d', (SELECT COUNT(*) FROM public.rolls WHERE created_at > NOW() - INTERVAL '7 days'),
        'created_28d', (SELECT COUNT(*) FROM public.rolls WHERE created_at > NOW() - INTERVAL '28 days'),
        'follow_ups_ever', (SELECT COUNT(*) FROM public.roll_follow_up_invites),
        'developed_7d', (SELECT COUNT(*) FROM public.rolls WHERE reveal_at <= NOW() AND reveal_at > NOW() - INTERVAL '7 days'),
        'reveal_opens_7d', (
            SELECT COUNT(*) FROM public.roll_reveal_views v JOIN public.rolls r ON r.id = v.roll_id
            WHERE r.reveal_at <= NOW() AND r.reveal_at > NOW() - INTERVAL '7 days'
        ),
        'reveal_completions_7d', (
            SELECT COUNT(*) FROM public.roll_reveal_views v JOIN public.rolls r ON r.id = v.roll_id
            WHERE r.reveal_at <= NOW() AND r.reveal_at > NOW() - INTERVAL '7 days' AND v.completed_at IS NOT NULL
        )
    ),

    -- device_tokens coverage and the never-answered notification ask, both scoped to the last 7
    -- days' actives (admin_reach()'s said_yes/said_no split, narrowed to people who were
    -- actually around to be asked). push_deliveries has no status column; status here is derived
    -- the same way nightly_numbers()'s push_deliveries_failed_terminal_24h derives "terminal".
    'pushes', jsonb_build_object(
        'actives_7d', (SELECT COUNT(*) FROM actives7 a JOIN public.users u ON u.id = a.user_id AND u.username <> 'applereview'),
        'with_token', (
            SELECT COUNT(*) FROM actives7 a JOIN public.users u ON u.id = a.user_id AND u.username <> 'applereview'
            WHERE EXISTS (SELECT 1 FROM public.device_tokens d WHERE d.user_id = a.user_id)
        ),
        'never_answered_ask', (
            SELECT COUNT(*) FROM actives7 a JOIN public.users u ON u.id = a.user_id AND u.username <> 'applereview'
            WHERE NOT EXISTS (SELECT 1 FROM public.activation_events ae WHERE ae.user_id = a.user_id AND ae.event = 'notifications_authorized')
              AND NOT EXISTS (SELECT 1 FROM public.activation_events ae WHERE ae.user_id = a.user_id AND ae.event = 'notifications_denied')
        ),
        'deliveries_by_status_7d', (
            SELECT COALESCE(jsonb_object_agg(status, n), '{}'::jsonb)
            FROM (
                SELECT CASE WHEN delivered THEN 'delivered' WHEN attempts >= 3 THEN 'failed_terminal' ELSE 'pending' END AS status,
                       COUNT(*) AS n
                FROM public.push_deliveries
                WHERE updated_at > NOW() - INTERVAL '7 days'
                GROUP BY 1
            ) t
        )
    ),

    'renditions', jsonb_build_object(
        'total', (SELECT COUNT(*) FROM public.photos),
        'missing_thumb', (SELECT COUNT(*) FROM public.photos WHERE thumb_path IS NULL),
        'missing_feed', (SELECT COUNT(*) FROM public.photos WHERE feed_path IS NULL),
        'pct_missing_feed', (
            SELECT CASE WHEN COUNT(*) > 0 THEN ROUND(100.0 * COUNT(*) FILTER (WHERE feed_path IS NULL) / COUNT(*), 1) ELSE 0 END
            FROM public.photos
        )
    ),

    'volume', jsonb_build_object(
        'photos_per_day_14d', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('day', d.d, 'count', (
                SELECT COUNT(*) FROM public.photos p WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = d.d
            )) ORDER BY d.d)
            FROM days14 d
        ), '[]'::jsonb),
        'storage_bytes', (SELECT COALESCE(SUM((metadata->>'size')::bigint), 0) FROM storage.objects WHERE bucket_id = 'photos'),
        'db_bytes', (SELECT pg_database_size(current_database()))
    ),

    'invites', jsonb_build_object(
        'campaigns', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'code', c.code, 'inviter', u.username, 'uses', c.uses, 'max_uses', c.max_uses,
                'valid_from', c.valid_from, 'valid_until', c.valid_until, 'note', c.note
            ) ORDER BY c.valid_from DESC), '[]'::jsonb)
            FROM public.invite_campaigns c JOIN public.users u ON u.id = c.inviter_id
        ),
        'signups_per_day_14d', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('day', d.d, 'count', (
                SELECT COUNT(*) FROM public.users u WHERE (u.created_at AT TIME ZONE 'America/New_York')::date = d.d
            )) ORDER BY d.d)
            FROM days14 d
        ), '[]'::jsonb)
    ),

    -- reciprocal_pairs_detail(7) for the tested posts/rolls/either counts; owner_included_7d is
    -- computed here by re-deriving the same edges restricted to pairs that name owner_user_id(),
    -- because the detail function returns aggregate counts only, never the pairs themselves.
    'reciprocity', jsonb_build_object(
        'posts_7d', (SELECT pairs FROM public.reciprocal_pairs_detail(7) WHERE context = 'posts'),
        'rolls_7d', (SELECT pairs FROM public.reciprocal_pairs_detail(7) WHERE context = 'rolls'),
        'either_7d', (SELECT pairs FROM public.reciprocal_pairs_detail(7) WHERE context = 'either'),
        'owner_included_7d', (SELECT COUNT(*) FROM recip_either WHERE public.owner_user_id() IN (x, y))
    ),

    'moderation', jsonb_build_object(
        'photo_reports_7d', (SELECT COUNT(*) FROM public.photo_reports WHERE created_at > NOW() - INTERVAL '7 days'),
        'user_reports_7d', (SELECT COUNT(*) FROM public.user_reports WHERE created_at > NOW() - INTERVAL '7 days'),
        'blocks_7d', (SELECT COUNT(*) FROM public.blocks WHERE created_at > NOW() - INTERVAL '7 days'),
        'crash_rows_7d', (SELECT COUNT(*) FROM public.crash_diagnostics WHERE kind IN ('crash', 'hang', 'cpuException') AND created_at > NOW() - INTERVAL '7 days'),
        'edge_non_200_7d', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '7 days' AND status_code IS NOT NULL),
        'edge_null_status_7d', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '7 days' AND status_code IS NULL)
    ),

    'crons', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'jobname', j.jobname, 'schedule', j.schedule, 'active', j.active,
            'last_status', lr.status, 'last_run', lr.start_time
        ) ORDER BY j.jobname), '[]'::jsonb)
        FROM cron.job j
        LEFT JOIN LATERAL (
            SELECT status, start_time FROM cron.job_run_details d
            WHERE d.jobid = j.jobid ORDER BY d.start_time DESC LIMIT 1
        ) lr ON TRUE
    )
);
$$;

-- ------------------------------------------------------------
-- 3. receiver_lookup(): the webhook receiver's answer for a new public.users row (docs/ROUTINES.md,
--    "The receiver's answers"). Deliberately narrow: username, who invited them, how many people
--    they would already know on day one, and their latest reported client version. NEVER email,
--    NEVER invite_code, and never any column the security notes forbid a client to read; the
--    receiver already drops the payload's email at the door and this function gives it nothing
--    to leak even if it tried.
--
--    invited_by resolves allowed_emails.note the same TEXT-equality way public.invite_tree() does
--    (note = 'invited_by:' || <uuid>::text), never a substring-then-cast, so a hand-seeded note
--    that is not that exact shape (invite_earnback's trigger comment names 'owner' as one example)
--    simply matches nothing instead of raising a cast error. When the resolved inviter also had a
--    live invite_campaigns code at the moment of signup, the code is named alongside the username,
--    matching docs/ROUTINES.md's "a cohort code is named when the inviter had one live at signup,
--    otherwise it was the personal code" -- the note itself does not distinguish a personal, a
--    campaign or a roll code redemption (redeem_invite writes the identical shape for all three),
--    so this is the best a post-hoc read of allowed_emails can do.
--
--    day_one_known reuses invite_tree()'s inviter / sibling / invited / inviter-follows relations
--    for an arbitrary target instead of auth.uid(), plus roll mates (docs/ROUTINES.md and
--    docs/prompts/PI_ROUTINES_2026-09-21.md both name roll mates as part of this set), deduplicated
--    and never counting the target themselves.
--
--    STABLE, no writes, and every branch degrades to NULL/0/empty rather than raising, including
--    for a uuid that matches no user row at all.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.receiver_lookup(p_user_id UUID)
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH me AS (
    SELECT id, LOWER(email) AS email, created_at FROM public.users WHERE id = p_user_id
),
my_inviter AS (
    SELECT u.id, u.username
    FROM me
    JOIN public.allowed_emails a ON a.email = me.email
    JOIN public.users u ON a.note = 'invited_by:' || u.id::text
    WHERE u.id <> me.id
),
my_campaign AS (
    SELECT c.code
    FROM my_inviter i
    JOIN public.invite_campaigns c ON c.inviter_id = i.id
    CROSS JOIN me
    WHERE me.created_at >= c.valid_from AND me.created_at < c.valid_until
    ORDER BY c.valid_from DESC
    LIMIT 1
),
known AS (
    SELECT id FROM my_inviter
    UNION
    SELECT u.id FROM my_inviter i
        JOIN public.allowed_emails a ON a.note = 'invited_by:' || i.id::text
        JOIN public.users u ON LOWER(u.email) = a.email
    WHERE u.id <> p_user_id
    UNION
    SELECT u.id FROM public.allowed_emails a
        JOIN public.users u ON LOWER(u.email) = a.email
    WHERE a.note = 'invited_by:' || p_user_id::text AND u.id <> p_user_id
    UNION
    SELECT f.following_id FROM my_inviter i
        JOIN public.follows f ON f.follower_id = i.id
    WHERE f.following_id <> p_user_id
    UNION
    SELECT rm2.user_id FROM public.roll_members rm1
        JOIN public.roll_members rm2 ON rm2.roll_id = rm1.roll_id AND rm2.user_id <> p_user_id
    WHERE rm1.user_id = p_user_id
)
SELECT jsonb_build_object(
    'username', (SELECT username FROM public.users WHERE id = p_user_id),
    'invited_by', (
        SELECT CASE
            WHEN i.username IS NULL THEN NULL
            WHEN c.code IS NOT NULL THEN i.username || ' (' || c.code || ')'
            ELSE i.username
        END
        FROM (SELECT username FROM my_inviter LIMIT 1) i
        LEFT JOIN my_campaign c ON TRUE
    ),
    'day_one_known', (SELECT COUNT(*) FROM known),
    'client_version', (
        SELECT jsonb_build_object('version', version, 'build', build, 'updated_at', updated_at)
        FROM public.client_versions WHERE user_id = p_user_id
    )
);
$$;

-- ------------------------------------------------------------
-- 4. Grants. Both functions are REVOKEd from PUBLIC, anon and authenticated -- there is no client
--    surface here, only the Pi -- and EXECUTE is granted to exactly flim_reader and service_role.
-- ------------------------------------------------------------
REVOKE ALL ON FUNCTION public.memo_snapshot() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.memo_snapshot() TO flim_reader, service_role;

REVOKE ALL ON FUNCTION public.receiver_lookup(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.receiver_lookup(UUID) TO flim_reader, service_role;

-- Folded in from supabase/migrations/2026-09-22_darkroom_timezone_validation.sql (applied 2026-09-22).
-- darkroom_month_counts / darkroom_month_summary / darkroom_month_summary_v2:
-- stop scanning pg_timezone_names to validate p_timezone.
--
-- The 2026-09-22 production audit measured all three functions at a mean of
-- 307ms in pg_stat_statements, the slowest real query in the database, on
-- the Darkroom's Year and All-time load path (PhotoService.swift). All three
-- validate the caller-supplied zone the same way:
--
--   SELECT name INTO v_tz FROM pg_timezone_names WHERE name = p_timezone;
--   IF v_tz IS NULL THEN v_tz := 'UTC'; END IF;
--
-- pg_timezone_names is a set-returning function that materialises the whole
-- IANA catalog (close to 1200 rows, each one computing an abbreviation and a
-- UTC offset) on every call, just to test membership of one string. This
-- runs on every Darkroom summary fetch, for every month bucket the client
-- asks about, regardless of whether p_timezone is valid.
--
-- The replacement asks Postgres directly whether the zone name is usable,
-- with no catalog scan:
--
--   BEGIN
--       PERFORM now() AT TIME ZONE p_timezone;
--       v_tz := p_timezone;
--   EXCEPTION WHEN invalid_parameter_value THEN
--       v_tz := 'UTC';
--   END;
--
-- Confirmed on the schema_bootstrap.sh --keep database (Supabase's own
-- Postgres 17 image): `select now() at time zone 'Not/AZone'` raises
-- invalid_parameter_value (SQLSTATE 22023), which plpgsql's EXCEPTION WHEN
-- clause matches by name, so an unrecognised zone still falls back to UTC.
--
-- NULL is not the same case: `AT TIME ZONE` with a NULL zone name does not
-- raise, it returns NULL like any other NULL-in-NULL-out SQL expression
-- (confirmed the same way), so the block above alone leaves v_tz NULL for a
-- NULL p_timezone. The old lookup did not have that gap: `... WHERE name =
-- p_timezone` never matches a NULL, so v_tz stayed NULL after the SELECT and
-- the IF caught it, landing on 'UTC'. With a NULL p_timezone, every local_ts
-- in the query below would come out NULL, date_trunc(NULL) is NULL, and
-- every row collapses into one NULL month bucket -- a real regression, not
-- a cosmetic one. Each function below guards p_timezone IS NULL before the
-- validation block for that reason, so the NULL case still yields v_tz =
-- 'UTC', matching production today.
--
-- Signatures, grants, volatility and SECURITY are all unchanged, so nothing
-- on the Swift side needs to change; this is a body-only replace.

CREATE OR REPLACE FUNCTION public.darkroom_month_counts(p_timezone text)
 RETURNS TABLE(month_start date, photo_count integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
DECLARE
    v_tz TEXT;
BEGIN
    IF p_timezone IS NULL THEN
        v_tz := 'UTC';
    ELSE
        BEGIN
            PERFORM now() AT TIME ZONE p_timezone;
            v_tz := p_timezone;
        EXCEPTION WHEN invalid_parameter_value THEN
            v_tz := 'UTC';
        END;
    END IF;

    RETURN QUERY
    SELECT
        date_trunc('month', (p.taken_at - interval '4 hours') AT TIME ZONE v_tz)::date AS month_start,
        count(*)::integer AS photo_count
    FROM public.photos p
    WHERE p.user_id = auth.uid()
      AND p.is_sorted = true
    GROUP BY 1
    ORDER BY 1;
END;
$function$;
REVOKE ALL ON FUNCTION public.darkroom_month_counts(p_timezone text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.darkroom_month_counts(p_timezone text) TO authenticated;

CREATE OR REPLACE FUNCTION public.darkroom_month_summary(p_timezone text, p_covers integer DEFAULT 4)
 RETURNS TABLE(month_start date, shot_count integer, night_count integer, developing_count integer, cover_paths text[])
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
DECLARE
    v_tz TEXT;
    v_covers INT;
BEGIN
    IF p_timezone IS NULL THEN
        v_tz := 'UTC';
    ELSE
        BEGIN
            PERFORM now() AT TIME ZONE p_timezone;
            v_tz := p_timezone;
        EXCEPTION WHEN invalid_parameter_value THEN
            v_tz := 'UTC';
        END;
    END IF;

    v_covers := LEAST(GREATEST(COALESCE(p_covers, 4), 1), 12);

    RETURN QUERY
    WITH shifted AS (
        SELECT
            p.taken_at,
            p.develops_at,
            COALESCE(p.thumb_path, p.storage_path) AS display_path,
            (p.taken_at - interval '4 hours') AT TIME ZONE v_tz AS local_ts
        FROM public.photos p
        WHERE p.user_id = auth.uid()
          AND p.is_sorted = true
    ),
    bucketed AS (
        SELECT
            date_trunc('month', local_ts)::date AS bucket_month,
            date_trunc('day', local_ts)::date AS night_start,
            taken_at,
            develops_at,
            display_path
        FROM shifted
    ),
    month_agg AS (
        SELECT
            bucket_month,
            count(*)::integer AS agg_shots,
            count(DISTINCT night_start)::integer AS agg_nights,
            count(*) FILTER (WHERE develops_at > now())::integer AS agg_developing
        FROM bucketed
        GROUP BY bucket_month
    ),
    night_first_shot AS (
        SELECT
            bucket_month,
            night_start,
            display_path,
            row_number() OVER (
                PARTITION BY bucket_month, night_start
                ORDER BY taken_at ASC
            ) AS rn_in_night
        FROM bucketed
    ),
    night_ranked AS (
        SELECT
            bucket_month,
            night_start,
            display_path,
            row_number() OVER (
                PARTITION BY bucket_month
                ORDER BY night_start ASC
            ) AS night_rank
        FROM night_first_shot
        WHERE rn_in_night = 1
    ),
    month_covers AS (
        SELECT
            bucket_month,
            array_agg(display_path ORDER BY night_start ASC) AS agg_covers
        FROM night_ranked
        WHERE night_rank <= v_covers
        GROUP BY bucket_month
    )
    SELECT
        m.bucket_month,
        m.agg_shots,
        m.agg_nights,
        m.agg_developing,
        COALESCE(c.agg_covers, ARRAY[]::text[])
    FROM month_agg m
    LEFT JOIN month_covers c ON c.bucket_month = m.bucket_month
    ORDER BY m.bucket_month;
END;
$function$;
REVOKE ALL ON FUNCTION public.darkroom_month_summary(p_timezone text, p_covers integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.darkroom_month_summary(p_timezone text, p_covers integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.darkroom_month_summary_v2(p_timezone text, p_covers integer DEFAULT 4)
 RETURNS TABLE(month_start date, shot_count integer, night_count integer, developing_count integer, cover_paths text[], top_cover_path text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
DECLARE
    v_tz TEXT;
    v_covers INT;
BEGIN
    IF p_timezone IS NULL THEN
        v_tz := 'UTC';
    ELSE
        BEGIN
            PERFORM now() AT TIME ZONE p_timezone;
            v_tz := p_timezone;
        EXCEPTION WHEN invalid_parameter_value THEN
            v_tz := 'UTC';
        END;
    END IF;

    v_covers := LEAST(GREATEST(COALESCE(p_covers, 4), 1), 12);

    RETURN QUERY
    WITH shifted AS (
        SELECT
            p.id AS photo_id,
            p.taken_at,
            p.develops_at,
            COALESCE(p.thumb_path, p.storage_path) AS display_path,
            (p.taken_at - interval '4 hours') AT TIME ZONE v_tz AS local_ts
        FROM public.photos p
        WHERE p.user_id = auth.uid()
          AND p.is_sorted = true
    ),
    bucketed AS (
        SELECT
            photo_id,
            date_trunc('month', local_ts)::date AS bucket_month,
            date_trunc('day', local_ts)::date AS night_start,
            taken_at,
            develops_at,
            display_path
        FROM shifted
    ),
    month_agg AS (
        SELECT
            bucket_month,
            count(*)::integer AS agg_shots,
            count(DISTINCT night_start)::integer AS agg_nights,
            count(*) FILTER (WHERE develops_at > now())::integer AS agg_developing
        FROM bucketed
        GROUP BY bucket_month
    ),
    reaction_counts AS (
        SELECT
            b.photo_id,
            b.bucket_month,
            b.taken_at,
            b.display_path,
            (COALESCE(pr.cnt, 0) + COALESCE(po.cnt, 0))::integer AS agg_reactions
        FROM bucketed b
        LEFT JOIN LATERAL (
            SELECT count(*) AS cnt
            FROM public.photo_reactions r
            WHERE r.photo_id = b.photo_id
        ) pr ON true
        LEFT JOIN LATERAL (
            SELECT count(*) AS cnt
            FROM public.posts po2
            JOIN public.post_reactions r2 ON r2.post_id = po2.id
            WHERE po2.photo_id = b.photo_id
        ) po ON true
    ),
    reacted_ranked AS (
        SELECT
            photo_id,
            bucket_month,
            taken_at,
            display_path,
            agg_reactions,
            row_number() OVER (
                PARTITION BY bucket_month
                ORDER BY agg_reactions DESC, taken_at DESC
            ) AS agg_reacted_rank
        FROM reaction_counts
        WHERE agg_reactions > 0
    ),
    top_reacted AS (
        SELECT photo_id, bucket_month, taken_at, display_path, agg_reacted_rank
        FROM reacted_ranked
        WHERE agg_reacted_rank <= v_covers
    ),
    reacted_selected_counts AS (
        SELECT bucket_month, count(*)::integer AS agg_reacted_selected
        FROM top_reacted
        GROUP BY bucket_month
    ),
    backfill_quota AS (
        SELECT
            m.bucket_month,
            (v_covers - COALESCE(rsc.agg_reacted_selected, 0)) AS agg_needed
        FROM month_agg m
        LEFT JOIN reacted_selected_counts rsc ON rsc.bucket_month = m.bucket_month
    ),
    backfill_pool AS (
        SELECT rc.photo_id, rc.bucket_month, rc.taken_at, rc.display_path
        FROM reaction_counts rc
        WHERE NOT EXISTS (
            SELECT 1 FROM top_reacted tr WHERE tr.photo_id = rc.photo_id
        )
    ),
    backfill_ranked AS (
        SELECT
            photo_id,
            bucket_month,
            taken_at,
            display_path,
            row_number() OVER (
                PARTITION BY bucket_month
                ORDER BY taken_at ASC
            ) AS agg_backfill_rank
        FROM backfill_pool
    ),
    backfill_selected AS (
        SELECT br.photo_id, br.bucket_month, br.taken_at, br.display_path, br.agg_backfill_rank
        FROM backfill_ranked br
        JOIN backfill_quota bq ON bq.bucket_month = br.bucket_month
        WHERE br.agg_backfill_rank <= bq.agg_needed
    ),
    final_covers AS (
        SELECT
            bucket_month, photo_id, taken_at, display_path,
            agg_reacted_rank AS agg_selection_order
        FROM top_reacted
        UNION ALL
        SELECT
            bucket_month, photo_id, taken_at, display_path,
            (v_covers + agg_backfill_rank) AS agg_selection_order
        FROM backfill_selected
    ),
    month_covers AS (
        SELECT
            bucket_month,
            array_agg(display_path ORDER BY taken_at ASC) AS agg_covers
        FROM final_covers
        GROUP BY bucket_month
    ),
    month_top_cover AS (
        SELECT bucket_month, display_path AS agg_top_cover
        FROM (
            SELECT
                bucket_month,
                display_path,
                row_number() OVER (
                    PARTITION BY bucket_month
                    ORDER BY agg_selection_order ASC
                ) AS agg_top_rank
            FROM final_covers
        ) ranked_final
        WHERE agg_top_rank = 1
    )
    SELECT
        m.bucket_month,
        m.agg_shots,
        m.agg_nights,
        m.agg_developing,
        COALESCE(c.agg_covers, ARRAY[]::text[]),
        tc.agg_top_cover
    FROM month_agg m
    LEFT JOIN month_covers c ON c.bucket_month = m.bucket_month
    LEFT JOIN month_top_cover tc ON tc.bucket_month = m.bucket_month
    ORDER BY m.bucket_month;
END;
$function$;
REVOKE ALL ON FUNCTION public.darkroom_month_summary_v2(p_timezone text, p_covers integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.darkroom_month_summary_v2(p_timezone text, p_covers integer) TO authenticated;

-- ============================================================
-- Folded in from supabase/migrations/2026-09-22_pi_hook_payload.sql (applied 2026-09-22)
-- ============================================================
-- The Pi hook relays the full inserted row to hooks.flim-app.com (2026-09-15_pi_hooks.sql). For
-- public.users that row carries email and invite_code, two columns no client is ever granted
-- and that the receiver drops at the door anyway. Strip them before the request leaves the
-- database, so the relay carries nothing the receiver does not use (audit, 2026-09-22).
create or replace function public.pi_hook_notify()
returns trigger
language plpgsql
security definer
set search_path = public, private, net
as $$
declare
  secret text;
  target text;
begin
  select value into secret from private.pi_hook_settings where key = 'secret';
  select value into target from private.pi_hook_settings where key = 'url';
  if secret is null then
    return NEW;   -- not configured on this database (e.g. the bootstrap test schema)
  end if;
  perform net.http_post(
    url     := coalesce(target, 'https://hooks.flim-app.com/supabase'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'X-Hook-Secret', secret),
    body    := jsonb_build_object(
                 'type', TG_OP, 'table', TG_TABLE_NAME, 'schema', TG_TABLE_SCHEMA,
                 'record', to_jsonb(NEW) - 'email' - 'invite_code', 'old_record', null),
    timeout_milliseconds := 5000);
  return NEW;
end $$;

revoke all on function public.pi_hook_notify() from public, anon, authenticated;

-- Folded in from supabase/migrations/2026-09-22_chapters_timezone.sql (applied 2026-09-23).
-- ============================================================
-- Chapters take the phone's time zone.
--
-- profile_chapters, chapter_photos and chapter_stats bucketed months and days
-- with a fixed four-hour shift (`taken_at - interval '4 hours'`, i.e. UTC-4,
-- Eastern daylight time with no winter change), and golden_hour and
-- night_shots read the hour in America/New_York outright. That was FLIM's
-- user base when Chapters shipped on 2026-09-03; it is not any more. The
-- 2026-09-22 audit's data pass found at least one active account whose
-- shooting, posting and reacting all fall silent in a window that is a normal
-- night's sleep at UTC+8 and midday in New York, so for that person "between
-- 10pm and 4am" counted their afternoon, the busiest day was off by one, and
-- a shot at 2am on the first of the month belonged to the wrong chapter.
--
-- Each function now takes p_timezone, an IANA zone name, the same parameter
-- and the same validation the Darkroom's month functions have used since
-- 2026-08-24 (darkroom_month_counts, darkroom_month_summary), so the two
-- surfaces that describe "your month" agree on where a month begins. The
-- app sends TimeZone.current.identifier (ChapterService.swift): the zone the
-- phone is in when the chapter is opened, which for the closing card after
-- your own reveal is your own. A viewer in another zone sees the owner's month
-- bucketed by the viewer's clock; the alternative, a stored per-user zone, is
-- a column and a write path FLIM does not have, and the difference is only
-- ever a shot taken within hours of a month boundary.
--
-- DEFAULT 'America/New_York', not UTC: a client that does not send the
-- parameter (build 395 and everything before it) keeps today's answers,
-- within an hour in winter, because the fixed shift never observed standard
-- time and the named zone does. The two-argument signatures are dropped so
-- PostgREST has one function to resolve a call to whether or not p_timezone
-- is in the body.
--
-- chapter_timezone(text) is the validator: NULL and an unknown name both fall
-- back to the default. It asks Postgres directly whether the name is usable
-- (`now() AT TIME ZONE p_timezone` raises invalid_parameter_value, SQLSTATE
-- 22023, for a name it does not know) rather than scanning pg_timezone_names,
-- the 300ms catalog walk the 2026-09-22_darkroom_timezone_validation
-- migration took out of the Darkroom's path. The three functions stay
-- LANGUAGE sql and read the resolved zone once through a one-row `tz` CTE
-- (an uncorrelated scalar subquery is an InitPlan, evaluated once per call),
-- so nothing about their plans or their grants changes.
--
-- Same DROP FUNCTION IF EXISTS + CREATE OR REPLACE + re-grant dance as every
-- prior return-shape change to these functions. Safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION public.chapter_timezone(p_timezone text)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
BEGIN
    IF p_timezone IS NULL THEN
        RETURN 'America/New_York';
    END IF;
    PERFORM now() AT TIME ZONE p_timezone;
    RETURN p_timezone;
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN 'America/New_York';
END;
$$;

COMMENT ON FUNCTION public.chapter_timezone(text) IS
    'The IANA zone Chapters bucket a month in: the caller''s if Postgres knows it, America/New_York otherwise.';

-- ---- profile_chapters --------------------------------------------------------

DROP FUNCTION IF EXISTS public.profile_chapters(uuid);

CREATE OR REPLACE FUNCTION public.profile_chapters(p_profile_id uuid, p_timezone text DEFAULT 'America/New_York')
 RETURNS TABLE(month_start date, shot_count integer, roll_count integer, cover_paths text[], first_shot_at timestamp with time zone, last_shot_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH tz AS (
        SELECT public.chapter_timezone(p_timezone) AS z
    ),
    source AS (
        SELECT p.id, po.taken_at, p.roll_id, p.quality, p.is_miss,
               COALESCE(po.thumb_path, po.storage_path) AS display_path
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
          AND public.post_visible_to(auth.uid(), po.id, po.user_id)
    ),
    bucketed AS (
        SELECT
            date_trunc('month', taken_at AT TIME ZONE (SELECT z FROM tz))::date AS bucket_month,
            taken_at, roll_id, display_path, quality, is_miss
        FROM source
    ),
    ranked_covers AS (
        SELECT bucket_month, display_path,
               row_number() OVER (
                   PARTITION BY bucket_month
                   ORDER BY quality DESC NULLS LAST, taken_at DESC
               ) AS rn
        FROM bucketed
        WHERE NOT is_miss
    )
    SELECT
        b.bucket_month,
        count(*)::integer,
        count(DISTINCT b.roll_id) FILTER (WHERE b.roll_id IS NOT NULL)::integer,
        COALESCE(
            (SELECT array_agg(rc.display_path ORDER BY rc.rn)
             FROM ranked_covers rc
             WHERE rc.bucket_month = b.bucket_month AND rc.rn <= 4),
            ARRAY[]::text[]
        ),
        min(b.taken_at),
        max(b.taken_at)
    FROM bucketed b
    GROUP BY b.bucket_month
    ORDER BY b.bucket_month DESC;
$function$;

REVOKE ALL ON FUNCTION public.profile_chapters(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.profile_chapters(uuid, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.profile_chapters(uuid, text) TO authenticated;

-- ---- chapter_photos ----------------------------------------------------------

DROP FUNCTION IF EXISTS public.chapter_photos(uuid, date);

CREATE OR REPLACE FUNCTION public.chapter_photos(p_profile_id uuid, p_month_start date, p_timezone text DEFAULT 'America/New_York')
 RETURNS TABLE(id uuid, taken_at timestamp with time zone, thumb_path text, feed_path text, storage_path text, roll_id uuid, roll_name text, post_id uuid, quality real, phash bigint, sharpness real, is_miss boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH tz AS (
        SELECT public.chapter_timezone(p_timezone) AS z
    ),
    source AS (
        SELECT p.id, po.taken_at, po.thumb_path, po.feed_path, po.storage_path, p.roll_id,
               po.id AS post_id, p.quality, p.phash, p.sharpness, p.is_miss
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
          AND public.post_visible_to(auth.uid(), po.id, po.user_id)
    )
    SELECT s.id, s.taken_at, s.thumb_path, s.feed_path, s.storage_path, s.roll_id, r.name, s.post_id,
           s.quality, s.phash, s.sharpness, s.is_miss
    FROM source s
    LEFT JOIN public.rolls r ON r.id = s.roll_id
    WHERE date_trunc('month', s.taken_at AT TIME ZONE (SELECT z FROM tz))::date = p_month_start
    ORDER BY s.taken_at ASC
    LIMIT 1000;
$function$;

REVOKE ALL ON FUNCTION public.chapter_photos(uuid, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.chapter_photos(uuid, date, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.chapter_photos(uuid, date, text) TO authenticated;

-- ---- chapter_stats -----------------------------------------------------------
-- Body as 2026-09-13_followers_only_reads.sql left it, with every
-- `- interval '4 hours' AT TIME ZONE 'utc'` and every 'America/New_York'
-- replaced by the resolved zone. Nothing else moves.

DROP FUNCTION IF EXISTS public.chapter_stats(uuid, date);

CREATE OR REPLACE FUNCTION public.chapter_stats(p_profile_id uuid, p_month_start date, p_timezone text DEFAULT 'America/New_York')
 RETURNS TABLE(stat_key text, value_int integer, value_text text, photo_id uuid, photo_thumb_path text, post_id uuid, user_id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH tz AS (
        SELECT public.chapter_timezone(p_timezone) AS z
    ),
    source AS (
        -- Byte-for-byte the same predicate as chapter_photos' own source CTE,
        -- narrowed to the one month up front so every CTE below it is already
        -- scoped correctly.
        SELECT po.id AS post_id, p.id AS photo_id, po.taken_at, p.roll_id,
               COALESCE(po.thumb_path, po.storage_path) AS display_path
        FROM public.posts po
        JOIN public.photos p ON p.id = po.photo_id
        WHERE po.user_id = p_profile_id
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
          AND public.post_visible_to(auth.uid(), po.id, po.user_id)
          AND date_trunc('month', po.taken_at AT TIME ZONE (SELECT z FROM tz))::date = p_month_start
    ),
    reaction_counts AS (
        SELECT s.post_id, s.photo_id, s.display_path, s.taken_at, count(*) AS cnt
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        GROUP BY s.post_id, s.photo_id, s.display_path, s.taken_at
    ),
    comment_counts AS (
        SELECT s.post_id, s.photo_id, s.display_path, s.taken_at, count(*) AS cnt
        FROM source s
        JOIN public.post_comments pc ON pc.post_id = s.post_id
        GROUP BY s.post_id, s.photo_id, s.display_path, s.taken_at
    ),
    reaction_emoji AS (
        SELECT pr.emoji, count(*) AS cnt
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        GROUP BY pr.emoji
    ),
    day_bucketed AS (
        SELECT s.photo_id, s.post_id, s.display_path, s.taken_at,
               date_trunc('day', s.taken_at AT TIME ZONE (SELECT z FROM tz))::date AS shot_day
        FROM source s
    ),
    day_counts AS (
        SELECT shot_day, count(*) AS cnt FROM day_bucketed GROUP BY shot_day
    ),
    streaks AS (
        -- Classic gaps-and-islands: within a sequence of distinct days, a run of
        -- CONSECUTIVE days shares the same (day - row_number()) value.
        SELECT shot_day, shot_day - (row_number() OVER (ORDER BY shot_day))::int AS grp
        FROM (SELECT DISTINCT shot_day FROM day_bucketed) d
    ),
    streak_lengths AS (
        SELECT grp, count(*) AS len FROM streaks GROUP BY grp
    ),
    roll_ids AS (
        SELECT DISTINCT roll_id FROM source WHERE roll_id IS NOT NULL
    ),
    -- ---- biggest_fan ----
    fan_counts AS (
        SELECT pr.user_id AS reactor_id, count(*) AS cnt, max(pr.created_at) AS last_reacted_at
        FROM source s
        JOIN public.post_reactions pr ON pr.post_id = s.post_id
        WHERE pr.user_id <> p_profile_id
        GROUP BY pr.user_id
    ),
    -- ---- top_given_reaction (owner's own behaviour, source CTE does not apply) ----
    given_reactions AS (
        SELECT pr.emoji, count(*) AS cnt
        FROM public.post_reactions pr
        JOIN public.posts po ON po.id = pr.post_id
        WHERE pr.user_id = p_profile_id
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND date_trunc('month', pr.created_at AT TIME ZONE (SELECT z FROM tz))::date = p_month_start
        GROUP BY pr.emoji
    ),
    -- ---- golden_hour ----
    hour_counts AS (
        SELECT EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE (SELECT z FROM tz)))::int AS hr, count(*) AS cnt
        FROM source s
        GROUP BY hr
    ),
    -- ---- roll_mvp: same visibility predicate as the "photos: roll members can
    -- read shared" storage policy, not the simpler unfiltered people_shot_with
    -- count -- see 2026-09-05_chapter_stats_more.sql for why. ----
    roll_mvp_counts AS (
        SELECT p.user_id AS shooter_id, count(*) AS cnt
        FROM public.photos p
        WHERE p.roll_id IN (SELECT roll_id FROM roll_ids)
          AND p.user_id <> p_profile_id
          AND NOT p.hidden
          AND public.is_roll_member(p.roll_id)
          AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)
        GROUP BY p.user_id
    ),
    -- ---- longest_gap ----
    distinct_days AS (
        SELECT DISTINCT shot_day FROM day_bucketed
    ),
    day_gaps AS (
        SELECT shot_day, shot_day - LAG(shot_day) OVER (ORDER BY shot_day) AS gap_days
        FROM distinct_days
    ),
    gap_pick AS (
        SELECT shot_day, gap_days
        FROM day_gaps
        WHERE gap_days IS NOT NULL
        ORDER BY gap_days DESC, shot_day ASC
        LIMIT 1
    ),
    gap_ending_photo AS (
        -- The earliest shot on the day that ended the gap (first shot back
        -- after the drought), matched back to day_bucketed rather than
        -- re-deriving shot_day from taken_at a second time.
        SELECT db.photo_id, db.display_path, db.post_id, gp.gap_days
        FROM gap_pick gp
        JOIN day_bucketed db ON db.shot_day = gp.shot_day
        ORDER BY db.taken_at ASC
        LIMIT 1
    ),
    stats (stat_key, value_int, value_text, photo_id, photo_thumb_path, post_id, user_id) AS (
        (SELECT 'shots'::text, count(*)::int, NULL::text, NULL::uuid, NULL::text, NULL::uuid, NULL::uuid
         FROM source
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'reactions_received', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s JOIN public.post_reactions pr ON pr.post_id = s.post_id
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'comments_received', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s JOIN public.post_comments pc ON pc.post_id = s.post_id
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'most_reacted', rc.cnt::int, NULL, rc.photo_id, rc.display_path, rc.post_id, NULL
         FROM reaction_counts rc
         ORDER BY rc.cnt DESC, rc.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'most_commented', cc.cnt::int, NULL, cc.photo_id, cc.display_path, cc.post_id, NULL
         FROM comment_counts cc
         ORDER BY cc.cnt DESC, cc.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'top_reaction', re.cnt::int, re.emoji, NULL, NULL, NULL, NULL
         FROM reaction_emoji re
         ORDER BY re.cnt DESC, re.emoji ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'busiest_day', dc.cnt::int, to_char(dc.shot_day, 'YYYY-MM-DD'), NULL, NULL, NULL, NULL
         FROM day_counts dc
         ORDER BY dc.cnt DESC, dc.shot_day DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'night_shots', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM source s
         WHERE EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE (SELECT z FROM tz))) >= 22
            OR EXTRACT(HOUR FROM (s.taken_at AT TIME ZONE (SELECT z FROM tz))) < 4
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'streak_days', max(len)::int, NULL, NULL, NULL, NULL, NULL
         FROM streak_lengths)

        UNION ALL
        (SELECT 'rolls_count', count(*)::int, NULL, NULL, NULL, NULL, NULL
         FROM roll_ids
         HAVING count(*) > 0)

        UNION ALL
        (SELECT 'people_shot_with', count(DISTINCT rm.user_id)::int, NULL, NULL, NULL, NULL, NULL
         FROM public.roll_members rm
         WHERE rm.roll_id IN (SELECT roll_id FROM roll_ids)
           AND rm.user_id <> p_profile_id
         HAVING count(DISTINCT rm.user_id) > 0)

        UNION ALL
        (SELECT 'first_shot', NULL, NULL, s.photo_id, s.display_path, s.post_id, NULL
         FROM source s
         ORDER BY s.taken_at ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'last_shot', NULL, NULL, s.photo_id, s.display_path, s.post_id, NULL
         FROM source s
         ORDER BY s.taken_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'biggest_fan', fc.cnt::int, u.username, NULL, NULL, NULL, fc.reactor_id
         FROM fan_counts fc
         JOIN public.users u ON u.id = fc.reactor_id
         WHERE NOT public.is_blocked_either_way(auth.uid(), fc.reactor_id)
         ORDER BY fc.cnt DESC, fc.last_reacted_at DESC
         LIMIT 1)

        UNION ALL
        (SELECT 'top_given_reaction', gr.cnt::int, gr.emoji, NULL, NULL, NULL, NULL
         FROM given_reactions gr
         ORDER BY gr.cnt DESC, gr.emoji ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'golden_hour', hc.hr::int, hc.cnt::text, NULL, NULL, NULL, NULL
         FROM hour_counts hc
         WHERE (SELECT count(*) FROM source) >= 3
         ORDER BY hc.cnt DESC, hc.hr ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'roll_mvp', rmc.cnt::int, u.username, NULL, NULL, NULL, rmc.shooter_id
         FROM roll_mvp_counts rmc
         JOIN public.users u ON u.id = rmc.shooter_id
         ORDER BY rmc.cnt DESC, u.username ASC
         LIMIT 1)

        UNION ALL
        (SELECT 'longest_gap', gep.gap_days::int, NULL, gep.photo_id, gep.display_path, gep.post_id, NULL
         FROM gap_ending_photo gep
         WHERE gep.gap_days >= 3)
    ),
    owner_pick AS (
        SELECT chapter_public_stats FROM public.users WHERE id = p_profile_id
    )
    SELECT st.stat_key, st.value_int, st.value_text, st.photo_id, st.photo_thumb_path, st.post_id, st.user_id
    FROM stats st
    WHERE auth.uid() = p_profile_id
       OR EXISTS (
            SELECT 1 FROM owner_pick op
            WHERE COALESCE(array_length(op.chapter_public_stats, 1), 0) = 0
               OR st.stat_key = ANY(op.chapter_public_stats)
          );
$function$;

REVOKE ALL ON FUNCTION public.chapter_stats(uuid, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.chapter_stats(uuid, date, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.chapter_stats(uuid, date, text) TO authenticated;

-- Folded in from supabase/migrations/2026-09-22_display_name_length.sql (applied 2026-09-23).
-- ============================================================
-- users.display_name gets a ceiling.
--
-- Signup accepted a display name of any length and the profile's Name sheet
-- cut it to 40 on save without saying so (found 2026-09-22 from a tester's
-- report); the column itself is plain text with no rule, so whichever client
-- wrote last decided. The app now keeps 40 characters in both fields as they
-- are typed (AuthService.displayNameMaxLength); this is the column's own copy
-- of that rule, so no client can write past it.
--
-- 100, not 40: Postgres counts code points and the phone counts characters as
-- a person sees them. A flag is one character on screen and two code points
-- here; a family emoji is one and seven. 100 lets any 40-character name
-- through and still stops a runaway write. NULL stays allowed: the name is
-- optional. Every existing value is 11 characters or under (checked in
-- production 2026-09-22), so the constraint validates on add.
-- ============================================================

ALTER TABLE public.users
    DROP CONSTRAINT IF EXISTS users_display_name_length_check,
    ADD CONSTRAINT users_display_name_length_check
        CHECK (display_name IS NULL OR char_length(display_name) <= 100);

-- Folded in from supabase/migrations/2026-08-26_index_hygiene.sql (applied 2026-08-26; folded 2026-09-23 when
-- the tripwire function below needed post_reactions.push_sent, which only this migration creates).
-- ============================================================
-- Migration: index hygiene, from the 2026-08-26 database audit.
-- Four items, all additive except one deliberate index REPLACEMENT
-- whose predecessor becomes a strict prefix-subset (see item 1).
-- Idempotent; safe to re-run.
--
-- 1. THE PERSONAL-PHOTOS COMPOSITE. Every hot personal query filters
--    user_id AND is_sorted and orders taken_at DESC, id DESC (the
--    keyset), but photos_user_idx only covers (user_id, taken_at DESC):
--    is_sorted is filtered row-by-row after the index, and the keyset's
--    id tiebreak has no index backing. The new composite serves
--    fetchPersonalPhotos (both variants), fetchDarkroom, fetchUnsorted,
--    personalPhotoCount, AND the initial scan of darkroom_month_counts /
--    darkroom_month_summary. photos_user_idx then duplicates a prefix of
--    it and is dropped so photo writes do not pay for two indexes where
--    one serves.
--
-- 2. THE MISSING push_sent PARTIAL on photos. Every other push-scanned
--    table (post_tags, follows, photo_reactions, post_comments,
--    photo_comments, comment_likes, photo_reports, user_reports) carries
--    a WHERE flag = FALSE partial index for its cron scan; photos, the
--    largest table, scanned every 5 minutes by send-develop-push, is the
--    one that does not. Same pattern, overdue.
--
-- 3. post_reactions.push_sent DRIFT FIX. send-social-push reads and
--    writes this column in production, but no migration and no
--    schema.sql statement creates it: a fresh environment built from the
--    repo would break the reaction-push path. ADD COLUMN IF NOT EXISTS
--    restores repo/production parity (a no-op in production, where the
--    column already exists), and the partial index matches its siblings.
--
-- 4. THE UNDEVELOPED PARTIAL. mark_developed_photos() flips
--    is_developed with no index support: a sequential scan of photos on
--    every run. The partial keeps that scan bounded to the (small) set
--    of still-developing rows.
--    OWNER STEP, separate from this paste: the cron schedule for
--    mark_developed_photos is not tracked anywhere in the repo. Check
--    Dashboard -> Database -> Cron Jobs for its cadence and record it in
--    the next migration touching crons.
-- ============================================================

-- 1. Personal-photos composite, then retire the redundant prefix index.
CREATE INDEX IF NOT EXISTS photos_user_sorted_taken_idx
    ON public.photos (user_id, is_sorted, taken_at DESC, id DESC);
DROP INDEX IF EXISTS public.photos_user_idx;

-- 2. The develop-push cron's scan.
CREATE INDEX IF NOT EXISTS photos_unpushed_develop_idx
    ON public.photos (push_sent) WHERE push_sent = FALSE;

-- 3. Repo/production drift fix + the sibling-pattern partial.
ALTER TABLE public.post_reactions
    ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT FALSE;
CREATE INDEX IF NOT EXISTS post_reactions_unpushed_idx
    ON public.post_reactions (push_sent) WHERE push_sent = FALSE;

-- 4. The developed-flag flip's scan.
CREATE INDEX IF NOT EXISTS photos_undeveloped_idx
    ON public.photos (develops_at) WHERE is_developed = FALSE;

-- Folded in from supabase/migrations/2026-09-23_tripwire_numbers.sql (applied 2026-09-23).
-- The four inputs of the weekly tripwire's arithmetic (scripts/tripwire_check.sh), callable by
-- service role only, the same shape as r2_watch_numbers(): the check runs from a script with the
-- long-lived service key, so the /tripwire skill judges the numbers instead of computing them.
--
--   pg_net_bytes          size of net._http_response; over 20 MB means the cleanup cron stopped
--   crons                 every cron.job with its schedule and active flag, for cadence drift
--   push_backlog_over_1h  rows the push crons poll that are still unsent an hour after they were
--                         written (every push_sent table send-social-push reads, plus developed
--                         roll photos), which the poll should never leave behind
--   db_bytes              pg_database_size, compared against the last logged week
create or replace function public.tripwire_numbers()
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $$
  select jsonb_build_object(
    'pg_net_bytes', (select pg_total_relation_size('net._http_response')),
    'crons', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'jobname', j.jobname, 'schedule', j.schedule, 'active', j.active
             ) order by j.jobname), '[]'::jsonb)
      from cron.job j
    ),
    'push_backlog_over_1h', (
      -- Every table send-social-push polls on push_sent (plus the develop push's photos),
      -- counting only rows older than an hour so a row the next two-minute run will take
      -- is not a backlog. earned_badges is polled too but has no created_at; it is left out.
      (select count(*) from public.post_comments          where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.post_reactions         where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.posts                  where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.post_tags              where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.comment_likes          where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.photo_comments         where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.photo_reactions        where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.follows                where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.photo_reports          where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.user_reports           where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.ops_alerts             where not push_sent and created_at < now() - interval '1 hour')
    + (select count(*) from public.roll_follow_up_invites where not push_sent and created_at < now() - interval '1 hour')
    + (select count(distinct roll_id) from public.photos
        where roll_id is not null and push_sent = false and develops_at < now() - interval '1 hour')
    ),
    'db_bytes', (select pg_database_size(current_database()))
  );
$$;
revoke all on function public.tripwire_numbers() from public, anon, authenticated;
-- Revoking PUBLIC strips the default grant service_role rode in on; it needs its own.
grant execute on function public.tripwire_numbers() to service_role;

-- Folded in from supabase/migrations/2026-09-23_record_posts_seen.sql (applied 2026-09-23).
-- Feed seen-marks land through a function instead of a plain upsert (2026-09-23).
--
-- post_seen.post_id references posts, so the client's 500-row upsert failed as a whole the
-- moment one mark was for a post deleted since, every flush, until that mark aged out a day
-- later; and the client's age rule then dropped every OTHER mark older than a day in the
-- batch too, permanently, so the server never learned those days were read and the feed
-- header counted them again after the next reload. This inserts only the ids that still
-- exist and answers with them; a mark for a post that is gone has nothing to land on and the
-- client settles it.
--
-- SECURITY INVOKER on purpose: "exists" means "exists for this viewer" under the posts
-- policy, which is the same policy feed_unseen_count() counts under, so a post the viewer
-- cannot see is neither counted nor recorded, and the two never disagree. The insert runs
-- under post_seen's own "record own" policy; user_id is auth.uid() and nothing else.
-- Data-modifying CTEs run exactly once whether or not the final SELECT reads them.
CREATE OR REPLACE FUNCTION public.record_posts_seen(p_post_ids uuid[], p_seen_at timestamptz[])
RETURNS uuid[]
LANGUAGE sql
SECURITY INVOKER
SET search_path = public
AS $$
    WITH input AS (
        SELECT t.id, t.seen_at
        FROM unnest(p_post_ids, p_seen_at) AS t(id, seen_at)
        WHERE t.id IS NOT NULL
    ),
    live AS (
        SELECT i.id, COALESCE(i.seen_at, now()) AS seen_at
        FROM input i
        WHERE EXISTS (SELECT 1 FROM public.posts p WHERE p.id = i.id)
    ),
    ins AS (
        INSERT INTO public.post_seen (user_id, post_id, seen_at)
        SELECT auth.uid(), l.id, l.seen_at FROM live l
        ON CONFLICT (user_id, post_id) DO NOTHING
        RETURNING post_id
    )
    SELECT COALESCE(array_agg(l.id), '{}'::uuid[]) FROM live l;
$$;
REVOKE ALL ON FUNCTION public.record_posts_seen(uuid[], timestamptz[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_posts_seen(uuid[], timestamptz[]) TO authenticated;

-- Folded in from supabase/migrations/2026-09-24_account_purge_complete.sql.
-- Account deletion removes every byte, server side (2026-09-24, repository audit finding 1).
--
-- The client now calls delete_account() as its ONLY deletion step, so the server owns byte
-- removal end to end. Two gaps closed here:
--
-- (a) A roll cover could keep a deleted photo alive forever. rolls.cover_path is one of the
--     roll's own photos (lock_roll_cover_to_roll accepts any of its three renditions; the app
--     writes storage_path), but nothing cleared it when that photo went away. The object stayed
--     "referenced", so the orphan sweep never removed it, and every other member saw a broken
--     cover because the shared-read storage policy needs the photo row. That happened on an
--     ordinary photo delete and on account deletion (photos cascade from users) alike.
--
-- (b) A deleted account's objects waited behind the 48h age check and counted toward the
--     sweep's 500-object HARD_CAP, so any account with more than about 170 photos stopped the
--     whole daily sweep until someone ran it by hand. An object whose top-level folder is the id
--     of no current account is dead by construction: the account is gone, and the storage
--     insert policy only ever lets a signed-in user write under their own id, so nothing
--     legitimate can land there again.
-- ============================================================

-- ---------------------------------------------------------------------------
-- (a) Clear a roll cover when the photo it shows is deleted.
--
-- Exact equality on the deleted photo's own paths and nothing broader. The NOT EXISTS keeps a
-- cover that another surviving photo row still carries (a duplicate path should not exist,
-- since lock_photo_paths_to_owner pins paths to the owner's folder, but clearing a cover that
-- still resolves would be a visible regression for no gain). Runs as the definer because the
-- rolls touched belong to other people (the roll creator), who never granted the deleter
-- UPDATE on them; lock_roll_cover_to_roll lets a NULL through, so this write is not refused.
-- ---------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS rolls_cover_path_idx ON public.rolls (cover_path) WHERE cover_path IS NOT NULL;

CREATE OR REPLACE FUNCTION public.clear_roll_cover_on_photo_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE public.rolls r
    SET cover_path = NULL
    WHERE r.cover_path IS NOT NULL
      AND r.cover_path IN (OLD.storage_path, OLD.thumb_path, OLD.feed_path)
      AND NOT EXISTS (
          SELECT 1 FROM public.photos p
          WHERE p.storage_path = r.cover_path
             OR p.thumb_path   = r.cover_path
             OR p.feed_path    = r.cover_path
      );
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.clear_roll_cover_on_photo_delete() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS clear_roll_cover_on_photo_delete_trigger ON public.photos;
CREATE TRIGGER clear_roll_cover_on_photo_delete_trigger
    AFTER DELETE ON public.photos
    FOR EACH ROW EXECUTE FUNCTION public.clear_roll_cover_on_photo_delete();

-- ---------------------------------------------------------------------------
-- (b) Dead-owner objects: one definition, used by both sweep functions below.
--
-- Dead means ALL of:
--   * bucket `photos`, and the top-level folder is a lower-case uuid (the only shape the
--     insert policy can produce: it compares against auth.uid()::text). Anything else falls
--     through to the ordinary age-and-cap path, never to this one;
--   * that uuid is neither a public.users id NOR an auth.users id. auth.users is checked too
--     because public.users is written by the client at the end of onboarding, so a brand-new
--     account has an auth row, and can upload, before it has a profile row;
--   * the name is referenced by no path column (the same list list_orphaned_photos_objects
--     uses). Belt and braces: a referenced object is never removed by this path;
--   * public.users is not empty. A sanity stop: if the table ever read empty, every object in
--     the bucket would look dead.
-- No age threshold: a dead owner has no upload in flight. If a column that can hold a
-- `photos` object name is ever added, it MUST be added to BOTH unions in this file.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._dead_owner_photos_objects()
RETURNS TABLE (object_name TEXT, size_bytes BIGINT, created_at TIMESTAMPTZ)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH live_owners AS (
        SELECT id::text AS id FROM public.users
        UNION SELECT id::text FROM auth.users
    ),
    referenced AS (
        SELECT storage_path AS p FROM public.photos WHERE storage_path IS NOT NULL
        UNION SELECT thumb_path  FROM public.photos WHERE thumb_path  IS NOT NULL
        UNION SELECT feed_path   FROM public.photos WHERE feed_path   IS NOT NULL
        UNION SELECT storage_path FROM public.posts WHERE storage_path IS NOT NULL
        UNION SELECT thumb_path   FROM public.posts WHERE thumb_path   IS NOT NULL
        UNION SELECT feed_path    FROM public.posts WHERE feed_path    IS NOT NULL
        UNION SELECT avatar_path FROM public.users WHERE avatar_path IS NOT NULL
        UNION SELECT cover_path  FROM public.users WHERE cover_path  IS NOT NULL
        UNION SELECT cover_path  FROM public.rolls WHERE cover_path  IS NOT NULL
    )
    SELECT o.name, (o.metadata ->> 'size')::BIGINT, o.created_at
    FROM storage.objects o
    WHERE o.bucket_id = 'photos'
      AND EXISTS (SELECT 1 FROM public.users)
      AND split_part(o.name, '/', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      AND split_part(o.name, '/', 1) NOT IN (SELECT id FROM live_owners)
      AND o.name NOT IN (SELECT p FROM referenced);
$$;
REVOKE ALL ON FUNCTION public._dead_owner_photos_objects() FROM PUBLIC, anon, authenticated;

-- What the sweep deletes first, oldest first, bounded per run.
CREATE OR REPLACE FUNCTION public.list_dead_owner_photos_objects(
    p_max_rows INTEGER DEFAULT 5000
)
RETURNS TABLE (object_name TEXT, size_bytes BIGINT, created_at TIMESTAMPTZ)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT d.object_name, d.size_bytes, d.created_at
    FROM public._dead_owner_photos_objects() d
    ORDER BY d.created_at ASC
    LIMIT p_max_rows;
$$;
REVOKE ALL ON FUNCTION public.list_dead_owner_photos_objects(INTEGER) FROM PUBLIC, anon, authenticated;

-- The ordinary orphan list, now WITHOUT dead-owner objects, so they neither wait 48h nor count
-- toward the sweep's HARD_CAP. Same signature and return shape as before, so CREATE OR REPLACE
-- is enough and the currently deployed sweep keeps working until it is redeployed (in that
-- window dead-owner objects are simply held back, not lost).
CREATE OR REPLACE FUNCTION public.list_orphaned_photos_objects(
    p_min_age_hours INTEGER DEFAULT 48,
    p_max_rows      INTEGER DEFAULT 5000
)
RETURNS TABLE (
    object_name TEXT,
    size_bytes  BIGINT,
    created_at  TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH referenced AS (
        SELECT storage_path AS p FROM public.photos WHERE storage_path IS NOT NULL
        UNION SELECT thumb_path  FROM public.photos WHERE thumb_path  IS NOT NULL
        UNION SELECT feed_path   FROM public.photos WHERE feed_path   IS NOT NULL
        UNION SELECT storage_path FROM public.posts WHERE storage_path IS NOT NULL
        UNION SELECT thumb_path   FROM public.posts WHERE thumb_path   IS NOT NULL
        UNION SELECT feed_path    FROM public.posts WHERE feed_path    IS NOT NULL
        UNION SELECT avatar_path FROM public.users WHERE avatar_path IS NOT NULL
        UNION SELECT cover_path  FROM public.users WHERE cover_path  IS NOT NULL
        UNION SELECT cover_path  FROM public.rolls WHERE cover_path  IS NOT NULL
    )
    SELECT o.name, (o.metadata ->> 'size')::BIGINT, o.created_at
    FROM storage.objects o
    WHERE o.bucket_id = 'photos'
      AND o.created_at < now() - make_interval(hours => p_min_age_hours)
      AND o.name NOT IN (SELECT p FROM referenced)
      AND o.name NOT IN (SELECT d.object_name FROM public._dead_owner_photos_objects() d)
    ORDER BY o.created_at ASC
    LIMIT p_max_rows;
$$;
REVOKE ALL ON FUNCTION public.list_orphaned_photos_objects(INTEGER, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_orphaned_photos_objects(INTEGER, INTEGER) FROM anon, authenticated;

-- Folded in from supabase/migrations/2026-09-25_spotlight.sql (applied 2026-09-25).
-- Spotlight (1.6), the server (2026-09-25). docs/SPOTLIGHT_1_6_PLAN.md is the spec: "Edge cases
-- and races" items 1 to 27 and "The contract".
--
-- People put one frame a week up from their own post's menu. Only the owner sees what was put
-- up. After the week closes (Monday 04:00 America/New_York) the owner chooses up to six and
-- publishes, and the chosen frames are shown to everyone signed in: the photograph, its
-- reactions, and reacting. Comments, tags, page reads and chapters keep the follower rule.
--
-- How the one exception is drawn. Every post read ends in post_visible_to (followers, the
-- author, tagged people). This file adds a second, separate predicate,
-- spotlight_post_public(post, viewer), and ORs it in at exactly two places: the posts SELECT
-- policy and the storage read policy for post images. Reactions need no edit of their own:
-- "post_reactions: readable" and "post_reactions: add own" both require the parent row through
-- EXISTS (SELECT ... FROM posts), which runs the posts policy, so they widen with it. Comments
-- and tags ALSO reach posts through that same EXISTS, so they would have widened silently; their
-- policies are restated here with post_visible_to written into the EXISTS, which is the rule
-- they already had, now explicit instead of inherited. Comment likes reach posts only through
-- post_comments, so the comments policy holds them too. post_visible_to itself is untouched, so
-- every definer function that asks it (chapters, suggestions, page reads) keeps the follower
-- rule without an edit.
--
-- Safe to re-run: IF NOT EXISTS, CREATE OR REPLACE, DROP ... IF EXISTS before every recreate.
-- Nothing here deletes or rewrites existing rows.

-- ---------------------------------------------------------------------------
-- 1. Tables. RLS on, no policies, no client privileges at all (TRUNCATE is not governed by RLS,
--    so the REVOKE is what stops it). Every read and write goes through a definer function below.
--    No path columns: paths come through the posts join at read time, so they can never go stale
--    and the storage sweeps never see a second copy.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.spotlight_weeks (
    week_key     DATE PRIMARY KEY,          -- the Monday the week starts on (04:00 Eastern)
    published_at TIMESTAMPTZ,               -- NULL until the owner publishes
    note         TEXT
);
ALTER TABLE public.spotlight_weeks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.spotlight_weeks FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.spotlight_entries (
    id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    post_id    UUID NOT NULL UNIQUE REFERENCES public.posts(id) ON DELETE CASCADE,
    user_id    UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    week_key   DATE NOT NULL,
    put_up_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    chosen_at  TIMESTAMPTZ,
    removed_at TIMESTAMPTZ,
    push_sent  BOOLEAN NOT NULL DEFAULT FALSE,
    UNIQUE (user_id, week_key)
);
ALTER TABLE public.spotlight_entries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.spotlight_entries FROM PUBLIC, anon, authenticated;

-- post_id and (user_id, week_key) are covered by their UNIQUE indexes. This one serves the
-- public reads, the policy helper's published branch and the push poll, all of which only ever
-- look at chosen rows.
CREATE INDEX IF NOT EXISTS spotlight_entries_chosen_week_idx
    ON public.spotlight_entries (week_key) WHERE chosen_at IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 2. The week. A week runs from Monday 04:00 to the next Monday 04:00, America/New_York, so a
--    frame from Sunday 23:50 can still go up until 04:00. DST changes fall on Sunday 02:00 and
--    never meet the boundary. The client never does this math: the RPCs return the bounds.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.spotlight_week_key(p_ts TIMESTAMPTZ)
RETURNS DATE
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT (date_trunc('week', (p_ts AT TIME ZONE 'America/New_York') - INTERVAL '4 hours'))::date;
$$;
REVOKE ALL ON FUNCTION public.spotlight_week_key(TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;

-- The instant a week starts (its Monday, 04:00 Eastern). The close of week k is the start of k + 7.
CREATE OR REPLACE FUNCTION public._spotlight_week_start(p_week DATE)
RETURNS TIMESTAMPTZ
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT (p_week::timestamp + INTERVAL '4 hours') AT TIME ZONE 'America/New_York';
$$;
REVOKE ALL ON FUNCTION public._spotlight_week_start(DATE) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. The one widening. TRUE for a chosen, unremoved entry in a published week (anyone signed
--    in), or for the owner on any unremoved entry (so the queue's frames can be read and signed).
--    It says nothing about hidden, blocks or covered posts: every caller ANDs those itself, the
--    same way it does around post_visible_to.
--
--    The owner branch answers only for the caller's own session (p_viewer = auth.uid()), so this
--    cannot be called with the owner's id to learn which posts are up this week. The published
--    branch only confirms what spotlight_published already shows everyone.
--
--    EXECUTE stays with authenticated: policies evaluate as the querying role (revoking it on
--    is_blocked_either_way once took production down).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.spotlight_post_public(p_post_id UUID, p_viewer UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_viewer IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.spotlight_entries e
        WHERE e.post_id = p_post_id
          AND e.removed_at IS NULL
          AND (
                (e.chosen_at IS NOT NULL
                 AND EXISTS (SELECT 1 FROM public.spotlight_weeks w
                             WHERE w.week_key = e.week_key AND w.published_at IS NOT NULL))
             OR (p_viewer = auth.uid() AND public.is_owner(p_viewer))
          )
    );
$$;
REVOKE ALL ON FUNCTION public.spotlight_post_public(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.spotlight_post_public(UUID, UUID) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. Policies. The follow check stays first in each OR, so the common case (a friend's post)
--    never reaches the helper.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "posts: readable by followers" ON public.posts;
CREATE POLICY "posts: readable by followers"
    ON public.posts FOR SELECT TO authenticated
    USING (
        NOT hidden
        AND NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND public.covered_post_visible(auth.uid(), user_id, created_at)
        AND (public.post_visible_to(auth.uid(), id, user_id)
             OR public.spotlight_post_public(id, auth.uid()))
    );

DROP POLICY IF EXISTS "photos: readable when shared to a post" ON storage.objects;
CREATE POLICY "photos: readable when shared to a post"
    ON storage.objects FOR SELECT TO authenticated
    USING (
        bucket_id = 'photos'
        AND EXISTS (
            SELECT 1 FROM public.posts po
            WHERE (objects.name = po.storage_path OR objects.name = po.thumb_path OR objects.name = po.feed_path)
              AND NOT po.hidden
              AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
              AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
              AND (public.post_visible_to(auth.uid(), po.id, po.user_id)
                   OR public.spotlight_post_public(po.id, auth.uid()))
        )
    );

-- Comments and tags: the follower rule they already had through the posts policy, written in
-- so the widening above does not reach them.
DROP POLICY IF EXISTS "post_comments: readable" ON public.post_comments;
CREATE POLICY "post_comments: readable"
    ON public.post_comments FOR SELECT
    USING (
        NOT public.is_blocked_either_way(auth.uid(), user_id)
        AND EXISTS (SELECT 1 FROM public.posts p
                    WHERE p.id = post_comments.post_id
                      AND public.post_visible_to(auth.uid(), p.id, p.user_id))
    );

DROP POLICY IF EXISTS "post_comments: add own" ON public.post_comments;
CREATE POLICY "post_comments: add own"
    ON public.post_comments FOR INSERT WITH CHECK (
        auth.uid() = user_id
        AND EXISTS (SELECT 1 FROM public.posts p WHERE p.id = post_id
                    AND NOT public.is_blocked_either_way(auth.uid(), p.user_id)
                    AND public.post_visible_to(auth.uid(), p.id, p.user_id))
    );

DROP POLICY IF EXISTS "post_tags: readable" ON public.post_tags;
CREATE POLICY "post_tags: readable"
    ON public.post_tags FOR SELECT
    USING (
        NOT public.is_blocked_either_way(auth.uid(), tagged_user_id)
        AND EXISTS (SELECT 1 FROM public.posts p
                    WHERE p.id = post_tags.post_id
                      AND public.post_visible_to(auth.uid(), p.id, p.user_id))
    );

-- ---------------------------------------------------------------------------
-- 5. posts.created_at is the server's. A client could send any created_at on insert, and the
--    week a frame belongs to is read from it. Pinned to now() on insert; the client's UPDATE
--    grant is caption only, so it cannot move afterwards.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pin_post_paths()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_storage TEXT;
    v_thumb   TEXT;
    v_feed    TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        NEW.created_at := now();
    END IF;
    IF TG_OP = 'UPDATE' THEN
        NEW.photo_id := OLD.photo_id;
        NEW.user_id := OLD.user_id;
    END IF;
    SELECT storage_path, thumb_path, feed_path INTO v_storage, v_thumb, v_feed
    FROM public.photos WHERE id = NEW.photo_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'post_photo_missing' USING ERRCODE = 'P0004';
    END IF;
    NEW.storage_path := v_storage;
    NEW.thumb_path := v_thumb;
    NEW.feed_path := v_feed;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.pin_post_paths() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. No tags on a frame that is up or chosen. A tagged friend never agreed to be shown to
--    everyone. "Up" is an unremoved entry in the CURRENT week (the photographer can still take it
--    down); "chosen" is any unremoved chosen entry, published or not. An unchosen entry in a
--    closed week does not block: it was not picked, and the photographer can no longer withdraw
--    it, so refusing there would lock the frame out of tags for good. That is safe because
--    choose_spotlight_entry refuses a tagged frame, so a frame tagged after its week closed can
--    never be chosen, and so never published.
--    The post row lock serialises both races: FOR SHARE here against FOR NO KEY UPDATE in
--    put_up_for_spotlight (tag vs put-up) and in choose_spotlight_entry (tag vs choose). Each
--    side reads the other's state in a statement after its lock, so one of them always sees the
--    other.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.refuse_tag_in_spotlight()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM 1 FROM public.posts WHERE id = NEW.post_id FOR SHARE;
    IF EXISTS (
        SELECT 1 FROM public.spotlight_entries e
        WHERE e.post_id = NEW.post_id
          AND e.removed_at IS NULL
          AND (e.chosen_at IS NOT NULL
               OR e.week_key = public.spotlight_week_key(now()))
    ) THEN
        RAISE EXCEPTION 'in_spotlight' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.refuse_tag_in_spotlight() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS refuse_tag_in_spotlight_trigger ON public.post_tags;
CREATE TRIGGER refuse_tag_in_spotlight_trigger
    BEFORE INSERT OR UPDATE OF post_id ON public.post_tags
    FOR EACH ROW EXECUTE FUNCTION public.refuse_tag_in_spotlight();

-- ---------------------------------------------------------------------------
-- 7. The photographer's RPCs. Refusals are raised as the bare name (ERRCODE P0001), the house
--    convention: not_signed_in, not_found, not_photographer, hidden, week_closed, covered, tagged.
--    A post that is not yours returns the same not_found as one that does not exist, checked
--    first, so nothing here says whether someone else's post is up.
-- ---------------------------------------------------------------------------

-- Put a frame up for this week, or swap this week's frame for another. One row per (person,
-- week): a single upsert, so two phones racing queue on the row and the last wins with no error.
-- The per-person advisory lock makes "what it replaced" exact under that race too.
CREATE OR REPLACE FUNCTION public.put_up_for_spotlight(p_post_id UUID)
RETURNS TABLE (
    week_key                 DATE,
    week_starts_at           TIMESTAMPTZ,
    week_closes_at           TIMESTAMPTZ,
    post_id                  UUID,
    put_up_at                TIMESTAMPTZ,
    replaced_post_id         UUID,
    replaced_post_created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_uid        UUID := auth.uid();
    v_week       DATE := public.spotlight_week_key(now());
    v_post       RECORD;
    v_old_post   UUID;
    v_old_at     TIMESTAMPTZ;
    v_put        TIMESTAMPTZ;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('spotlight:' || v_uid::text, 0));

    SELECT po.id, po.photo_id, po.hidden, po.created_at INTO v_post
    FROM public.posts po
    WHERE po.id = p_post_id AND po.user_id = v_uid
    FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_post.photo_id AND ph.user_id = v_uid) THEN
        RAISE EXCEPTION 'not_photographer' USING ERRCODE = 'P0001';
    END IF;
    IF v_post.hidden OR EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_post.photo_id AND ph.hidden) THEN
        RAISE EXCEPTION 'hidden' USING ERRCODE = 'P0001';
    END IF;
    IF v_post.created_at IS NULL OR public.spotlight_week_key(v_post.created_at) <> v_week THEN
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;
    IF public.post_is_covered(v_uid, v_post.created_at) THEN
        RAISE EXCEPTION 'covered' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = p_post_id) THEN
        RAISE EXCEPTION 'tagged' USING ERRCODE = 'P0001';
    END IF;

    SELECT e.post_id, po.created_at INTO v_old_post, v_old_at
    FROM public.spotlight_entries e
    LEFT JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = v_uid AND e.week_key = v_week;

    INSERT INTO public.spotlight_entries AS e (post_id, user_id, week_key, put_up_at)
    VALUES (p_post_id, v_uid, v_week, now())
    ON CONFLICT (user_id, week_key) DO UPDATE
        SET post_id   = EXCLUDED.post_id,
            put_up_at = CASE WHEN e.post_id = EXCLUDED.post_id THEN e.put_up_at ELSE EXCLUDED.put_up_at END
        WHERE e.chosen_at IS NULL AND e.removed_at IS NULL
    RETURNING e.put_up_at INTO v_put;
    IF v_put IS NULL THEN
        -- The row exists and is chosen or removed: only possible for a week that has closed.
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;

    RETURN QUERY SELECT
        v_week,
        public._spotlight_week_start(v_week),
        public._spotlight_week_start(v_week + 7),
        p_post_id,
        v_put,
        CASE WHEN v_old_post IS DISTINCT FROM p_post_id THEN v_old_post END,
        CASE WHEN v_old_post IS DISTINCT FROM p_post_id THEN v_old_at END;
END;
$$;
REVOKE ALL ON FUNCTION public.put_up_for_spotlight(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.put_up_for_spotlight(UUID) TO authenticated;

-- Take this week's frame down. Deletes the row. TRUE when a row went, FALSE when the post is
-- yours and was not up (so an undo that lands twice is not an error). Only this week's, unchosen.
CREATE OR REPLACE FUNCTION public.withdraw_from_spotlight(p_post_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_uid   UUID := auth.uid();
    v_entry RECORD;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('spotlight:' || v_uid::text, 0));
    IF NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.id = p_post_id AND po.user_id = v_uid) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    SELECT e.id, e.week_key, e.chosen_at INTO v_entry
    FROM public.spotlight_entries e
    WHERE e.post_id = p_post_id AND e.user_id = v_uid
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;
    IF v_entry.week_key <> public.spotlight_week_key(now()) OR v_entry.chosen_at IS NOT NULL THEN
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;
    DELETE FROM public.spotlight_entries e WHERE e.id = v_entry.id;
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.withdraw_from_spotlight(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.withdraw_from_spotlight(UUID) TO authenticated;

-- The photographer takes a published frame out: it leaves the strip and their shelf; the badge
-- stays. Only a chosen frame in a published week; anything else is not_found. Idempotent.
CREATE OR REPLACE FUNCTION public.take_out_of_spotlight(p_post_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_uid UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.spotlight_entries e
    SET removed_at = COALESCE(e.removed_at, now())
    WHERE e.post_id = p_post_id
      AND e.user_id = v_uid
      AND e.chosen_at IS NOT NULL
      AND EXISTS (SELECT 1 FROM public.spotlight_weeks w
                  WHERE w.week_key = e.week_key AND w.published_at IS NOT NULL);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.take_out_of_spotlight(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.take_out_of_spotlight(UUID) TO authenticated;

-- The menu's state, from the server: this week's bounds, whether the caller can put anything up
-- at all right now (FALSE for an account inside an active covered window), and this week's entry
-- if there is one. Always one row for a signed-in caller, none without a session. Never chosen_at.
-- The ledger's own addition, not in the migration: 2026-09-25_spotlight_hardening.sql below widens
-- this function's return shape, so a second run of this file must drop it before restoring this one.
DROP FUNCTION IF EXISTS public.own_spotlight_entry();
CREATE OR REPLACE FUNCTION public.own_spotlight_entry()
RETURNS TABLE (
    week_key        DATE,
    week_starts_at  TIMESTAMPTZ,
    week_closes_at  TIMESTAMPTZ,
    can_put_up      BOOLEAN,
    post_id         UUID,
    photo_id        UUID,
    post_created_at TIMESTAMPTZ,
    put_up_at       TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH wk AS (SELECT public.spotlight_week_key(now()) AS k)
    SELECT wk.k,
           public._spotlight_week_start(wk.k),
           public._spotlight_week_start(wk.k + 7),
           NOT public.post_is_covered(auth.uid(), now()),
           e.post_id,
           po.photo_id,
           po.created_at,
           e.put_up_at
    FROM wk
    LEFT JOIN public.spotlight_entries e ON e.user_id = auth.uid() AND e.week_key = wk.k
    LEFT JOIN public.posts po ON po.id = e.post_id
    WHERE auth.uid() IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.own_spotlight_entry() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.own_spotlight_entry() TO authenticated;

-- ---------------------------------------------------------------------------
-- 8. Public reads. One row per published week, newest first, frames as a jsonb array in strip
--    order (chosen_at, then post_id). Each frame passes not hidden, blocks both ways, and
--    covered_post_visible for the caller; a week with no frame left for this caller is not
--    returned at all, and the LIMIT applies after that, so a short page always means the end.
--    Keyset paging: pass the last week_key as p_before. p_limit is clamped to 1..52.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._spotlight_weeks_for(p_user_id UUID, p_before DATE, p_limit INT)
RETURNS TABLE (week_key DATE, published_at TIMESTAMPTZ, frames JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT w.week_key, w.published_at, f.frames
    FROM public.spotlight_weeks w
    CROSS JOIN LATERAL (
        SELECT jsonb_agg(jsonb_build_object(
                   'post_id',         e.post_id,
                   'photo_id',        po.photo_id,
                   'user_id',         e.user_id,
                   'username',        u.username,
                   'display_name',    u.display_name,
                   'avatar_path',     u.avatar_path,
                   'thumb_path',      po.thumb_path,
                   'feed_path',       po.feed_path,
                   'storage_path',    po.storage_path,
                   'post_created_at', po.created_at,
                   'chosen_at',       e.chosen_at
               ) ORDER BY e.chosen_at, e.post_id) AS frames
        FROM public.spotlight_entries e
        JOIN public.posts po ON po.id = e.post_id
        JOIN public.users u ON u.id = e.user_id
        WHERE e.week_key = w.week_key
          AND e.chosen_at IS NOT NULL
          AND e.removed_at IS NULL
          AND (p_user_id IS NULL OR e.user_id = p_user_id)
          AND NOT po.hidden
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
    ) f
    WHERE auth.uid() IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (p_before IS NULL OR w.week_key < p_before)
      AND f.frames IS NOT NULL
    ORDER BY w.week_key DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 12), 1), 52);
$$;
REVOKE ALL ON FUNCTION public._spotlight_weeks_for(UUID, DATE, INT) FROM PUBLIC, anon, authenticated;

-- Every published week (the strip, and the sheet of past weeks).
CREATE OR REPLACE FUNCTION public.spotlight_published(p_before DATE DEFAULT NULL, p_limit INT DEFAULT 12)
RETURNS TABLE (week_key DATE, published_at TIMESTAMPTZ, frames JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT * FROM public._spotlight_weeks_for(NULL, p_before, p_limit);
$$;
REVOKE ALL ON FUNCTION public.spotlight_published(DATE, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.spotlight_published(DATE, INT) TO authenticated;

-- One person's chosen frames (the shelf on their page), same shape.
CREATE OR REPLACE FUNCTION public.spotlight_frames(p_user_id UUID, p_before DATE DEFAULT NULL, p_limit INT DEFAULT 12)
RETURNS TABLE (week_key DATE, published_at TIMESTAMPTZ, frames JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT * FROM public._spotlight_weeks_for(p_user_id, p_before, p_limit)
    WHERE p_user_id IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.spotlight_frames(UUID, DATE, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.spotlight_frames(UUID, DATE, INT) TO authenticated;

-- ---------------------------------------------------------------------------
-- 9. The owner's RPCs. is_owner() is checked inside every body, never by a caller. Every write
--    upserts the week row and locks it FOR UPDATE before checking anything, so choose, unchoose,
--    remove and publish on one week serialise, and publish pressed twice sees the first.
--    Refusals: owner_only, not_found, week_open, already_published, hidden, covered, tagged,
--    not_photographer, limit, none_chosen.
-- ---------------------------------------------------------------------------

-- Locks and returns the week row for an owner write, refusing an open week.
CREATE OR REPLACE FUNCTION public._spotlight_lock_week(p_week DATE)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_published TIMESTAMPTZ;
BEGIN
    IF p_week IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF p_week >= public.spotlight_week_key(now()) THEN
        RAISE EXCEPTION 'week_open' USING ERRCODE = 'P0001';
    END IF;
    INSERT INTO public.spotlight_weeks (week_key) VALUES (p_week) ON CONFLICT (week_key) DO NOTHING;
    SELECT w.published_at INTO v_published FROM public.spotlight_weeks w WHERE w.week_key = p_week FOR UPDATE;
    RETURN v_published;
END;
$$;
REVOKE ALL ON FUNCTION public._spotlight_lock_week(DATE) FROM PUBLIC, anon, authenticated;

-- The queue. With no argument: every entry in every closed, unpublished week, newest week first
-- (the admin panel calls every queue with no arguments). With a week: that week, in any state.
-- Flags are for the owner's judgement; only hidden, covered and tagged are refused by choose.
-- Dropped first: 2026-10-06_spotlight_develop_week.sql (below) widens the return shape, and on a
-- rerun of this file CREATE OR REPLACE cannot change an existing function's return type.
DROP FUNCTION IF EXISTS public.list_spotlight_queue(DATE);
CREATE OR REPLACE FUNCTION public.list_spotlight_queue(p_week_key DATE DEFAULT NULL)
RETURNS TABLE (
    week_key              DATE,
    published_at          TIMESTAMPTZ,
    week_starts_at        TIMESTAMPTZ,
    post_id               UUID,
    user_id               UUID,
    username              TEXT,
    caption               TEXT,
    thumb_path            TEXT,
    feed_path             TEXT,
    storage_path          TEXT,
    post_created_at       TIMESTAMPTZ,
    put_up_at             TIMESTAMPTZ,
    chosen_at             TIMESTAMPTZ,
    removed_at            TIMESTAMPTZ,
    hidden                BOOLEAN,
    covered               BOOLEAN,
    tagged                BOOLEAN,
    hidden_from_discovery BOOLEAN,
    blocked_with_owner    BOOLEAN
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;
    RETURN QUERY
    SELECT e.week_key,
           w.published_at,
           public._spotlight_week_start(e.week_key),
           e.post_id,
           e.user_id,
           u.username,
           po.caption,
           po.thumb_path,
           po.feed_path,
           po.storage_path,
           po.created_at,
           e.put_up_at,
           e.chosen_at,
           e.removed_at,
           (po.hidden OR COALESCE(ph.hidden, FALSE)),
           public.post_is_covered(po.user_id, po.created_at),
           EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = e.post_id),
           u.hidden_from_discovery,
           public.is_blocked_either_way(auth.uid(), e.user_id)
    FROM public.spotlight_entries e
    JOIN public.posts po ON po.id = e.post_id
    JOIN public.users u ON u.id = e.user_id
    LEFT JOIN public.photos ph ON ph.id = po.photo_id
    LEFT JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    WHERE CASE
            WHEN p_week_key IS NULL THEN
                e.week_key < public.spotlight_week_key(now()) AND w.published_at IS NULL
            ELSE e.week_key = p_week_key
          END
    ORDER BY e.week_key DESC, e.put_up_at ASC, e.post_id ASC;
END;
$$;
REVOKE ALL ON FUNCTION public.list_spotlight_queue(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_spotlight_queue(DATE) TO authenticated;

-- What went out: the chosen frames of the most recent published weeks (8 by default, clamped to
-- 1..52), newest week first and each week in strip order, so the admin panel can remove any frame
-- after publish. Removed frames stay listed with removed_at set, so a week reads true. Same row
-- shape as list_spotlight_queue. A separate function rather than a flag on the queue, so the
-- queue's signature and its no-argument meaning stay exactly what they were. Owner-gated inside,
-- like every owner function here: a non-owner gets no rows.
CREATE OR REPLACE FUNCTION public.list_spotlight_published_admin(p_limit INT DEFAULT 8)
RETURNS TABLE (
    week_key              DATE,
    published_at          TIMESTAMPTZ,
    week_starts_at        TIMESTAMPTZ,
    post_id               UUID,
    user_id               UUID,
    username              TEXT,
    caption               TEXT,
    thumb_path            TEXT,
    feed_path             TEXT,
    storage_path          TEXT,
    post_created_at       TIMESTAMPTZ,
    put_up_at             TIMESTAMPTZ,
    chosen_at             TIMESTAMPTZ,
    removed_at            TIMESTAMPTZ,
    hidden                BOOLEAN,
    covered               BOOLEAN,
    tagged                BOOLEAN,
    hidden_from_discovery BOOLEAN,
    blocked_with_owner    BOOLEAN
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;
    RETURN QUERY
    WITH wk AS (
        SELECT w.week_key, w.published_at
        FROM public.spotlight_weeks w
        WHERE w.published_at IS NOT NULL
        ORDER BY w.week_key DESC
        LIMIT LEAST(GREATEST(COALESCE(p_limit, 8), 1), 52)
    )
    SELECT e.week_key,
           wk.published_at,
           public._spotlight_week_start(e.week_key),
           e.post_id,
           e.user_id,
           u.username,
           po.caption,
           po.thumb_path,
           po.feed_path,
           po.storage_path,
           po.created_at,
           e.put_up_at,
           e.chosen_at,
           e.removed_at,
           (po.hidden OR COALESCE(ph.hidden, FALSE)),
           public.post_is_covered(po.user_id, po.created_at),
           EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = e.post_id),
           u.hidden_from_discovery,
           public.is_blocked_either_way(auth.uid(), e.user_id)
    FROM wk
    JOIN public.spotlight_entries e ON e.week_key = wk.week_key AND e.chosen_at IS NOT NULL
    JOIN public.posts po ON po.id = e.post_id
    JOIN public.users u ON u.id = e.user_id
    LEFT JOIN public.photos ph ON ph.id = po.photo_id
    ORDER BY e.week_key DESC, e.chosen_at ASC, e.post_id ASC;
END;
$$;
REVOKE ALL ON FUNCTION public.list_spotlight_published_admin(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_spotlight_published_admin(INT) TO authenticated;

-- Choose a frame (six at most per week). Idempotent on a frame already chosen.
CREATE OR REPLACE FUNCTION public.choose_spotlight_entry(p_post_id UUID)
RETURNS TABLE (week_key DATE, chosen_count INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_week  DATE;
    v_entry RECORD;
    v_count INT;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    SELECT e.week_key INTO v_week FROM public.spotlight_entries e WHERE e.post_id = p_post_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF public._spotlight_lock_week(v_week) IS NOT NULL THEN
        RAISE EXCEPTION 'already_published' USING ERRCODE = 'P0001';
    END IF;
    -- The post row, before the tag check below: a tag insert in flight holds FOR SHARE on it
    -- (refuse_tag_in_spotlight), so this waits for that tag to commit and the check then sees it;
    -- a tag arriving after this lock waits for the choose to commit and is refused in_spotlight.
    PERFORM 1 FROM public.posts po WHERE po.id = p_post_id FOR NO KEY UPDATE;

    SELECT e.id, e.user_id, e.chosen_at, e.removed_at, po.hidden, po.created_at, po.photo_id,
           po.user_id AS author_id
    INTO v_entry
    FROM public.spotlight_entries e
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.post_id = p_post_id AND e.week_key = v_week
    FOR UPDATE OF e;
    IF NOT FOUND OR v_entry.removed_at IS NOT NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_entry.photo_id AND ph.user_id = v_entry.user_id) THEN
        RAISE EXCEPTION 'not_photographer' USING ERRCODE = 'P0001';
    END IF;
    IF v_entry.hidden OR EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_entry.photo_id AND ph.hidden) THEN
        RAISE EXCEPTION 'hidden' USING ERRCODE = 'P0001';
    END IF;
    IF public.post_is_covered(v_entry.author_id, v_entry.created_at) THEN
        RAISE EXCEPTION 'covered' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = p_post_id) THEN
        RAISE EXCEPTION 'tagged' USING ERRCODE = 'P0001';
    END IF;

    IF v_entry.chosen_at IS NULL THEN
        SELECT count(*) INTO v_count FROM public.spotlight_entries e
        WHERE e.week_key = v_week AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL;
        IF v_count >= 6 THEN
            RAISE EXCEPTION 'limit' USING ERRCODE = 'P0001';
        END IF;
        UPDATE public.spotlight_entries e SET chosen_at = now() WHERE e.id = v_entry.id;
    END IF;

    RETURN QUERY SELECT v_week, (SELECT count(*)::int FROM public.spotlight_entries e
                                 WHERE e.week_key = v_week AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL);
END;
$$;
REVOKE ALL ON FUNCTION public.choose_spotlight_entry(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.choose_spotlight_entry(UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.unchoose_spotlight_entry(p_post_id UUID)
RETURNS TABLE (week_key DATE, chosen_count INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_week DATE;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    SELECT e.week_key INTO v_week FROM public.spotlight_entries e WHERE e.post_id = p_post_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF public._spotlight_lock_week(v_week) IS NOT NULL THEN
        RAISE EXCEPTION 'already_published' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.spotlight_entries e SET chosen_at = NULL WHERE e.post_id = p_post_id AND e.week_key = v_week;
    RETURN QUERY SELECT v_week, (SELECT count(*)::int FROM public.spotlight_entries e
                                 WHERE e.week_key = v_week AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL);
END;
$$;
REVOKE ALL ON FUNCTION public.unchoose_spotlight_entry(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.unchoose_spotlight_entry(UUID) TO authenticated;

-- Remove a frame, before or after publish. After publish it leaves the strip and the shelf; the
-- badge stays. Closed weeks only (an open week's frame is the photographer's to take down).
CREATE OR REPLACE FUNCTION public.remove_spotlight_entry(p_post_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_week DATE;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    SELECT e.week_key INTO v_week FROM public.spotlight_entries e WHERE e.post_id = p_post_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    PERFORM public._spotlight_lock_week(v_week);
    UPDATE public.spotlight_entries e SET removed_at = COALESCE(e.removed_at, now())
    WHERE e.post_id = p_post_id AND e.week_key = v_week;
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.remove_spotlight_entry(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.remove_spotlight_entry(UUID) TO authenticated;

-- Publish a closed week to everyone. Refuses an open week, a second press (already_published,
-- which the admin panel reports as a no-op) and a week with nothing chosen (none_chosen). The
-- badge is earned here, inside the same transaction, for each person chosen, so it can never be
-- missed and its earned_at is the publish time. Returns the real count of frames going out.
CREATE OR REPLACE FUNCTION public.publish_spotlight_week(p_week_key DATE)
RETURNS TABLE (week_key DATE, published_at TIMESTAMPTZ, frames INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_count INT;
    v_at    TIMESTAMPTZ;
    v_user  UUID;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    IF public._spotlight_lock_week(p_week_key) IS NOT NULL THEN
        RAISE EXCEPTION 'already_published' USING ERRCODE = 'P0001';
    END IF;
    SELECT count(*) INTO v_count
    FROM public.spotlight_entries e
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.week_key = p_week_key AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL AND NOT po.hidden;
    IF v_count = 0 THEN
        RAISE EXCEPTION 'none_chosen' USING ERRCODE = 'P0001';
    END IF;

    UPDATE public.spotlight_weeks w SET published_at = now()
    WHERE w.week_key = p_week_key AND w.published_at IS NULL
    RETURNING w.published_at INTO v_at;

    FOR v_user IN
        SELECT DISTINCT e.user_id FROM public.spotlight_entries e
        WHERE e.week_key = p_week_key AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL
    LOOP
        PERFORM public._ratchet_badges(v_user);
    END LOOP;

    RETURN QUERY SELECT p_week_key, v_at, v_count;
END;
$$;
REVOKE ALL ON FUNCTION public.publish_spotlight_week(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.publish_spotlight_week(DATE) TO authenticated;

-- ---------------------------------------------------------------------------
-- 10. The badge. CHECK constraints written inline in CREATE TABLE never change on a database that
--     already has the table, so both are dropped and re-added here as full supersets of the live
--     definitions (read from production 2026-09-25: 29 badge ids, 8 events). Without this the
--     spotlight badge insert and the four counters would fail, and the counters would read zero.
-- ---------------------------------------------------------------------------
ALTER TABLE public.earned_badges DROP CONSTRAINT IF EXISTS earned_badges_badge_id_check;
ALTER TABLE public.earned_badges ADD CONSTRAINT earned_badges_badge_id_check CHECK (badge_id IN (
    'brought_someone', 'chimed_in', 'chipped_in', 'cover_to_cover', 'darkroom',
    'first_in', 'first_light', 'founder', 'founding_100', 'founding_crew',
    'front_row', 'full_house', 'full_roll', 'full_set', 'good_company', 'in_frame',
    'joined_in', 'kept_one', 'one_year', 'open_door', 'packed_house', 'patron',
    'regular', 'roll_maker', 'said_it', 'shared', 'spotter', 'ten_frames', 'well_met',
    'spotlight',
    -- Kept a superset of every later re-add (2026-09-29_three_silver_badges.sql): this file
    -- re-runs against production, where a row with a newer id would fail a narrower CHECK.
    'recruiter', 'feedback', 'bug_catcher'
));

ALTER TABLE public.usage_events DROP CONSTRAINT IF EXISTS usage_events_event_check;
ALTER TABLE public.usage_events ADD CONSTRAINT usage_events_event_check CHECK (event IN (
    'app_open', 'photo_captured', 'post_shared', 'feed_viewed', 'reveal_watched',
    'invite_shared_profile', 'invite_shared_feed', 'invite_shared_reveal',
    'spotlight_put_up', 'spotlight_withdraw', 'spotlight_strip_open', 'spotlight_weeks_open',
    -- Superset of the later re-add (2026-09-29_three_silver_badges.sql), for re-runs.
    'review_asked_spotlight', 'review_asked_reveal', 'review_asked_tenth_post', 'review_asked_reactions'
));

-- The ratchet with the spotlight predicate. This is production's definition of 2026-09-08
-- (2026-09-08_founding_100_people_only.sql, identical to the last one in schema.sql) with one
-- block added before full_set, which must stay last, and one change inside full_set: it does
-- not count spotlight (lead decision, 2026-09-25). Spotlight is editorial, chosen by the team, not
-- earned by a person's own actions, so counting it would let full_set turn on someone else's
-- choice instead of effort.
CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id
      -- 2026-09-08: the hundred are the first hundred PEOPLE. An account hidden from
      -- discovery (the App Review login) keeps its ordinal, the ordinal stays immutable,
      -- but it neither earns this nor takes a seat: the rank counted here skips it, so
      -- the 101st ordinal is the 100th founder when one hidden account sits before it.
      AND NOT u.hidden_from_discovery
      AND (SELECT count(*) FROM public.users x
           WHERE NOT x.hidden_from_discovery AND x.signup_ordinal <= u.signup_ordinal) <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) ,
    -- see five_more_badges.sql's header for the full reasoning.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. See five_more_badges.sql's own comment for the full
    -- >= vs = reasoning and the shared-earned_at behaviour.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row -- NEW. See PART 1's matching block for the full comment.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house -- NEW. Identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron -- NEW. Identical lineage join to brought_someone above, rn = 5
    -- over this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls you shot into before they developed.
    -- REWRITTEN (2026-08-18_cover_to_cover_ten_rolls.sql). It used to mean
    -- "every developed roll you were ever a member of contains a photo of
    -- yours", which had the floor at ONE roll and turned out to be trivial:
    -- of its first five holders, three earned it by joining a single roll
    -- and shooting into it. It was also unearnable forever after one miss,
    -- because the missed roll counts against you permanently -- easy for a
    -- brand-new account and impossible for an engaged one, which is exactly
    -- backwards. Cumulative counting fixes both: it always progresses, one
    -- skipped roll never poisons it, and ten is real work.
    -- Same rank-the-nth shape as every other threshold badge here, so a
    -- later eleventh roll can never displace the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one -- NEW. See PART 1's matching block for what "developed but
    -- never shared" means here and why develops_at (not is_developed) is
    -- the condition.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular -- NEW. Seven distinct app_open days. Not retroactive; see
    -- this file's header.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting.
    -- Was pure tenure: "now() >= created_at + 1 year", nothing else. That made
    -- it the only badge in the catalogue reachable by doing nothing, which is
    -- survivable at silver and wrong at gold -- and 14 of 48 accounts have never
    -- shot a single frame, so the first cohort to reach a passive gold badge
    -- would have been mostly dormant accounts collecting a medal for existing.
    --
    -- Now it needs a frame taken ON OR AFTER the first anniversary. Monotonic
    -- like everything else here: once true it stays true, and it is never
    -- blocked -- miss your anniversary week and any later frame still earns it,
    -- unlike a "shot during month twelve" window which would shut forever.
    -- earned_at is that qualifying frame, the honest instant both halves became
    -- true, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door -- NEW. Same lineage join as patron/brought_someone, rn = 10.
    -- Ten is chosen off real numbers, not a round figure: the top inviter in
    -- production has 24 joined invitees and the next has 9, so ten is held by
    -- exactly one account today with a second one invite away. Twenty would
    -- have sat empty for years.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in -- NEW. Reacted to SOMEBODY ELSE'S photo. The mirror of
    -- well_met, which fires when someone reacts to yours: one rewards being
    -- seen, this one rewards looking.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame -- NEW. Somebody tagged you in a photo. Nothing you can do to
    -- cause it, which is the point: it marks being part of someone's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter -- NEW. You tagged someone else in one of your own posts.
    -- Self-tags excluded, or this would fire for anyone who tapped their own
    -- face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it -- NEW. Wrote a caption. Reads posts.caption, NOT photos.caption:
    -- both columns exist, but a caption is typed when a frame is posted, so
    -- photos.caption holds 0 rows in production against posts.caption's 47.
    -- Written against photos first, which made the badge unearnable by anyone
    -- -- caught because the backfill granted it to nobody at all.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames -- NEW. The tenth frame ever shot, ranked so earned_at pins to
    -- that frame and a later eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN people follow you.
    -- Shipped as "somebody followed you", which the backfill granted to all 48
    -- accounts: every account HAS a follower by construction, because
    -- 2026-08-14_auto_follow_owner_backfill.sql wires one up at signup. A badge
    -- every account holds on arrival is a side effect wearing a pill, and it
    -- dilutes the bronze rung it sits on.
    -- Five was tried first and was still too generous, landing on 35 of 48.
    -- Measured across candidate thresholds -- 5:35, 8:24, 10:22, 12:20, 15:14 --
    -- ten is where the curve flattens, and the last round number before the
    -- badge starts excluding people who genuinely have an audience.
    -- Ranked rather than counted so earned_at pins to the tenth follow and an
    -- eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked_follows AS (
        SELECT f.created_at,
               ROW_NUMBER() OVER (ORDER BY f.created_at ASC, f.follower_id ASC) AS rn
        FROM public.follows f
        WHERE f.following_id = p_user_id
    )
    SELECT p_user_id, 'good_company', created_at
    FROM ranked_follows
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotlight (2026-09-25): a frame of theirs chosen and published in Spotlight. earned_at is
    -- the week's publish time. A frame taken out after publish still counts (the badge stays);
    -- one removed before publish never went out, so it does not. publish_spotlight_week runs
    -- this for each chosen person inside its own transaction.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotlight', MIN(w.published_at)
    FROM public.spotlight_entries e
    JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = p_user_id
      AND e.chosen_at IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (e.removed_at IS NULL OR e.removed_at >= w.published_at)
      AND NOT po.hidden
    HAVING MIN(w.published_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST.
    -- Was ten, which the catalogue outgrew: adding seven badges in one day took
    -- its holders from 3 to 9 without anyone doing anything, because a fixed
    -- count gets easier every time the catalogue grows. Twenty is 80% of the 25
    -- a normal account can actually obtain (the other four are hand-granted or
    -- the closed founding window), so it reads as "you have nearly everything"
    -- rather than "you have a third of it".
    -- Still must run after every predicate above in this same pass: it is the
    -- only one that reads the ledger it writes to. WHERE badge_id NOT IN
    -- ('full_set', 'spotlight') is the explicit cannot-count-itself guarantee, and
    -- keeps the editorial spotlight badge out of a count meant to be reached by effort.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id AND eb.badge_id NOT IN ('full_set', 'spotlight')
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$function$
;

REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 11. The owner's morning push: at 09:00 Eastern on the Monday a week closes, the count waiting
--     in every closed, unpublished week, through ops_alerts (send-social-push turns the row into
--     one push to the owner). pg_cron runs in GMT on this project, so the job fires at 13:00 and
--     14:00 UTC and this body lets only the one that is 09:00 in New York through: 13:00 in
--     summer time, 14:00 in winter. At most one alert per six days. Nothing waiting, no push.
--     p_now exists only so the gate can be tested; the job passes nothing.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.spotlight_morning_alert(p_now TIMESTAMPTZ DEFAULT now())
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_local  TIMESTAMP := p_now AT TIME ZONE 'America/New_York';
    v_frames INT;
    v_weeks  INT;
    v_newest DATE;
    v_what   TEXT;
BEGIN
    IF extract(isodow FROM v_local) <> 1 OR extract(hour FROM v_local) <> 9 THEN
        RETURN FALSE;
    END IF;
    IF EXISTS (SELECT 1 FROM public.ops_alerts a
               WHERE a.source = 'spotlight' AND a.created_at > p_now - INTERVAL '6 days') THEN
        RETURN FALSE;
    END IF;
    SELECT count(*), count(DISTINCT e.week_key), max(e.week_key)
    INTO v_frames, v_weeks, v_newest
    FROM public.spotlight_entries e
    LEFT JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    WHERE e.week_key < public.spotlight_week_key(p_now)
      AND e.removed_at IS NULL
      AND w.published_at IS NULL;
    IF v_frames = 0 THEN
        RETURN FALSE;
    END IF;
    v_what := v_frames || CASE WHEN v_frames = 1 THEN ' frame' ELSE ' frames' END;
    -- Written directly rather than through raise_ops_alert so created_at is p_now: the six-day
    -- check above reads the same clock it writes (identical in production, where p_now = now()).
    INSERT INTO public.ops_alerts (source, detail, created_at) VALUES ('spotlight', LEFT(
        CASE WHEN v_weeks = 1
             THEN v_what || ' waiting for the week of ' || to_char(v_newest, 'FMMonth FMDD')
                  || '. Choose and publish in the admin panel.'
             ELSE v_what || ' waiting across ' || v_weeks || ' weeks, the newest the week of '
                  || to_char(v_newest, 'FMMonth FMDD') || '. Choose and publish in the admin panel.'
        END, 500), p_now);
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.spotlight_morning_alert(TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        -- By name, in place: never unscheduled first (audit 1.6.1, B-1; see the cron block above).
        PERFORM cron.schedule('flim-spotlight-morning', '0 13,14 * * 1', 'SELECT public.spotlight_morning_alert()');
    END IF;
END $$;

-- Folded in from supabase/migrations/2026-09-25_spotlight_hardening.sql (applied to production, confirmed 2026-09-28).
-- Spotlight hardening (2026-09-25), after the independent audit of 1.6.0. Runs after
-- 2026-09-25_spotlight.sql, which is applied to production; nothing here edits that file's rows.
--
--   1. Weeks can be skipped, and go stale. spotlight_weeks.skipped_at, set only by the owner's
--      close_spotlight_week. A week whose close was more than 14 days ago is stale. Neither kind
--      can be chosen in, unchosen in or published (week_skipped, week_stale), both leave the
--      queue and the Monday alert, and neither locks tags or captions any more.
--   2. Captions lock the way tags do. A caption can no longer change while a frame is up this
--      week, or chosen in a week that is published or still pending, because the posts policy
--      serves the caption to everyone once the week is published.
--   3. Strangers cannot hide a published frame by reporting it. Once a week holding the photo
--      is published, the automatic hide counts only reporters who were in its audience before
--      that publish (the author, follows and tags made before it, roll members who joined before
--      it); a follow made afterwards does not count. Every report still inserts and still
--      reaches the owner's reported-photos queue.
--   4. Choose refuses a frame in a block with the owner (blocked). Publish counts, and badges,
--      only frames that are not hidden (post or photo) and not covered; so does the ratchet's
--      spotlight predicate, which every profile read runs, so a later ratchet cannot award it,
--      and the public reads skip a hidden photo as they already skipped a hidden post.
--   5. Withdraw works until publish. The photographer can take their entry down from a closed
--      week that is still pending (not published, skipped or stale), chosen or not; the week row
--      lock makes withdraw and publish serialise. own_spotlight_entry() names that entry.
--
-- Pinned contracts: the caption refusal is P0001 'in_spotlight'. own_spotlight_entry() gains
-- pending_week_key TEXT, pending_post_id UUID, pending_photo_id UUID (the newest pending entry),
-- all NULL when nothing is pending, then pending_entries JSONB: every pending entry, newest week
-- first, as [{"week_key":"YYYY-MM-DD","post_id":uuid,"photo_id":uuid}], '[]' when none, never
-- NULL. Its existing columns are unchanged.
--
-- Safe to re-run: IF NOT EXISTS, CREATE OR REPLACE, DROP ... IF EXISTS before every recreate.
-- Nothing here deletes or rewrites existing rows.

-- ---------------------------------------------------------------------------
-- 1. Skipped and stale weeks.
-- ---------------------------------------------------------------------------
ALTER TABLE public.spotlight_weeks ADD COLUMN IF NOT EXISTS skipped_at TIMESTAMPTZ;

-- TRUE once more than 14 days have passed since the week closed (its next Monday, 04:00 Eastern).
-- p_now exists so the Monday alert can ask about its own clock; everything else passes nothing.
CREATE OR REPLACE FUNCTION public._spotlight_week_stale(p_week DATE, p_now TIMESTAMPTZ DEFAULT now())
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_now > public._spotlight_week_start(p_week + 7) + INTERVAL '14 days';
$$;
REVOKE ALL ON FUNCTION public._spotlight_week_stale(DATE, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;

-- A week still waiting on the owner: closed, not published, not skipped, not stale. A week with
-- no row yet (nobody has chosen or skipped in it) is unpublished and unskipped.
CREATE OR REPLACE FUNCTION public._spotlight_week_pending(p_week DATE, p_now TIMESTAMPTZ DEFAULT now())
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_week < public.spotlight_week_key(p_now)
       AND NOT public._spotlight_week_stale(p_week, p_now)
       AND NOT EXISTS (SELECT 1 FROM public.spotlight_weeks w
                       WHERE w.week_key = p_week
                         AND (w.published_at IS NOT NULL OR w.skipped_at IS NOT NULL));
$$;
REVOKE ALL ON FUNCTION public._spotlight_week_pending(DATE, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;

-- The owner's writes that change a week's outcome (choose, unchoose, publish) lock the week row,
-- then refuse, in this order: an open week (week_open, from _spotlight_lock_week), a published
-- one (already_published, so a second publish press still reads as a no-op), a skipped one
-- (week_skipped) and a stale one (week_stale).
CREATE OR REPLACE FUNCTION public._spotlight_lock_pending_week(p_week DATE)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF public._spotlight_lock_week(p_week) IS NOT NULL THEN
        RAISE EXCEPTION 'already_published' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM public.spotlight_weeks w WHERE w.week_key = p_week AND w.skipped_at IS NOT NULL) THEN
        RAISE EXCEPTION 'week_skipped' USING ERRCODE = 'P0001';
    END IF;
    IF public._spotlight_week_stale(p_week) THEN
        RAISE EXCEPTION 'week_stale' USING ERRCODE = 'P0001';
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION public._spotlight_lock_pending_week(DATE) FROM PUBLIC, anon, authenticated;

-- Skip a closed week: nothing from it is published and it leaves the queue. Owner only, gated in
-- the body. Idempotent (a second press keeps the first skipped_at). Refuses an open week
-- (week_open) and a published one (already_published). Its choices stay on the rows, inert.
CREATE OR REPLACE FUNCTION public.close_spotlight_week(p_week_key DATE)
RETURNS TABLE (week_key DATE, skipped_at TIMESTAMPTZ)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_at TIMESTAMPTZ;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    IF public._spotlight_lock_week(p_week_key) IS NOT NULL THEN
        RAISE EXCEPTION 'already_published' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.spotlight_weeks w SET skipped_at = COALESCE(w.skipped_at, now())
    WHERE w.week_key = p_week_key
    RETURNING w.skipped_at INTO v_at;
    RETURN QUERY SELECT p_week_key, v_at;
END;
$$;
REVOKE ALL ON FUNCTION public.close_spotlight_week(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.close_spotlight_week(DATE) TO authenticated;

-- ---------------------------------------------------------------------------
-- 2. The tag lock and the caption lock: one predicate for both. A post is locked while its
--    unremoved entry is up in the CURRENT week (the photographer can still take it down), or is
--    chosen in a week that is published, or pending (neither skipped nor stale). An unchosen
--    entry in a closed week does not lock: choose refuses a tagged frame, and a caption changed
--    before choose is the caption the owner chooses. A chosen entry in a skipped or stale week
--    does not lock either: neither can ever be published.
--    Callers serialise on the post row: the tag trigger takes FOR SHARE, an UPDATE of the caption
--    already holds the row, and put_up_for_spotlight and choose_spotlight_entry take FOR NO KEY
--    UPDATE on it before their own checks. Each side reads the other in a statement after its lock.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._spotlight_post_locked(p_post_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.spotlight_entries e
        LEFT JOIN public.spotlight_weeks w ON w.week_key = e.week_key
        WHERE e.post_id = p_post_id
          AND e.removed_at IS NULL
          AND (e.week_key = public.spotlight_week_key(now())
               OR (e.chosen_at IS NOT NULL
                   AND (w.published_at IS NOT NULL
                        OR (w.skipped_at IS NULL AND NOT public._spotlight_week_stale(e.week_key)))))
    );
$$;
REVOKE ALL ON FUNCTION public._spotlight_post_locked(UUID) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.refuse_tag_in_spotlight()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM 1 FROM public.posts WHERE id = NEW.post_id FOR SHARE;
    IF public._spotlight_post_locked(NEW.post_id) THEN
        RAISE EXCEPTION 'in_spotlight' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.refuse_tag_in_spotlight() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS refuse_tag_in_spotlight_trigger ON public.post_tags;
CREATE TRIGGER refuse_tag_in_spotlight_trigger
    BEFORE INSERT OR UPDATE OF post_id ON public.post_tags
    FOR EACH ROW EXECUTE FUNCTION public.refuse_tag_in_spotlight();

-- Only a real change is refused: an UPDATE that writes the same caption back goes through.
CREATE OR REPLACE FUNCTION public.refuse_caption_in_spotlight()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF public._spotlight_post_locked(NEW.id) THEN
        RAISE EXCEPTION 'in_spotlight' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.refuse_caption_in_spotlight() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS refuse_caption_in_spotlight_trigger ON public.posts;
CREATE TRIGGER refuse_caption_in_spotlight_trigger
    BEFORE UPDATE OF caption ON public.posts
    FOR EACH ROW
    WHEN (OLD.caption IS DISTINCT FROM NEW.caption)
    EXECUTE FUNCTION public.refuse_caption_in_spotlight();

-- ---------------------------------------------------------------------------
-- 3. The automatic hide. Unchanged for any photo that has never been in Spotlight.
--    A photo with an entry but no published week yet has never been shown to strangers, so a
--    reporter counts when they can see it now: post_visible_to on one of its posts (the author,
--    followers, tagged people), or a member of the roll it was shot in.
--    Once a week holding an entry for the photo is published, following is instant and needs no
--    approval, so "can see it now" would let any two accounts follow and report to hide a frame
--    for everyone. From then on a reporter counts only if they were in its audience BEFORE the
--    earliest such publish (v_pub): the photographer or a post's author, a follow of that
--    author made before v_pub on a post made before v_pub, a tag made before v_pub, or a roll
--    membership joined before v_pub. A NULL timestamp never counts. Any entry for the photo in a
--    published week sets v_pub, chosen or not, removed or not: the earlier cut-off only ever
--    counts fewer reporters.
--    A report that does not count still inserts, still lands in list_photo_reports and still
--    reaches the owner's push; it just cannot hide the frame for everyone. Evaluated at the
--    moment of each report, like the count it replaces.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.auto_hide_reported()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_spotlight BOOLEAN;
    v_pub       TIMESTAMPTZ;
BEGIN
    v_spotlight := EXISTS (SELECT 1 FROM public.spotlight_entries e
                           JOIN public.posts po ON po.id = e.post_id
                           WHERE po.photo_id = NEW.photo_id);
    IF v_spotlight THEN
        SELECT MIN(w.published_at) INTO v_pub
        FROM public.spotlight_entries e
        JOIN public.posts po ON po.id = e.post_id
        JOIN public.spotlight_weeks w ON w.week_key = e.week_key
        WHERE po.photo_id = NEW.photo_id
          AND w.published_at IS NOT NULL;
    END IF;
    IF (SELECT COUNT(DISTINCT r.reporter_id)
        FROM public.photo_reports r
        WHERE r.photo_id = NEW.photo_id
          AND (NOT v_spotlight
               OR (v_pub IS NULL
                   AND (EXISTS (SELECT 1 FROM public.posts po
                                WHERE po.photo_id = NEW.photo_id
                                  AND public.post_visible_to(r.reporter_id, po.id, po.user_id))
                        OR EXISTS (SELECT 1 FROM public.photos ph
                                   JOIN public.roll_members rm ON rm.roll_id = ph.roll_id AND rm.user_id = r.reporter_id
                                   WHERE ph.id = NEW.photo_id)))
               OR (v_pub IS NOT NULL
                   AND (EXISTS (SELECT 1 FROM public.photos ph
                                WHERE ph.id = NEW.photo_id AND ph.user_id = r.reporter_id)
                        OR EXISTS (SELECT 1 FROM public.posts po
                                   WHERE po.photo_id = NEW.photo_id
                                     AND po.created_at < v_pub
                                     AND (po.user_id = r.reporter_id
                                          OR EXISTS (SELECT 1 FROM public.follows f
                                                     WHERE f.follower_id = r.reporter_id
                                                       AND f.following_id = po.user_id
                                                       AND f.created_at < v_pub)
                                          OR EXISTS (SELECT 1 FROM public.post_tags t
                                                     WHERE t.post_id = po.id
                                                       AND t.tagged_user_id = r.reporter_id
                                                       AND t.created_at < v_pub)))
                        OR EXISTS (SELECT 1 FROM public.photos ph
                                   JOIN public.roll_members rm ON rm.roll_id = ph.roll_id AND rm.user_id = r.reporter_id
                                   WHERE ph.id = NEW.photo_id
                                     AND rm.joined_at < v_pub))))) >= 2 THEN
        UPDATE public.photos SET hidden = TRUE WHERE id = NEW.photo_id;
        UPDATE public.posts  SET hidden = TRUE WHERE photo_id = NEW.photo_id;
    END IF;
    RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.auto_hide_reported() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 4. The photographer's withdraw, until publish. This week: as before (unchosen, deleted). A
--    closed week that is still pending: allowed, chosen or not, unless the owner removed it (the
--    owner's choice simply disappears; publish then refuses none_chosen as usual). Published,
--    skipped or stale: week_closed. The week row is locked FOR SHARE before the entry, the same
--    order every owner write takes (week, then entry), so a withdraw and a publish, choose or
--    skip on the same week queue on the row: whichever commits first, the other sees it.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.withdraw_from_spotlight(p_post_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_uid   UUID := auth.uid();
    v_now   DATE := public.spotlight_week_key(now());
    v_week  DATE;
    v_entry RECORD;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('spotlight:' || v_uid::text, 0));
    IF NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.id = p_post_id AND po.user_id = v_uid) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    SELECT e.week_key INTO v_week
    FROM public.spotlight_entries e
    WHERE e.post_id = p_post_id AND e.user_id = v_uid;
    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;
    IF v_week < v_now THEN
        INSERT INTO public.spotlight_weeks (week_key) VALUES (v_week) ON CONFLICT (week_key) DO NOTHING;
        PERFORM 1 FROM public.spotlight_weeks w WHERE w.week_key = v_week FOR SHARE;
    END IF;
    SELECT e.id, e.week_key, e.chosen_at, e.removed_at INTO v_entry
    FROM public.spotlight_entries e
    WHERE e.post_id = p_post_id AND e.user_id = v_uid
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;
    IF v_entry.week_key = v_now THEN
        IF v_entry.chosen_at IS NOT NULL THEN
            RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
        END IF;
    ELSIF v_entry.week_key <> v_week
          OR v_entry.removed_at IS NOT NULL
          OR NOT public._spotlight_week_pending(v_entry.week_key) THEN
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;
    DELETE FROM public.spotlight_entries e WHERE e.id = v_entry.id;
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.withdraw_from_spotlight(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.withdraw_from_spotlight(UUID) TO authenticated;

-- The menu's state. Unchanged columns first, then the caller's entry in their most recent pending
-- week (closed, unpublished, unskipped, not stale, not removed by the owner): the newest one
-- withdraw can still take down, NULL in all three when there is none. Last, pending_entries: every
-- such entry (one per week at most, by the (user_id, week_key) key), newest week first, '[]' when
-- none, because withdraw accepts any of them. The return shape grows, so DROP first.
DROP FUNCTION IF EXISTS public.own_spotlight_entry();
CREATE FUNCTION public.own_spotlight_entry()
RETURNS TABLE (
    week_key         DATE,
    week_starts_at   TIMESTAMPTZ,
    week_closes_at   TIMESTAMPTZ,
    can_put_up       BOOLEAN,
    post_id          UUID,
    photo_id         UUID,
    post_created_at  TIMESTAMPTZ,
    put_up_at        TIMESTAMPTZ,
    pending_week_key TEXT,
    pending_post_id  UUID,
    pending_photo_id UUID,
    pending_entries  JSONB
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    WITH wk AS (SELECT public.spotlight_week_key(now()) AS k),
    pend_all AS (
        SELECT pe.week_key, pe.post_id, pp.photo_id
        FROM public.spotlight_entries pe
        JOIN public.posts pp ON pp.id = pe.post_id
        WHERE pe.user_id = auth.uid()
          AND pe.removed_at IS NULL
          AND public._spotlight_week_pending(pe.week_key)
    ),
    pend AS (
        SELECT pa.week_key, pa.post_id, pa.photo_id
        FROM pend_all pa
        ORDER BY pa.week_key DESC, pa.post_id DESC
        LIMIT 1
    ),
    pend_list AS (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'week_key', to_char(pa.week_key, 'YYYY-MM-DD'),
                   'post_id',  pa.post_id,
                   'photo_id', pa.photo_id
               ) ORDER BY pa.week_key DESC, pa.post_id DESC), '[]'::jsonb) AS entries
        FROM pend_all pa
    )
    SELECT wk.k,
           public._spotlight_week_start(wk.k),
           public._spotlight_week_start(wk.k + 7),
           NOT public.post_is_covered(auth.uid(), now()),
           e.post_id,
           po.photo_id,
           po.created_at,
           e.put_up_at,
           to_char(pend.week_key, 'YYYY-MM-DD'),
           pend.post_id,
           pend.photo_id,
           pend_list.entries
    FROM wk
    LEFT JOIN public.spotlight_entries e ON e.user_id = auth.uid() AND e.week_key = wk.k
    LEFT JOIN public.posts po ON po.id = e.post_id
    LEFT JOIN pend ON TRUE
    CROSS JOIN pend_list
    WHERE auth.uid() IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.own_spotlight_entry() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.own_spotlight_entry() TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. The owner's queue and writes.
-- ---------------------------------------------------------------------------

-- The queue. With no argument: every entry in every pending week (closed, unpublished, unskipped,
-- not stale), newest week first. With a week: that week, in any state. Same shape as before.
-- Dropped first: 2026-10-06_spotlight_develop_week.sql (below) widens the return shape, and on a
-- rerun of this file CREATE OR REPLACE cannot change an existing function's return type.
DROP FUNCTION IF EXISTS public.list_spotlight_queue(DATE);
CREATE OR REPLACE FUNCTION public.list_spotlight_queue(p_week_key DATE DEFAULT NULL)
RETURNS TABLE (
    week_key              DATE,
    published_at          TIMESTAMPTZ,
    week_starts_at        TIMESTAMPTZ,
    post_id               UUID,
    user_id               UUID,
    username              TEXT,
    caption               TEXT,
    thumb_path            TEXT,
    feed_path             TEXT,
    storage_path          TEXT,
    post_created_at       TIMESTAMPTZ,
    put_up_at             TIMESTAMPTZ,
    chosen_at             TIMESTAMPTZ,
    removed_at            TIMESTAMPTZ,
    hidden                BOOLEAN,
    covered               BOOLEAN,
    tagged                BOOLEAN,
    hidden_from_discovery BOOLEAN,
    blocked_with_owner    BOOLEAN
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;
    RETURN QUERY
    SELECT e.week_key,
           w.published_at,
           public._spotlight_week_start(e.week_key),
           e.post_id,
           e.user_id,
           u.username,
           po.caption,
           po.thumb_path,
           po.feed_path,
           po.storage_path,
           po.created_at,
           e.put_up_at,
           e.chosen_at,
           e.removed_at,
           (po.hidden OR COALESCE(ph.hidden, FALSE)),
           public.post_is_covered(po.user_id, po.created_at),
           EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = e.post_id),
           u.hidden_from_discovery,
           public.is_blocked_either_way(auth.uid(), e.user_id)
    FROM public.spotlight_entries e
    JOIN public.posts po ON po.id = e.post_id
    JOIN public.users u ON u.id = e.user_id
    LEFT JOIN public.photos ph ON ph.id = po.photo_id
    LEFT JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    WHERE CASE
            WHEN p_week_key IS NULL THEN public._spotlight_week_pending(e.week_key)
            ELSE e.week_key = p_week_key
          END
    ORDER BY e.week_key DESC, e.put_up_at ASC, e.post_id ASC;
END;
$$;
REVOKE ALL ON FUNCTION public.list_spotlight_queue(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_spotlight_queue(DATE) TO authenticated;

-- Choose a frame (six at most per week). Idempotent on a frame already chosen. Now also refuses
-- a skipped or stale week, and a frame in a block with the owner (blocked).
CREATE OR REPLACE FUNCTION public.choose_spotlight_entry(p_post_id UUID)
RETURNS TABLE (week_key DATE, chosen_count INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_week  DATE;
    v_entry RECORD;
    v_count INT;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    SELECT e.week_key INTO v_week FROM public.spotlight_entries e WHERE e.post_id = p_post_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    PERFORM public._spotlight_lock_pending_week(v_week);
    -- The post row, before the tag check below: a tag insert in flight holds FOR SHARE on it
    -- (refuse_tag_in_spotlight) and a caption update holds it outright, so this waits for either
    -- to commit and the checks then see it; a tag or caption arriving after this lock waits for
    -- the choose to commit and is refused in_spotlight.
    PERFORM 1 FROM public.posts po WHERE po.id = p_post_id FOR NO KEY UPDATE;

    SELECT e.id, e.user_id, e.chosen_at, e.removed_at, po.hidden, po.created_at, po.photo_id,
           po.user_id AS author_id
    INTO v_entry
    FROM public.spotlight_entries e
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.post_id = p_post_id AND e.week_key = v_week
    FOR UPDATE OF e;
    IF NOT FOUND OR v_entry.removed_at IS NOT NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_entry.photo_id AND ph.user_id = v_entry.user_id) THEN
        RAISE EXCEPTION 'not_photographer' USING ERRCODE = 'P0001';
    END IF;
    IF v_entry.hidden OR EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_entry.photo_id AND ph.hidden) THEN
        RAISE EXCEPTION 'hidden' USING ERRCODE = 'P0001';
    END IF;
    IF public.post_is_covered(v_entry.author_id, v_entry.created_at) THEN
        RAISE EXCEPTION 'covered' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = p_post_id) THEN
        RAISE EXCEPTION 'tagged' USING ERRCODE = 'P0001';
    END IF;
    IF public.is_blocked_either_way(auth.uid(), v_entry.user_id) THEN
        RAISE EXCEPTION 'blocked' USING ERRCODE = 'P0001';
    END IF;

    IF v_entry.chosen_at IS NULL THEN
        SELECT count(*) INTO v_count FROM public.spotlight_entries e
        WHERE e.week_key = v_week AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL;
        IF v_count >= 6 THEN
            RAISE EXCEPTION 'limit' USING ERRCODE = 'P0001';
        END IF;
        UPDATE public.spotlight_entries e SET chosen_at = now() WHERE e.id = v_entry.id;
    END IF;

    RETURN QUERY SELECT v_week, (SELECT count(*)::int FROM public.spotlight_entries e
                                 WHERE e.week_key = v_week AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL);
END;
$$;
REVOKE ALL ON FUNCTION public.choose_spotlight_entry(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.choose_spotlight_entry(UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.unchoose_spotlight_entry(p_post_id UUID)
RETURNS TABLE (week_key DATE, chosen_count INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_week DATE;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    SELECT e.week_key INTO v_week FROM public.spotlight_entries e WHERE e.post_id = p_post_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    PERFORM public._spotlight_lock_pending_week(v_week);
    UPDATE public.spotlight_entries e SET chosen_at = NULL WHERE e.post_id = p_post_id AND e.week_key = v_week;
    RETURN QUERY SELECT v_week, (SELECT count(*)::int FROM public.spotlight_entries e
                                 WHERE e.week_key = v_week AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL);
END;
$$;
REVOKE ALL ON FUNCTION public.unchoose_spotlight_entry(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.unchoose_spotlight_entry(UUID) TO authenticated;

-- Publish. Refuses an open, published, skipped or stale week, and a week with no frame that can
-- go out (none_chosen). A frame goes out, counts and earns the badge only when it is chosen, not
-- removed, not hidden (post or photo) and not covered.
CREATE OR REPLACE FUNCTION public.publish_spotlight_week(p_week_key DATE)
RETURNS TABLE (week_key DATE, published_at TIMESTAMPTZ, frames INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_count INT;
    v_at    TIMESTAMPTZ;
    v_user  UUID;
BEGIN
    IF NOT public.is_owner() THEN
        RAISE EXCEPTION 'owner_only' USING ERRCODE = 'P0001';
    END IF;
    PERFORM public._spotlight_lock_pending_week(p_week_key);
    SELECT count(*) INTO v_count
    FROM public.spotlight_entries e
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.week_key = p_week_key AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL
      AND NOT po.hidden
      AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
      AND NOT public.post_is_covered(po.user_id, po.created_at);
    IF v_count = 0 THEN
        RAISE EXCEPTION 'none_chosen' USING ERRCODE = 'P0001';
    END IF;

    UPDATE public.spotlight_weeks w SET published_at = now()
    WHERE w.week_key = p_week_key AND w.published_at IS NULL
    RETURNING w.published_at INTO v_at;

    FOR v_user IN
        SELECT DISTINCT e.user_id
        FROM public.spotlight_entries e
        JOIN public.posts po ON po.id = e.post_id
        WHERE e.week_key = p_week_key AND e.chosen_at IS NOT NULL AND e.removed_at IS NULL
          AND NOT po.hidden
          AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
          AND NOT public.post_is_covered(po.user_id, po.created_at)
    LOOP
        PERFORM public._ratchet_badges(v_user);
    END LOOP;

    RETURN QUERY SELECT p_week_key, v_at, v_count;
END;
$$;
REVOKE ALL ON FUNCTION public.publish_spotlight_week(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.publish_spotlight_week(DATE) TO authenticated;

-- The public reads (the strip, the sheet of past weeks, a person's shelf) skip a frame whose photo
-- is hidden even when its post row is not, the same rule publish counts by. Every write path keeps
-- the two flags together; this covers a hand edit that does not. Otherwise unchanged.
CREATE OR REPLACE FUNCTION public._spotlight_weeks_for(p_user_id UUID, p_before DATE, p_limit INT)
RETURNS TABLE (week_key DATE, published_at TIMESTAMPTZ, frames JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT w.week_key, w.published_at, f.frames
    FROM public.spotlight_weeks w
    CROSS JOIN LATERAL (
        SELECT jsonb_agg(jsonb_build_object(
                   'post_id',         e.post_id,
                   'photo_id',        po.photo_id,
                   'user_id',         e.user_id,
                   'username',        u.username,
                   'display_name',    u.display_name,
                   'avatar_path',     u.avatar_path,
                   'thumb_path',      po.thumb_path,
                   'feed_path',       po.feed_path,
                   'storage_path',    po.storage_path,
                   'post_created_at', po.created_at,
                   'chosen_at',       e.chosen_at
               ) ORDER BY e.chosen_at, e.post_id) AS frames
        FROM public.spotlight_entries e
        JOIN public.posts po ON po.id = e.post_id
        JOIN public.users u ON u.id = e.user_id
        WHERE e.week_key = w.week_key
          AND e.chosen_at IS NOT NULL
          AND e.removed_at IS NULL
          AND (p_user_id IS NULL OR e.user_id = p_user_id)
          AND NOT po.hidden
          AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
    ) f
    WHERE auth.uid() IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (p_before IS NULL OR w.week_key < p_before)
      AND f.frames IS NOT NULL
    ORDER BY w.week_key DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 12), 1), 52);
$$;
REVOKE ALL ON FUNCTION public._spotlight_weeks_for(UUID, DATE, INT) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. The ratchet. Production's definition from 2026-09-25_spotlight.sql (read back from production
--    2026-09-25 and byte-identical to it), with one change: the spotlight predicate also skips a
--    hidden photo and a covered post, the same rule as publish. The loop in publish is not enough
--    on its own: profile_badges runs this for any profile read, so without the predicate change
--    a covered or hidden chosen frame in a published week would award the badge on the next read.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id
      -- 2026-09-08: the hundred are the first hundred PEOPLE. An account hidden from
      -- discovery (the App Review login) keeps its ordinal, the ordinal stays immutable,
      -- but it neither earns this nor takes a seat: the rank counted here skips it, so
      -- the 101st ordinal is the 100th founder when one hidden account sits before it.
      AND NOT u.hidden_from_discovery
      AND (SELECT count(*) FROM public.users x
           WHERE NOT x.hidden_from_discovery AND x.signup_ordinal <= u.signup_ordinal) <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) ,
    -- see five_more_badges.sql's header for the full reasoning.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. See five_more_badges.sql's own comment for the full
    -- >= vs = reasoning and the shared-earned_at behaviour.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row -- NEW. See PART 1's matching block for the full comment.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house -- NEW. Identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron -- NEW. Identical lineage join to brought_someone above, rn = 5
    -- over this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls you shot into before they developed.
    -- REWRITTEN (2026-08-18_cover_to_cover_ten_rolls.sql). It used to mean
    -- "every developed roll you were ever a member of contains a photo of
    -- yours", which had the floor at ONE roll and turned out to be trivial:
    -- of its first five holders, three earned it by joining a single roll
    -- and shooting into it. It was also unearnable forever after one miss,
    -- because the missed roll counts against you permanently -- easy for a
    -- brand-new account and impossible for an engaged one, which is exactly
    -- backwards. Cumulative counting fixes both: it always progresses, one
    -- skipped roll never poisons it, and ten is real work.
    -- Same rank-the-nth shape as every other threshold badge here, so a
    -- later eleventh roll can never displace the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one -- NEW. See PART 1's matching block for what "developed but
    -- never shared" means here and why develops_at (not is_developed) is
    -- the condition.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular -- NEW. Seven distinct app_open days. Not retroactive; see
    -- this file's header.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting.
    -- Was pure tenure: "now() >= created_at + 1 year", nothing else. That made
    -- it the only badge in the catalogue reachable by doing nothing, which is
    -- survivable at silver and wrong at gold -- and 14 of 48 accounts have never
    -- shot a single frame, so the first cohort to reach a passive gold badge
    -- would have been mostly dormant accounts collecting a medal for existing.
    --
    -- Now it needs a frame taken ON OR AFTER the first anniversary. Monotonic
    -- like everything else here: once true it stays true, and it is never
    -- blocked -- miss your anniversary week and any later frame still earns it,
    -- unlike a "shot during month twelve" window which would shut forever.
    -- earned_at is that qualifying frame, the honest instant both halves became
    -- true, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door -- NEW. Same lineage join as patron/brought_someone, rn = 10.
    -- Ten is chosen off real numbers, not a round figure: the top inviter in
    -- production has 24 joined invitees and the next has 9, so ten is held by
    -- exactly one account today with a second one invite away. Twenty would
    -- have sat empty for years.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in -- NEW. Reacted to SOMEBODY ELSE'S photo. The mirror of
    -- well_met, which fires when someone reacts to yours: one rewards being
    -- seen, this one rewards looking.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame -- NEW. Somebody tagged you in a photo. Nothing you can do to
    -- cause it, which is the point: it marks being part of someone's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter -- NEW. You tagged someone else in one of your own posts.
    -- Self-tags excluded, or this would fire for anyone who tapped their own
    -- face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it -- NEW. Wrote a caption. Reads posts.caption, NOT photos.caption:
    -- both columns exist, but a caption is typed when a frame is posted, so
    -- photos.caption holds 0 rows in production against posts.caption's 47.
    -- Written against photos first, which made the badge unearnable by anyone
    -- -- caught because the backfill granted it to nobody at all.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames -- NEW. The tenth frame ever shot, ranked so earned_at pins to
    -- that frame and a later eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN people follow you.
    -- Shipped as "somebody followed you", which the backfill granted to all 48
    -- accounts: every account HAS a follower by construction, because
    -- 2026-08-14_auto_follow_owner_backfill.sql wires one up at signup. A badge
    -- every account holds on arrival is a side effect wearing a pill, and it
    -- dilutes the bronze rung it sits on.
    -- Five was tried first and was still too generous, landing on 35 of 48.
    -- Measured across candidate thresholds -- 5:35, 8:24, 10:22, 12:20, 15:14 --
    -- ten is where the curve flattens, and the last round number before the
    -- badge starts excluding people who genuinely have an audience.
    -- Ranked rather than counted so earned_at pins to the tenth follow and an
    -- eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked_follows AS (
        SELECT f.created_at,
               ROW_NUMBER() OVER (ORDER BY f.created_at ASC, f.follower_id ASC) AS rn
        FROM public.follows f
        WHERE f.following_id = p_user_id
    )
    SELECT p_user_id, 'good_company', created_at
    FROM ranked_follows
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotlight (2026-09-25): a frame of theirs chosen and published in Spotlight. earned_at is
    -- the week's publish time. A frame taken out after publish still counts (the badge stays);
    -- one removed before publish never went out, so it does not. publish_spotlight_week runs
    -- this for each chosen person inside its own transaction.
    -- Hardening (2026-09-25): a hidden photo or a covered post never earns it, the same rule
    -- publish_spotlight_week counts by.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotlight', MIN(w.published_at)
    FROM public.spotlight_entries e
    JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = p_user_id
      AND e.chosen_at IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (e.removed_at IS NULL OR e.removed_at >= w.published_at)
      AND NOT po.hidden
      AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
      AND NOT public.post_is_covered(po.user_id, po.created_at)
    HAVING MIN(w.published_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST.
    -- Was ten, which the catalogue outgrew: adding seven badges in one day took
    -- its holders from 3 to 9 without anyone doing anything, because a fixed
    -- count gets easier every time the catalogue grows. Twenty is 80% of the 25
    -- a normal account can actually obtain (the other four are hand-granted or
    -- the closed founding window), so it reads as "you have nearly everything"
    -- rather than "you have a third of it".
    -- Still must run after every predicate above in this same pass: it is the
    -- only one that reads the ledger it writes to. WHERE badge_id NOT IN
    -- ('full_set', 'spotlight') is the explicit cannot-count-itself guarantee, and
    -- keeps the editorial spotlight badge out of a count meant to be reached by effort.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id AND eb.badge_id NOT IN ('full_set', 'spotlight')
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$function$
;

REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 7. The owner's Monday alert counts pending weeks only (no skipped or stale week). Otherwise
--    unchanged; p_now is still only for tests.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.spotlight_morning_alert(p_now TIMESTAMPTZ DEFAULT now())
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_local  TIMESTAMP := p_now AT TIME ZONE 'America/New_York';
    v_frames INT;
    v_weeks  INT;
    v_newest DATE;
    v_what   TEXT;
BEGIN
    IF extract(isodow FROM v_local) <> 1 OR extract(hour FROM v_local) <> 9 THEN
        RETURN FALSE;
    END IF;
    IF EXISTS (SELECT 1 FROM public.ops_alerts a
               WHERE a.source = 'spotlight' AND a.created_at > p_now - INTERVAL '6 days') THEN
        RETURN FALSE;
    END IF;
    SELECT count(*), count(DISTINCT e.week_key), max(e.week_key)
    INTO v_frames, v_weeks, v_newest
    FROM public.spotlight_entries e
    WHERE e.removed_at IS NULL
      AND public._spotlight_week_pending(e.week_key, p_now);
    IF v_frames = 0 THEN
        RETURN FALSE;
    END IF;
    v_what := v_frames || CASE WHEN v_frames = 1 THEN ' frame' ELSE ' frames' END;
    INSERT INTO public.ops_alerts (source, detail, created_at) VALUES ('spotlight', LEFT(
        CASE WHEN v_weeks = 1
             THEN v_what || ' waiting for the week of ' || to_char(v_newest, 'FMMonth FMDD')
                  || '. Choose and publish in the admin panel.'
             ELSE v_what || ' waiting across ' || v_weeks || ' weeks, the newest the week of '
                  || to_char(v_newest, 'FMMonth FMDD') || '. Choose and publish in the admin panel.'
        END, 500), p_now);
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.spotlight_morning_alert(TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;

-- Folded in from supabase/migrations/2026-09-25_invite_loop.sql (applied to production, confirmed 2026-09-28).
-- The invite loop, tightened (2026-09-25). Applied.
--
-- Two additive pieces, safe to re-run, no client change required.
--
-- 1. invite_earnbacks.push_sent. An invite has come back to its inviter since 2026-08-29
--    (credit_invite_earnback, on the invitee's first photo), silently: the count on the
--    invite sheet went up and nothing said so. The earn-back is the one reward the invite
--    loop has, and a reward nobody notices does not change what anyone does. send-social-push
--    reads rows with push_sent = false and tells the inviter, then flips the flag, the same
--    shape as follows.push_sent. Every row that exists when the column is added is marked sent,
--    so applying it announces only earn-backs that happen afterwards, never a backlog.
--
-- 2. invite_landing(p_code). The web page at /i/CODE shows the code and nothing about who sent
--    it. A stranger holding a link from a friend is more likely to install when the page names
--    the friend. invite_preview already answers that for the sign-in screen, but it spends the
--    'global' invite rate budget (300 an hour) that redeem_invite also spends, so page views
--    could lock real sign-ups out. This is a separate, read-only lookup with its own budget:
--    personal codes only (a campaign or roll code resolves to nothing here and the page stays
--    generic), and it returns what invite_preview already returns to anon for that code, the
--    inviter's handle and display name, plus the number of Founding 100 seats left, which the
--    nightly numbers already compute the same way. No email, no id, no invite count.

-- ------------------------------------------------------------
-- 1. Earn-back announcements
-- ------------------------------------------------------------
-- Added with DEFAULT true so every row that exists at that moment is marked sent (history, not
-- news), then the default flips to false for rows credited from now on. On a re-run ADD COLUMN IF
-- NOT EXISTS does nothing, so no later earn-back is ever silenced by running this again.
ALTER TABLE public.invite_earnbacks
    ADD COLUMN IF NOT EXISTS push_sent BOOLEAN NOT NULL DEFAULT true;
ALTER TABLE public.invite_earnbacks ALTER COLUMN push_sent SET DEFAULT false;

CREATE INDEX IF NOT EXISTS invite_earnbacks_unsent_idx
    ON public.invite_earnbacks (credited_at) WHERE NOT push_sent;

-- ------------------------------------------------------------
-- 2. The landing page's lookup
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.invite_landing(p_code TEXT)
RETURNS TABLE(username TEXT, display_name TEXT, founding_left INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_code TEXT := UPPER(TRIM(COALESCE(p_code, '')));
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;
    -- Its own budgets, never 'global': a shared link opened a thousand times must not be able to
    -- stop anyone from signing up.
    PERFORM public.bump_invite_rate('landing:global', 2000);
    PERFORM public.bump_invite_rate('landing:code:' || v_code, 60);
    RETURN QUERY
    SELECT u.username,
           u.display_name,
           GREATEST(0, 100 - (SELECT COUNT(*) FROM public.users x
                              WHERE x.signup_ordinal IS NOT NULL AND x.username <> 'applereview'))::INT
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    LIMIT 1;
END;
$$;
REVOKE ALL ON FUNCTION public.invite_landing(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_landing(TEXT) TO anon, authenticated;

-- Folded in from supabase/migrations/2026-09-26_outreach_codes.sql (applied to production, confirmed 2026-09-28).
-- Outreach invite codes from the Pi (2026-09-26). Applied.
--
-- The weekly outreach job (scripts/pi/outreach-weekly.sh, docs/ROUTINES.md) emails five to ten
-- people a week, each with their own one-use invite code. The first batch, 2026-09-25, minted
-- those codes by hand in the SQL editor. The Pi holds no service key and no management token; its
-- only database credential is the flim_reader login from 2026-09-22_pi_reader.sql, which can
-- EXECUTE two read functions and nothing else. This adds exactly two more functions and a group
-- role that holds them, so minting never needs a table grant and never widens flim_reader itself.
--
-- 1. flim_outreach: a NOLOGIN group role. It can log in as nobody. The owner grants it to
--    flim_reader by hand, WITH INHERIT FALSE (flim_reader is NOINHERIT anyway), so the memo and the
--    receiver, which connect as flim_reader, still cannot mint anything. Only a session that runs
--    SET ROLE flim_outreach first, which the outreach script does and nothing else does, can call
--    these two functions. No password here, and no GRANT to a login role here: that step is the
--    owner's, one line, in docs/ROUTINES.md.
--
-- 2. public.mint_outreach_code(p_name): one invite_campaigns row, the same shape the first batch
--    used by hand: a six character code from ABCDEFGHJKLMNPQRSTUVWXYZ23456789 (no I, O, 0 or 1),
--    attributed to the owner, live from now for 30 days, max_uses 1, note
--    'outreach <today in New York>: <name>'. The code is checked against users.invite_code,
--    invite_campaigns.code and rolls.invite_code (all three share the six character namespace
--    redeem_invite and join_roll read). The name to code mapping lives only in that note: the repo
--    is public and the code never goes into it.
--    Two guards, because the caller is an unattended job:
--    - Idempotent per person per day: the same name on the same New York date gets its unused code
--      back instead of a second one, so a retried run never hands one person two codes.
--    - At most ten outreach codes per New York date, the job's own ceiling. An eleventh raises
--      daily_cap. A runaway loop mints ten dead codes at worst, never hundreds.
--
-- 3. public.outreach_codes_status(): every outreach code with its note, uses and expiry, so the
--    job can report how many earlier codes were redeemed and can check the committed file carries
--    none of them.
--
-- Both functions are SECURITY DEFINER (owned by postgres, like memo_snapshot) because
-- invite_campaigns has RLS on and no policy at all; search_path is pinned; EXECUTE is revoked from
-- PUBLIC, anon and authenticated and granted to flim_outreach and service_role only. Safe to re-run.

-- ------------------------------------------------------------
-- 1. The group role
-- ------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'flim_outreach') THEN
        CREATE ROLE flim_outreach NOLOGIN NOINHERIT;
    END IF;
END $$;

GRANT USAGE ON SCHEMA public TO flim_outreach;

-- ------------------------------------------------------------
-- 2. Mint one code for one person
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mint_outreach_code(p_name TEXT)
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    c_alphabet CONSTANT TEXT := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    v_name  TEXT := btrim(regexp_replace(COALESCE(p_name, ''), '[[:space:]]+', ' ', 'g'));
    v_today TEXT := to_char(NOW() AT TIME ZONE 'America/New_York', 'YYYY-MM-DD');
    v_owner UUID := public.owner_user_id();
    v_note  TEXT;
    v_code  TEXT;
    v_bytes BYTEA;
    i INT;
    j INT;
BEGIN
    IF v_name = '' OR length(v_name) > 80 OR v_name ~ '[[:cntrl:]]' THEN
        RAISE EXCEPTION 'bad_name' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.users WHERE id = v_owner) THEN
        RAISE EXCEPTION 'owner_missing' USING ERRCODE = 'P0001';
    END IF;
    v_note := 'outreach ' || v_today || ': ' || v_name;

    -- One minter at a time, so the cap and the collision check cannot race each other.
    PERFORM pg_advisory_xact_lock(hashtext('public.mint_outreach_code'));

    SELECT c.code INTO v_code
    FROM public.invite_campaigns c
    WHERE c.note = v_note AND c.uses = 0 AND c.valid_until > NOW()
    ORDER BY c.created_at DESC
    LIMIT 1;
    IF v_code IS NOT NULL THEN
        RETURN v_code;
    END IF;

    IF (SELECT COUNT(*) FROM public.invite_campaigns c
        WHERE c.note LIKE 'outreach ' || v_today || ': %') >= 10 THEN
        RAISE EXCEPTION 'daily_cap' USING ERRCODE = 'P0001';
    END IF;

    FOR i IN 1..50 LOOP
        -- Bytes 0 to 5 of a v4 uuid are fully random; 256 is a multiple of 32, so byte % 32 has
        -- no bias. gen_random_uuid() is core Postgres, no pgcrypto needed.
        v_bytes := uuid_send(gen_random_uuid());
        v_code := '';
        FOR j IN 0..5 LOOP
            v_code := v_code || substr(c_alphabet, 1 + (get_byte(v_bytes, j) % 32), 1);
        END LOOP;
        EXIT WHEN NOT EXISTS (SELECT 1 FROM public.users u WHERE u.invite_code = v_code)
              AND NOT EXISTS (SELECT 1 FROM public.invite_campaigns c WHERE c.code = v_code)
              AND NOT EXISTS (SELECT 1 FROM public.rolls r WHERE r.invite_code = v_code);
        v_code := NULL;
    END LOOP;
    IF v_code IS NULL THEN
        RAISE EXCEPTION 'no_code' USING ERRCODE = 'P0001';
    END IF;

    INSERT INTO public.invite_campaigns (code, inviter_id, valid_from, valid_until, max_uses, note)
    VALUES (v_code, v_owner, NOW(), NOW() + INTERVAL '30 days', 1, v_note);
    RETURN v_code;
END;
$$;

-- ------------------------------------------------------------
-- 3. What happened to every outreach code
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.outreach_codes_status()
RETURNS TABLE(code TEXT, note TEXT, uses INT, valid_until TIMESTAMPTZ)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT c.code, c.note, c.uses, c.valid_until
    FROM public.invite_campaigns c
    WHERE c.note LIKE 'outreach %'
    ORDER BY c.created_at;
$$;

-- ------------------------------------------------------------
-- 4. Grants: flim_outreach and service_role, nobody else
-- ------------------------------------------------------------
REVOKE ALL ON FUNCTION public.mint_outreach_code(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mint_outreach_code(TEXT) TO flim_outreach, service_role;

REVOKE ALL ON FUNCTION public.outreach_codes_status() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.outreach_codes_status() TO flim_outreach, service_role;

-- Folded in from supabase/migrations/2026-09-26_spotlight_shot_this_week.sql (applied 2026-09-26).
CREATE OR REPLACE FUNCTION public.put_up_for_spotlight(p_post_id UUID)
RETURNS TABLE (
    week_key                 DATE,
    week_starts_at           TIMESTAMPTZ,
    week_closes_at           TIMESTAMPTZ,
    post_id                  UUID,
    put_up_at                TIMESTAMPTZ,
    replaced_post_id         UUID,
    replaced_post_created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_uid        UUID := auth.uid();
    v_week       DATE := public.spotlight_week_key(now());
    v_post       RECORD;
    v_old_post   UUID;
    v_old_at     TIMESTAMPTZ;
    v_put        TIMESTAMPTZ;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('spotlight:' || v_uid::text, 0));

    SELECT po.id, po.photo_id, po.hidden, po.created_at INTO v_post
    FROM public.posts po
    WHERE po.id = p_post_id AND po.user_id = v_uid
    FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_post.photo_id AND ph.user_id = v_uid) THEN
        RAISE EXCEPTION 'not_photographer' USING ERRCODE = 'P0001';
    END IF;
    IF v_post.hidden OR EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_post.photo_id AND ph.hidden) THEN
        RAISE EXCEPTION 'hidden' USING ERRCODE = 'P0001';
    END IF;
    IF v_post.created_at IS NULL OR public.spotlight_week_key(v_post.created_at) <> v_week THEN
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;
    -- Shot this week, not only posted this week: a frame dug out of the Darkroom from months ago
    -- posts today but was not this week's. The capture time is the photo's own taken_at.
    IF NOT EXISTS (SELECT 1 FROM public.photos ph
                   WHERE ph.id = v_post.photo_id AND ph.taken_at IS NOT NULL
                     AND public.spotlight_week_key(ph.taken_at) = v_week) THEN
        RAISE EXCEPTION 'not_this_week' USING ERRCODE = 'P0001';
    END IF;
    IF public.post_is_covered(v_uid, v_post.created_at) THEN
        RAISE EXCEPTION 'covered' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = p_post_id) THEN
        RAISE EXCEPTION 'tagged' USING ERRCODE = 'P0001';
    END IF;

    SELECT e.post_id, po.created_at INTO v_old_post, v_old_at
    FROM public.spotlight_entries e
    LEFT JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = v_uid AND e.week_key = v_week;

    INSERT INTO public.spotlight_entries AS e (post_id, user_id, week_key, put_up_at)
    VALUES (p_post_id, v_uid, v_week, now())
    ON CONFLICT (user_id, week_key) DO UPDATE
        SET post_id   = EXCLUDED.post_id,
            put_up_at = CASE WHEN e.post_id = EXCLUDED.post_id THEN e.put_up_at ELSE EXCLUDED.put_up_at END
        WHERE e.chosen_at IS NULL AND e.removed_at IS NULL
    RETURNING e.put_up_at INTO v_put;
    IF v_put IS NULL THEN
        -- The row exists and is chosen or removed: only possible for a week that has closed.
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;

    RETURN QUERY SELECT
        v_week,
        public._spotlight_week_start(v_week),
        public._spotlight_week_start(v_week + 7),
        p_post_id,
        v_put,
        CASE WHEN v_old_post IS DISTINCT FROM p_post_id THEN v_old_post END,
        CASE WHEN v_old_post IS DISTINCT FROM p_post_id THEN v_old_at END;
END;
$$;
REVOKE ALL ON FUNCTION public.put_up_for_spotlight(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.put_up_for_spotlight(UUID) TO authenticated;

-- Folded in from supabase/migrations/2026-09-29_three_silver_badges.sql (applied to production 2026-09-29).
-- Three silver badges (2026-09-29, for 1.6.2). Applied 2026-09-29.
--
-- docs/PLAN_1_6_2_BADGES_AND_RATING.md, section 1: Recruiter (automatic), Feedback and Bug Catcher
-- (awarded by the owner from the dashboard). Safe to re-run: every statement is IF NOT EXISTS,
-- CREATE OR REPLACE, DROP FUNCTION IF EXISTS before a changed return shape, or a DROP/ADD of a
-- CHECK as a superset of the live one. No existing row is changed.
--
--   1. Recruiter counts everyone who joined through this person, however they came in: a
--      personal code, a campaign code or a roll code. All three paths in redeem_invite write the
--      same note, 'invited_by:<uuid>', which is the attribution Brought Someone, Patron and Open
--      Door already use (lead decision, 2026-09-29). redeem_invite, the sign-up path, is not
--      touched by this migration.
--   2. earned_badges_badge_id_check gains recruiter, feedback, bug_catcher. Inline CHECKs never
--      change on a table that already exists, so both CHECKs are dropped and re-added as full
--      supersets of the live definitions (read from production 2026-09-29: 30 ids; 2 grantable).
--   3. earned_badges_grantable_check and grant_badge's allow list gain feedback and bug_catcher,
--      nothing else. grant_badge stays owner-only (is_owner()) and idempotent (ON CONFLICT DO
--      NOTHING), and now returns whether it actually inserted: TRUE for a new award, FALSE when
--      the person already held the badge (for the dashboard's "Awarded" state). No caller in the
--      app, web/ or scripts reads the result today. Its owner gate and list_feedback's now treat
--      a NULL is_owner() (no JWT subject) as not the owner.
--   4. list_feedback also returns the author's user_id, so the dashboard can award a badge to the
--      person who sent an entry without looking them up by username. The return shape changes, so
--      it is dropped first; the grants are restated exactly as before (authenticated only, the
--      owner gate lives inside the body).
--   5. The ratchet gains the Recruiter predicate. Production's definition (read back 2026-09-29,
--      identical to the last one in schema.sql) with one block added before full_set, which must
--      stay last, and one change inside full_set: like spotlight, feedback and bug_catcher are the
--      owner's choice rather than the person's own effort, so full_set does not count them.
--      Recruiter does count.
--   6. Indexes for the invite predicates: allowed_emails (note), which Brought Someone, Patron,
--      Open Door and now Recruiter all filter on and nothing indexed, and users (lower(email)),
--      the join all four use.

-- ---------------------------------------------------------------------------
-- 6. Indexes (created before the functions that lean on them)
-- ---------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS allowed_emails_note_idx ON public.allowed_emails (note);
CREATE INDEX IF NOT EXISTS users_email_lower_idx ON public.users (lower(email));

-- ---------------------------------------------------------------------------
-- 2 and 3. The catalogue and the grantable list
-- ---------------------------------------------------------------------------
ALTER TABLE public.earned_badges DROP CONSTRAINT IF EXISTS earned_badges_badge_id_check;
ALTER TABLE public.earned_badges ADD CONSTRAINT earned_badges_badge_id_check CHECK (badge_id IN (
    'brought_someone', 'chimed_in', 'chipped_in', 'cover_to_cover', 'darkroom',
    'first_in', 'first_light', 'founder', 'founding_100', 'founding_crew',
    'front_row', 'full_house', 'full_roll', 'full_set', 'good_company', 'in_frame',
    'joined_in', 'kept_one', 'one_year', 'open_door', 'packed_house', 'patron',
    'regular', 'roll_maker', 'said_it', 'shared', 'spotter', 'ten_frames', 'well_met',
    'spotlight',
    'recruiter', 'feedback', 'bug_catcher'
));

ALTER TABLE public.earned_badges DROP CONSTRAINT IF EXISTS earned_badges_grantable_check;
ALTER TABLE public.earned_badges ADD CONSTRAINT earned_badges_grantable_check CHECK (
    granted_by IS NULL OR badge_id IN ('founding_crew', 'founder', 'feedback', 'bug_catcher')
);

CREATE OR REPLACE FUNCTION public.grant_badge(p_user_id UUID, p_badge_id TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    -- COALESCE: is_owner() is NULL, not FALSE, when auth.uid() is NULL (a session with no JWT
    -- subject), and IF NOT NULL does not take the branch. Only trusted server roles can be in
    -- that position (anon has no EXECUTE), but the gate should not depend on it.
    IF NOT COALESCE(public.is_owner(), FALSE) THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    IF p_badge_id NOT IN ('founding_crew', 'founder', 'feedback', 'bug_catcher') THEN
        RAISE EXCEPTION 'badge % is not grantable', p_badge_id;
    END IF;

    INSERT INTO public.earned_badges (user_id, badge_id, earned_at, granted_by)
    VALUES (p_user_id, p_badge_id, now(), auth.uid())
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- TRUE when this call awarded it, FALSE when they already held it.
    RETURN FOUND;
END;
$$;
REVOKE ALL ON FUNCTION public.grant_badge(UUID, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.grant_badge(UUID, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.grant_badge(UUID, TEXT) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. list_feedback with the author's id
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.list_feedback();
CREATE FUNCTION public.list_feedback()
RETURNS TABLE (
    id           UUID,
    message      TEXT,
    app_version  TEXT,
    app_build    TEXT,
    os_version   TEXT,
    device_model TEXT,
    username     TEXT,
    created_at   TIMESTAMPTZ,
    user_id      UUID
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    -- COALESCE: is_owner() is NULL, not FALSE, when auth.uid() is NULL (a session with no JWT
    -- subject), and IF NOT NULL does not take the branch. Only trusted server roles can be in
    -- that position (anon has no EXECUTE), but the gate should not depend on it.
    IF NOT COALESCE(public.is_owner(), FALSE) THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT
        f.id,
        f.message,
        f.app_version,
        f.app_build,
        f.os_version,
        f.device_model,
        u.username,
        f.created_at,
        f.user_id
    FROM public.feedback f
    LEFT JOIN public.users u ON u.id = f.user_id
    WHERE NOT f.handled
    ORDER BY f.created_at ASC;
END;
$$;
REVOKE ALL ON FUNCTION public.list_feedback() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_feedback() FROM anon;
GRANT EXECUTE ON FUNCTION public.list_feedback() TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. The ratchet with the Recruiter predicate
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id
      -- 2026-09-08: the hundred are the first hundred PEOPLE. An account hidden from
      -- discovery (the App Review login) keeps its ordinal, the ordinal stays immutable,
      -- but it neither earns this nor takes a seat: the rank counted here skips it, so
      -- the 101st ordinal is the 100th founder when one hidden account sits before it.
      AND NOT u.hidden_from_discovery
      AND (SELECT count(*) FROM public.users x
           WHERE NOT x.hidden_from_discovery AND x.signup_ordinal <= u.signup_ordinal) <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) ,
    -- see five_more_badges.sql's header for the full reasoning.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. See five_more_badges.sql's own comment for the full
    -- >= vs = reasoning and the shared-earned_at behaviour.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row -- NEW. See PART 1's matching block for the full comment.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house -- NEW. Identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron -- NEW. Identical lineage join to brought_someone above, rn = 5
    -- over this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls you shot into before they developed.
    -- REWRITTEN (2026-08-18_cover_to_cover_ten_rolls.sql). It used to mean
    -- "every developed roll you were ever a member of contains a photo of
    -- yours", which had the floor at ONE roll and turned out to be trivial:
    -- of its first five holders, three earned it by joining a single roll
    -- and shooting into it. It was also unearnable forever after one miss,
    -- because the missed roll counts against you permanently -- easy for a
    -- brand-new account and impossible for an engaged one, which is exactly
    -- backwards. Cumulative counting fixes both: it always progresses, one
    -- skipped roll never poisons it, and ten is real work.
    -- Same rank-the-nth shape as every other threshold badge here, so a
    -- later eleventh roll can never displace the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one -- NEW. See PART 1's matching block for what "developed but
    -- never shared" means here and why develops_at (not is_developed) is
    -- the condition.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular -- NEW. Seven distinct app_open days. Not retroactive; see
    -- this file's header.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting.
    -- Was pure tenure: "now() >= created_at + 1 year", nothing else. That made
    -- it the only badge in the catalogue reachable by doing nothing, which is
    -- survivable at silver and wrong at gold -- and 14 of 48 accounts have never
    -- shot a single frame, so the first cohort to reach a passive gold badge
    -- would have been mostly dormant accounts collecting a medal for existing.
    --
    -- Now it needs a frame taken ON OR AFTER the first anniversary. Monotonic
    -- like everything else here: once true it stays true, and it is never
    -- blocked -- miss your anniversary week and any later frame still earns it,
    -- unlike a "shot during month twelve" window which would shut forever.
    -- earned_at is that qualifying frame, the honest instant both halves became
    -- true, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door -- NEW. Same lineage join as patron/brought_someone, rn = 10.
    -- Ten is chosen off real numbers, not a round figure: the top inviter in
    -- production has 24 joined invitees and the next has 9, so ten is held by
    -- exactly one account today with a second one invite away. Twenty would
    -- have sat empty for years.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in -- NEW. Reacted to SOMEBODY ELSE'S photo. The mirror of
    -- well_met, which fires when someone reacts to yours: one rewards being
    -- seen, this one rewards looking.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame -- NEW. Somebody tagged you in a photo. Nothing you can do to
    -- cause it, which is the point: it marks being part of someone's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter -- NEW. You tagged someone else in one of your own posts.
    -- Self-tags excluded, or this would fire for anyone who tapped their own
    -- face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it -- NEW. Wrote a caption. Reads posts.caption, NOT photos.caption:
    -- both columns exist, but a caption is typed when a frame is posted, so
    -- photos.caption holds 0 rows in production against posts.caption's 47.
    -- Written against photos first, which made the badge unearnable by anyone
    -- -- caught because the backfill granted it to nobody at all.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames -- NEW. The tenth frame ever shot, ranked so earned_at pins to
    -- that frame and a later eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN people follow you.
    -- Shipped as "somebody followed you", which the backfill granted to all 48
    -- accounts: every account HAS a follower by construction, because
    -- 2026-08-14_auto_follow_owner_backfill.sql wires one up at signup. A badge
    -- every account holds on arrival is a side effect wearing a pill, and it
    -- dilutes the bronze rung it sits on.
    -- Five was tried first and was still too generous, landing on 35 of 48.
    -- Measured across candidate thresholds -- 5:35, 8:24, 10:22, 12:20, 15:14 --
    -- ten is where the curve flattens, and the last round number before the
    -- badge starts excluding people who genuinely have an audience.
    -- Ranked rather than counted so earned_at pins to the tenth follow and an
    -- eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked_follows AS (
        SELECT f.created_at,
               ROW_NUMBER() OVER (ORDER BY f.created_at ASC, f.follower_id ASC) AS rn
        FROM public.follows f
        WHERE f.following_id = p_user_id
    )
    SELECT p_user_id, 'good_company', created_at
    FROM ranked_follows
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotlight (2026-09-25): a frame of theirs chosen and published in Spotlight. earned_at is
    -- the week's publish time. A frame taken out after publish still counts (the badge stays);
    -- one removed before publish never went out, so it does not. publish_spotlight_week runs
    -- this for each chosen person inside its own transaction.
    -- Hardening (2026-09-25): a hidden photo or a covered post never earns it, the same rule
    -- publish_spotlight_week counts by.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotlight', MIN(w.published_at)
    FROM public.spotlight_entries e
    JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = p_user_id
      AND e.chosen_at IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (e.removed_at IS NULL OR e.removed_at >= w.published_at)
      AND NOT po.hidden
      AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
      AND NOT public.post_is_covered(po.user_id, po.created_at)
    HAVING MIN(w.published_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- recruiter (2026-09-29): three people who joined through this user, however they came in
    -- (the same 'invited_by:<uuid>' lineage as brought_someone, patron and open_door: a personal,
    -- campaign or roll code), are still shooting a month in: the account is at least 30 days old
    -- and took a frame on or after its 30th day. earned_at is the frame that made the third one
    -- count, ranked so a fourth can never move it and a later quiet spell can never take it away.
    -- Index path: allowed_emails_note_idx, users_email_lower_idx, then the photos (user_id,
    -- taken_at) index for the first late frame.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH qualifying AS (
        SELECT u.id AS invitee_id, late.taken_at AS qualified_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        CROSS JOIN LATERAL (
            SELECT p.taken_at
            FROM public.photos p
            WHERE p.user_id = u.id
              AND p.taken_at >= u.created_at + INTERVAL '30 days'
            ORDER BY p.taken_at ASC
            LIMIT 1
        ) late
        WHERE ae.note = 'invited_by:' || p_user_id::text
          AND u.id <> p_user_id
          AND u.created_at <= now() - INTERVAL '30 days'
    ), ranked AS (
        SELECT qualified_at,
               ROW_NUMBER() OVER (ORDER BY qualified_at ASC, invitee_id ASC) AS rn
        FROM qualifying
    )
    SELECT p_user_id, 'recruiter', qualified_at
    FROM ranked
    WHERE rn = 3
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST.
    -- Was ten, which the catalogue outgrew: adding seven badges in one day took
    -- its holders from 3 to 9 without anyone doing anything, because a fixed
    -- count gets easier every time the catalogue grows. Twenty is 80% of the 25
    -- a normal account can actually obtain (the other four are hand-granted or
    -- the closed founding window), so it reads as "you have nearly everything"
    -- rather than "you have a third of it".
    -- Still must run after every predicate above in this same pass: it is the
    -- only one that reads the ledger it writes to. WHERE badge_id NOT IN
    -- ('full_set', ...) is the explicit cannot-count-itself guarantee, and keeps the
    -- editorial spotlight badge and the owner-awarded feedback and bug_catcher (2026-09-29)
    -- out of a count meant to be reached by effort.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id
          AND eb.badge_id NOT IN ('full_set', 'spotlight', 'feedback', 'bug_catcher')
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$function$
;

REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM PUBLIC, anon, authenticated;

-- 5. The rating prompt's four "asked" counters (1.6.2, ReviewPrompt): which good moment asked.
--    A superset of the live list, so nothing already logged can fail it. The events only say the
--    app asked; whether Apple showed the card, or what anyone gave, is never known.
ALTER TABLE public.usage_events DROP CONSTRAINT IF EXISTS usage_events_event_check;
ALTER TABLE public.usage_events ADD CONSTRAINT usage_events_event_check CHECK (event IN (
    'app_open', 'photo_captured', 'post_shared', 'feed_viewed', 'reveal_watched',
    'invite_shared_profile', 'invite_shared_feed', 'invite_shared_reveal',
    'spotlight_put_up', 'spotlight_withdraw', 'spotlight_strip_open', 'spotlight_weeks_open',
    'review_asked_spotlight', 'review_asked_reveal', 'review_asked_tenth_post', 'review_asked_reactions'
));

-- Folded in from supabase/migrations/2026-09-29_review_account_takes_no_seat.sql (NOT YET APPLIED to production).
-- The App Review account takes no seat (2026-09-29, owner decision). NOT YET APPLIED. The owner
-- applies it.
--
-- The review login (username applereview, hidden_from_discovery) was given signup_ordinal 20 at
-- signup, like everyone. Founding 100 already skips it when it ranks people (2026-09-08), but its
-- number still sits in the sequence: real people run 1..19 and 21..80, so the 100th real person
-- would be #101 on their profile, and the founding-full push (signup_ordinal <= 100) would miss
-- them. This makes the numbers the people's own:
--
--   1. signup_ordinal becomes nullable. NULL means "not a member number", and only a review
--      account holds it. The unique index stays; Postgres lets any number of NULLs share it.
--   SUPERSEDED IN PART 2026-10-06 (2026-10-06_review_account_by_identity.sql): steps 2 and 4
--   below matched the review login by username, so a real member named like it lost a number
--   at signup or could re-fire the shift. Step 2 is replaced there by an identity test (auth
--   email review@flim-app.com); step 4 is rewritten in place below to the same identity and
--   can no longer run again. Do not restore the name tests.
--
--   2. assign_signup_ordinal gives a review-named account (applereview, or applereview followed by
--      digits, lower-cased) NULL at signup, and everyone else MAX + 1 as before. MAX ignores
--      NULLs, so after the shift below the next real signup is 80: no gap, no reuse. Username is
--      the only signal at INSERT time (the client's INSERT grant is id, email, username,
--      invite_code, display_name; hidden_from_discovery is set later by hand), so a future review
--      account must be created under that name to be kept out. One renamed to it later keeps the
--      number it was given, since the number never changes after signup.
--   3. The ratchet's founding_100 predicate gains "AND u.signup_ordinal IS NOT NULL". Without it
--      a NULL ordinal counts nobody ahead of it and passes the rank test; the hidden flag is all
--      that keeps the review login out today, and a re-created review account is not hidden
--      until the owner flags it. Production's definition (read back 2026-09-29, identical to the
--      last one in schema.sql, three silver badges included) with that one line added.
--   4. The shift, once. Guarded on a review-named account still holding a number, so a second
--      run finds none and changes nothing. For each such account, highest number first: its
--      number goes to NULL and every number above it moves down by one (21 becomes 20, ..., 80
--      becomes 79). The unique index is not deferrable and a single "ordinal - 1" UPDATE could
--      collide mid-statement depending on row order, so the move goes through negatives: every
--      moving row becomes -(ordinal - 1), all distinct and below every real number, then flips
--      back. lock_signup_ordinal_trigger pins the column on every UPDATE, so it is disabled for
--      the length of the block and re-enabled inside it (ALTER TABLE is transactional: any error
--      rolls the whole block back with the trigger still on). The explicit table lock taken first
--      keeps any signup from reading MAX halfway through. In practice step 1's DROP NOT NULL
--      already holds an ACCESS EXCLUSIVE lock on users until COMMIT, so reads and writes of users
--      wait for the whole migration: measured in milliseconds on 80 rows, but run it on its own.
--
-- Outcomes, counted read-only against production 2026-09-29 (80 accounts, ordinals 1..80 with no
-- gap, applereview the only hidden account and the only review-named one):
--   - Numbers: the 60 people at 21..80 each show one lower on their profile. Nobody at 1..19 moves.
--   - Badges: nobody gains or loses one. founding_100 is the only predicate that reads the
--     number, it already ranked people with the hidden account skipped, and the shift keeps every
--     person's rank. 79 people hold it today, applereview does not, and none of that changes.
--     The ratchet is not re-run here: there is nothing for it to find.
--   - Seats: founding_left stays 21 (nightly_numbers, invite_landing and the one-shot push already
--     counted non-NULL ordinals minus applereview; they now agree without the name test, which
--     stays, harmless). The 100th person now gets #100, and founding-full's "signup_ordinal
--     <= 100" reaches exactly the hundred people who hold the badge.
--
-- Verify after applying (expect: NULL | 79 | 1 | 79 | 79 if nobody has signed up since 2026-09-29,
-- else 79 plus the newcomers in the last three columns; and 0 rows from the second query):
--   SELECT (SELECT signup_ordinal FROM public.users WHERE username = 'applereview'),
--          count(signup_ordinal), min(signup_ordinal), max(signup_ordinal),
--          count(DISTINCT signup_ordinal) FROM public.users;
--   SELECT g FROM generate_series(1, (SELECT max(signup_ordinal) FROM public.users)) g
--   WHERE g NOT IN (SELECT signup_ordinal FROM public.users WHERE signup_ordinal IS NOT NULL);


-- ---------------------------------------------------------------------------
-- 1. NULL is allowed (idempotent: DROP NOT NULL on a nullable column is a no-op)
-- ---------------------------------------------------------------------------
ALTER TABLE public.users ALTER COLUMN signup_ordinal DROP NOT NULL;

-- ---------------------------------------------------------------------------
-- 2. Assignment: review accounts get no number
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.assign_signup_ordinal()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_next INT;
BEGIN
    -- The App Review login, or a re-created one, is not a member: no number, no seat. Set
    -- explicitly so a crafted INSERT can never choose one either.
    IF lower(COALESCE(NEW.username, '')) ~ '^applereview[0-9]*$' THEN
        NEW.signup_ordinal := NULL;
        RETURN NEW;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('public.users.signup_ordinal'));
    -- MAX skips NULLs, so review accounts never move the count.
    SELECT COALESCE(MAX(signup_ordinal), 0) + 1 INTO v_next FROM public.users;
    NEW.signup_ordinal := v_next;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.assign_signup_ordinal() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. The ratchet: no number, no founding_100
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id
      -- 2026-09-08: the hundred are the first hundred PEOPLE. An account hidden from
      -- discovery (the App Review login) keeps its ordinal, the ordinal stays immutable,
      -- but it neither earns this nor takes a seat: the rank counted here skips it, so
      -- the 101st ordinal is the 100th founder when one hidden account sits before it.
      AND NOT u.hidden_from_discovery
      -- 2026-09-29: an account with no number (the review login, which no longer takes one)
      -- never earns it. Without this line a NULL ordinal counts nobody ahead of it, so the
      -- rank test below would read 0 and pass.
      AND u.signup_ordinal IS NOT NULL
      AND (SELECT count(*) FROM public.users x
           WHERE NOT x.hidden_from_discovery AND x.signup_ordinal <= u.signup_ordinal) <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) ,
    -- see five_more_badges.sql's header for the full reasoning.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. See five_more_badges.sql's own comment for the full
    -- >= vs = reasoning and the shared-earned_at behaviour.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row -- NEW. See PART 1's matching block for the full comment.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house -- NEW. Identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron -- NEW. Identical lineage join to brought_someone above, rn = 5
    -- over this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls you shot into before they developed.
    -- REWRITTEN (2026-08-18_cover_to_cover_ten_rolls.sql). It used to mean
    -- "every developed roll you were ever a member of contains a photo of
    -- yours", which had the floor at ONE roll and turned out to be trivial:
    -- of its first five holders, three earned it by joining a single roll
    -- and shooting into it. It was also unearnable forever after one miss,
    -- because the missed roll counts against you permanently -- easy for a
    -- brand-new account and impossible for an engaged one, which is exactly
    -- backwards. Cumulative counting fixes both: it always progresses, one
    -- skipped roll never poisons it, and ten is real work.
    -- Same rank-the-nth shape as every other threshold badge here, so a
    -- later eleventh roll can never displace the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one -- NEW. See PART 1's matching block for what "developed but
    -- never shared" means here and why develops_at (not is_developed) is
    -- the condition.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular -- NEW. Seven distinct app_open days. Not retroactive; see
    -- this file's header.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting.
    -- Was pure tenure: "now() >= created_at + 1 year", nothing else. That made
    -- it the only badge in the catalogue reachable by doing nothing, which is
    -- survivable at silver and wrong at gold -- and 14 of 48 accounts have never
    -- shot a single frame, so the first cohort to reach a passive gold badge
    -- would have been mostly dormant accounts collecting a medal for existing.
    --
    -- Now it needs a frame taken ON OR AFTER the first anniversary. Monotonic
    -- like everything else here: once true it stays true, and it is never
    -- blocked -- miss your anniversary week and any later frame still earns it,
    -- unlike a "shot during month twelve" window which would shut forever.
    -- earned_at is that qualifying frame, the honest instant both halves became
    -- true, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door -- NEW. Same lineage join as patron/brought_someone, rn = 10.
    -- Ten is chosen off real numbers, not a round figure: the top inviter in
    -- production has 24 joined invitees and the next has 9, so ten is held by
    -- exactly one account today with a second one invite away. Twenty would
    -- have sat empty for years.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in -- NEW. Reacted to SOMEBODY ELSE'S photo. The mirror of
    -- well_met, which fires when someone reacts to yours: one rewards being
    -- seen, this one rewards looking.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame -- NEW. Somebody tagged you in a photo. Nothing you can do to
    -- cause it, which is the point: it marks being part of someone's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter -- NEW. You tagged someone else in one of your own posts.
    -- Self-tags excluded, or this would fire for anyone who tapped their own
    -- face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it -- NEW. Wrote a caption. Reads posts.caption, NOT photos.caption:
    -- both columns exist, but a caption is typed when a frame is posted, so
    -- photos.caption holds 0 rows in production against posts.caption's 47.
    -- Written against photos first, which made the badge unearnable by anyone
    -- -- caught because the backfill granted it to nobody at all.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames -- NEW. The tenth frame ever shot, ranked so earned_at pins to
    -- that frame and a later eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN people follow you.
    -- Shipped as "somebody followed you", which the backfill granted to all 48
    -- accounts: every account HAS a follower by construction, because
    -- 2026-08-14_auto_follow_owner_backfill.sql wires one up at signup. A badge
    -- every account holds on arrival is a side effect wearing a pill, and it
    -- dilutes the bronze rung it sits on.
    -- Five was tried first and was still too generous, landing on 35 of 48.
    -- Measured across candidate thresholds -- 5:35, 8:24, 10:22, 12:20, 15:14 --
    -- ten is where the curve flattens, and the last round number before the
    -- badge starts excluding people who genuinely have an audience.
    -- Ranked rather than counted so earned_at pins to the tenth follow and an
    -- eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked_follows AS (
        SELECT f.created_at,
               ROW_NUMBER() OVER (ORDER BY f.created_at ASC, f.follower_id ASC) AS rn
        FROM public.follows f
        WHERE f.following_id = p_user_id
    )
    SELECT p_user_id, 'good_company', created_at
    FROM ranked_follows
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotlight (2026-09-25): a frame of theirs chosen and published in Spotlight. earned_at is
    -- the week's publish time. A frame taken out after publish still counts (the badge stays);
    -- one removed before publish never went out, so it does not. publish_spotlight_week runs
    -- this for each chosen person inside its own transaction.
    -- Hardening (2026-09-25): a hidden photo or a covered post never earns it, the same rule
    -- publish_spotlight_week counts by.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotlight', MIN(w.published_at)
    FROM public.spotlight_entries e
    JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = p_user_id
      AND e.chosen_at IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (e.removed_at IS NULL OR e.removed_at >= w.published_at)
      AND NOT po.hidden
      AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
      AND NOT public.post_is_covered(po.user_id, po.created_at)
    HAVING MIN(w.published_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- recruiter (2026-09-29): three people who joined through this user, however they came in
    -- (the same 'invited_by:<uuid>' lineage as brought_someone, patron and open_door: a personal,
    -- campaign or roll code), are still shooting a month in: the account is at least 30 days old
    -- and took a frame on or after its 30th day. earned_at is the frame that made the third one
    -- count, ranked so a fourth can never move it and a later quiet spell can never take it away.
    -- Index path: allowed_emails_note_idx, users_email_lower_idx, then the photos (user_id,
    -- taken_at) index for the first late frame.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH qualifying AS (
        SELECT u.id AS invitee_id, late.taken_at AS qualified_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        CROSS JOIN LATERAL (
            SELECT p.taken_at
            FROM public.photos p
            WHERE p.user_id = u.id
              AND p.taken_at >= u.created_at + INTERVAL '30 days'
            ORDER BY p.taken_at ASC
            LIMIT 1
        ) late
        WHERE ae.note = 'invited_by:' || p_user_id::text
          AND u.id <> p_user_id
          AND u.created_at <= now() - INTERVAL '30 days'
    ), ranked AS (
        SELECT qualified_at,
               ROW_NUMBER() OVER (ORDER BY qualified_at ASC, invitee_id ASC) AS rn
        FROM qualifying
    )
    SELECT p_user_id, 'recruiter', qualified_at
    FROM ranked
    WHERE rn = 3
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST.
    -- Was ten, which the catalogue outgrew: adding seven badges in one day took
    -- its holders from 3 to 9 without anyone doing anything, because a fixed
    -- count gets easier every time the catalogue grows. Twenty is 80% of the 25
    -- a normal account can actually obtain (the other four are hand-granted or
    -- the closed founding window), so it reads as "you have nearly everything"
    -- rather than "you have a third of it".
    -- Still must run after every predicate above in this same pass: it is the
    -- only one that reads the ledger it writes to. WHERE badge_id NOT IN
    -- ('full_set', ...) is the explicit cannot-count-itself guarantee, and keeps the
    -- editorial spotlight badge and the owner-awarded feedback and bug_catcher (2026-09-29)
    -- out of a count meant to be reached by effort.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id
          AND eb.badge_id NOT IN ('full_set', 'spotlight', 'feedback', 'bug_catcher')
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$function$
;

REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 4. The shift, once
-- ---------------------------------------------------------------------------
-- Ran in production on 2026-09-29. Rewritten 2026-10-06 (2026-10-06_review_account_by_identity.sql)
-- so that it can never run again: it was guarded by the username pattern, and a real member who
-- renamed to "applereview3" would have fired it on the next rerun of this file, taking their
-- number and moving everyone above them down one. It now acts only on the review login by
-- identity (auth email review@flim-app.com, written by Auth, never by the app), only if that
-- account signed up before this shift existed, and only while no account holds NULL yet. All
-- three held exactly once, in production before 2026-09-29. Afterwards the review login holds
-- NULL, any later review login is given NULL at signup (assign_signup_ordinal), and the lock
-- trigger pins every number, so a rerun finds nothing to do. A fresh database has no users here.
DO $do$
DECLARE
    v_id  UUID;
    v_ord INT;
BEGIN
    SELECT u.id, u.signup_ordinal INTO v_id, v_ord
    FROM public.users u
    JOIN auth.users a ON a.id = u.id
    WHERE lower(a.email) = 'review@flim-app.com'
      AND a.created_at < TIMESTAMPTZ '2026-09-30 00:00:00+00'
    ORDER BY u.signup_ordinal NULLS FIRST
    LIMIT 1;
    IF v_ord IS NULL
       OR EXISTS (SELECT 1 FROM public.users WHERE signup_ordinal IS NULL) THEN
        RETURN;  -- already done, or nothing to do: nothing moves on a second run
    END IF;

    LOCK TABLE public.users IN SHARE ROW EXCLUSIVE MODE;
    ALTER TABLE public.users DISABLE TRIGGER lock_signup_ordinal_trigger;

    UPDATE public.users SET signup_ordinal = NULL WHERE id = v_id;
    UPDATE public.users SET signup_ordinal = -(signup_ordinal - 1)
    WHERE signup_ordinal > v_ord;
    UPDATE public.users SET signup_ordinal = -signup_ordinal
    WHERE signup_ordinal < 0;

    ALTER TABLE public.users ENABLE TRIGGER lock_signup_ordinal_trigger;
END
$do$;

-- Folded in from supabase/migrations/2026-09-29_client_timezone.sql (pending).
--
-- Nothing in the database says where anyone is. Apple's territory reports say which storefront an
-- Apple ID belongs to (everyone reads "US", including people shooting from Bali), and the site's
-- analytics know a visitor's country but not their account. The app already computes the phone's
-- IANA time zone (TimeZone.current.identifier, sent to every Chapters RPC as p_timezone), so the
-- once-per-launch version stamp now carries it too: one nullable column on client_versions,
-- overwritten on every launch alongside version and build. Coarse on purpose. It needs no
-- permission, it does not move with a VPN, and it is the same value the app already uses to
-- decide when a month starts. Nothing finer (location permission, IP lookups) is wanted.
--
-- The function gains a third parameter with a default. The old two-parameter signature is
-- dropped first so a call with two named arguments (every build before this one) resolves to the
-- new function with p_timezone NULL, instead of Postgres refusing an ambiguous overload. Junk is
-- stored as NULL, never an error: the client call is try?-swallowed and must stay free.

ALTER TABLE public.client_versions ADD COLUMN IF NOT EXISTS timezone text;

DROP FUNCTION IF EXISTS public.report_client_version(text, text);

CREATE OR REPLACE FUNCTION public.report_client_version(p_version text, p_build text DEFAULT NULL,
                                                        p_timezone text DEFAULT NULL)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    tz text;
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN;
    END IF;
    IF p_version IS NULL OR length(p_version) = 0 OR length(p_version) > 32
       OR length(COALESCE(p_build, '')) > 32 THEN
        RETURN;
    END IF;
    -- An IANA name: letters, digits, slash, underscore, plus, minus, dot (Etc/GMT+8, America/Argentina/Buenos_Aires).
    tz := CASE WHEN p_timezone ~ '^[A-Za-z0-9_+./-]{1,64}$' THEN p_timezone END;

    INSERT INTO public.client_versions (user_id, version, build, timezone, updated_at)
    VALUES (auth.uid(), p_version, p_build, tz, now())
    ON CONFLICT (user_id)
    DO UPDATE SET version = EXCLUDED.version,
                  build   = EXCLUDED.build,
                  timezone = EXCLUDED.timezone,
                  updated_at = now();
END;
$function$;
REVOKE ALL ON FUNCTION public.report_client_version(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.report_client_version(text, text, text) TO authenticated;

-- Where are people, once builds with the stamp are out (owner, read-only):
--   select coalesce(timezone, 'unknown') as zone, count(*) as people,
--          count(*) filter (where updated_at > now() - interval '7 days') as seen_this_week
--     from public.client_versions group by 1 order by 2 desc;

-- Folded in from supabase/migrations/2026-09-29_backend_audit_b2_b14.sql (pending).
-- Backend audit follow-ups, 2026-09-29 (docs/AUDIT_1_6_1_POLISH_2026-09-28.md, section B). NOT YET APPLIED.
--
-- Six pieces, each additive or a same-signature replacement. No data is transformed or deleted.
--
--   B-3   invite_preview no longer spends the 'global' budget that redeem_invite spends. 300
--         signed-out previews an hour could stop every signup for the rest of that hour. Preview
--         now has its own ceiling ('preview:global', 600 an hour) and a per-client key checked
--         first ('preview:ip:<address>', 60 an hour). redeem_invite keeps 'global' unchanged.
--   B-14  invite_landing's 'landing:global' (2000 an hour) could be spent by one client asking
--         for made-up codes, turning the page generic for everyone. It gains the same per-client
--         key ('landing:ip:<address>', 120 an hour), checked first.
--   B-7   Only a person's own invite code earns an invite back (owner decision 2026-09-29).
--         redeem_invite records how someone was admitted (allowed_emails.via: personal, campaign
--         or roll); credit_invite_earnback refills an invite, and leaves a row for the "Your invite
--         came back" push, only for personal-code admissions. Attribution is untouched: the note
--         stays 'invited_by:<uuid>' on every path, so Recruiter, Brought Someone, Patron, Open
--         Door, the invite tree and the first-run follow count roll and campaign admissions
--         exactly as before.
--   B-10  photos_unpushed_develop_idx covered every personal photo (roll_id NULL), which
--         send-develop-push never reads and never marks, so the "unsent" index grew with every
--         personal shot. Replaced by a partial on roll photos only. posts.push_sent, polled by
--         send-social-push every two minutes, gains the partial index its siblings have.
--   B-12  gate_new_auth_user (the invite gate trigger on auth.users) was executable by PUBLIC,
--         anon and authenticated. A trigger function cannot be called directly, but the house
--         rule is that every internal and trigger function revokes EXECUTE; this one was missed.
--         Revoking does not affect the trigger, which Postgres fires without an EXECUTE check.
--
--   B-11  (server half) invite_preview returns inviter_id to anon. Every installed build decodes
--         it as a required UUID and keeps it for the new account's first follow, so it cannot be
--         removed yet. get_own_inviter() gives a signed-in account its own inviter instead, read
--         from its own allowlist row; once every installed build uses it, invite_preview can stop
--         returning inviter_id to anon. invite_preview's result is unchanged here.

-- ------------------------------------------------------------
-- B-3 and B-14: a per-client rate key
-- ------------------------------------------------------------
-- The caller's address, as PostgREST passes the request headers to the transaction. Cloudflare's
-- cf-connecting-ip first (set by the edge, not by the client), then the first x-forwarded-for
-- hop. NULL when there is no request (SQL editor, cron) or nothing usable, and the callers then
-- skip the per-client key: never a shared bucket that one caller could fill for everyone.
CREATE OR REPLACE FUNCTION public.invite_rate_client()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
DECLARE
    v_headers JSON;
    v_ip      TEXT;
BEGIN
    BEGIN
        v_headers := NULLIF(current_setting('request.headers', true), '')::json;
    EXCEPTION WHEN OTHERS THEN
        RETURN NULL;
    END;
    IF v_headers IS NULL THEN
        RETURN NULL;
    END IF;
    v_ip := NULLIF(TRIM(COALESCE(v_headers->>'cf-connecting-ip',
                                 split_part(COALESCE(v_headers->>'x-forwarded-for', ''), ',', 1))), '');
    IF v_ip IS NULL OR length(v_ip) > 64 THEN
        RETURN NULL;
    END IF;
    RETURN lower(v_ip);
END;
$$;
REVOKE ALL ON FUNCTION public.invite_rate_client() FROM PUBLIC, anon, authenticated;

-- Same signature and return shape as the 2026-09-15 definition; only the rate keys change.
--
-- 2026-09-29, B-11: inviter_id is still returned to anon ON PURPOSE. Every installed build decodes
-- it as a required UUID and uses it for the new account's inviter follow. It may be set to NULL
-- for anon (auth.uid() IS NULL) only once every installed build takes the inviter from
-- public.get_own_inviter() after sign-in instead, weeks from now. Changing it sooner breaks the
-- invite preview and the inviter follow on every older phone.
-- The per-client key is bumped first. A call refused by any key raises, which rolls back every
-- counter this call touched, so a refused call never spends the shared ceiling.
CREATE OR REPLACE FUNCTION public.invite_preview(p_code text)
 RETURNS TABLE(inviter_id uuid, username text, display_name text, roll_name text, kind text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_code   TEXT := UPPER(TRIM(p_code));
    v_client TEXT := public.invite_rate_client();
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;
    IF v_client IS NOT NULL THEN
        PERFORM public.bump_invite_rate('preview:ip:' || v_client, 60);
    END IF;
    -- Its own ceiling, never 'global': looking a code up must not be able to stop anyone from
    -- redeeming one.
    PERFORM public.bump_invite_rate('preview:global', 600);
    PERFORM public.bump_invite_rate('preview:code:' || v_code, 40);
    RETURN QUERY
    SELECT u.id, u.username, u.display_name, NULL::TEXT, 'personal'::TEXT
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    UNION ALL
    SELECT u.id, u.username, u.display_name, NULL::TEXT, 'campaign'::TEXT
    FROM public.invite_campaigns c
    JOIN public.users u ON u.id = c.inviter_id
    WHERE c.code = v_code
      AND NOW() >= c.valid_from AND NOW() < c.valid_until
      AND (c.max_uses IS NULL OR c.uses < c.max_uses)
    UNION ALL
    SELECT u.id, u.username, u.display_name, r.name, 'roll'::TEXT
    FROM public.rolls r
    JOIN public.users u ON u.id = r.created_by
    WHERE r.invite_code = v_code
      AND NOT public.is_roll_developed(r.id)
    LIMIT 1;
END;
$function$;
REVOKE ALL ON FUNCTION public.invite_preview(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_preview(text) TO anon, authenticated;

-- Same signature and return shape as the 2026-09-25 definition; only the per-client key is new.
CREATE OR REPLACE FUNCTION public.invite_landing(p_code TEXT)
RETURNS TABLE(username TEXT, display_name TEXT, founding_left INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_code   TEXT := UPPER(TRIM(COALESCE(p_code, '')));
    v_client TEXT := public.invite_rate_client();
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;
    -- Its own budgets, never 'global': a shared link opened a thousand times must not be able to
    -- stop anyone from signing up. The per-client key comes first, so one client asking for
    -- made-up codes runs out of its own allowance long before the page's shared one.
    IF v_client IS NOT NULL THEN
        PERFORM public.bump_invite_rate('landing:ip:' || v_client, 120);
    END IF;
    PERFORM public.bump_invite_rate('landing:global', 2000);
    PERFORM public.bump_invite_rate('landing:code:' || v_code, 60);
    RETURN QUERY
    SELECT u.username,
           u.display_name,
           GREATEST(0, 100 - (SELECT COUNT(*) FROM public.users x
                              WHERE x.signup_ordinal IS NOT NULL AND x.username <> 'applereview'))::INT
    FROM public.users u
    WHERE u.invite_code = v_code
      AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
    LIMIT 1;
END;
$$;
REVOKE ALL ON FUNCTION public.invite_landing(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_landing(TEXT) TO anon, authenticated;

-- ------------------------------------------------------------
-- B-7: only a personal code earns an invite back
-- ------------------------------------------------------------
-- How an allowlisted email was admitted. Written once, by redeem_invite, when the row is created.
-- NULL for every row that predates this migration (personal, campaign and roll admissions all
-- wrote the same note, so the past cannot be told apart), for the owner's own rows, and for
-- approve_invite_request's 'invite request' rows. allowed_emails has no client access at all.
ALTER TABLE public.allowed_emails
    ADD COLUMN IF NOT EXISTS via TEXT CHECK (via IN ('personal', 'campaign', 'roll'));

-- Whether an invitee's first photo refilled their inviter's invite. Every row that exists when the
-- column is added was written under the old rule, so it defaults to TRUE; the trigger below
-- writes it explicitly from now on. The row itself stays for every admission: it is the
-- exactly-once marker the trigger relies on, and it carries the attribution of who brought whom.
ALTER TABLE public.invite_earnbacks
    ADD COLUMN IF NOT EXISTS earns_invite BOOLEAN NOT NULL DEFAULT TRUE;

-- Repo parity only: production has had this column since 2026-08-29_invite_earnback_reset.sql,
-- which was never folded into schema.sql. A no-op wherever it already exists.
ALTER TABLE public.invite_earnbacks
    ADD COLUMN IF NOT EXISTS reversed BOOLEAN NOT NULL DEFAULT FALSE;

-- Same signature and return type as the 2026-09-11 definition. The only changes: each path writes
-- `via` alongside the note it always wrote. The rate keys, quota, precedence (personal, then
-- campaign, then roll) and every return value are unchanged. ON CONFLICT DO NOTHING keeps an
-- already-allowlisted email's original `via`, as it keeps its original note.
CREATE OR REPLACE FUNCTION public.redeem_invite(p_code TEXT, p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email      TEXT := LOWER(TRIM(p_email));
    v_code       TEXT := UPPER(TRIM(p_code));
    v_inviter    UUID;
    v_remaining  INT;
    v_did_insert BOOLEAN;
    v_campaign   public.invite_campaigns%ROWTYPE;
    v_roll_owner UUID;
BEGIN
    PERFORM public.bump_invite_rate('global', 300);
    PERFORM public.bump_invite_rate('redeem:email:' || v_email, 10);
    SELECT id, invite_uses_remaining INTO v_inviter, v_remaining
    FROM public.users
    WHERE invite_code = v_code
    FOR UPDATE;
    IF v_inviter IS NULL THEN
        SELECT * INTO v_campaign
        FROM public.invite_campaigns c
        WHERE c.code = v_code
          AND NOW() >= c.valid_from AND NOW() < c.valid_until
          AND (c.max_uses IS NULL OR c.uses < c.max_uses)
        FOR UPDATE;
        IF v_campaign.code IS NOT NULL THEN
            v_did_insert := FALSE;
            INSERT INTO public.allowed_emails (email, note, via)
            VALUES (v_email, 'invited_by:' || v_campaign.inviter_id::text, 'campaign')
            ON CONFLICT (email) DO NOTHING
            RETURNING TRUE INTO v_did_insert;
            IF v_did_insert IS TRUE THEN
                UPDATE public.invite_campaigns SET uses = uses + 1 WHERE code = v_campaign.code;
            END IF;
            RETURN TRUE;
        END IF;
        -- A roll code: the creator vouches for whoever holds it, for as long as the roll is open.
        SELECT r.created_by INTO v_roll_owner
        FROM public.rolls r
        WHERE r.invite_code = v_code
          AND NOT public.is_roll_developed(r.id)
        LIMIT 1;
        IF v_roll_owner IS NULL THEN
            RETURN FALSE;
        END IF;
        INSERT INTO public.allowed_emails (email, note, via)
        VALUES (v_email, 'invited_by:' || v_roll_owner::text, 'roll')
        ON CONFLICT (email) DO NOTHING;
        RETURN TRUE;
    END IF;
    IF v_remaining IS NOT NULL AND v_remaining <= 0 THEN
        IF EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email) THEN
            RETURN TRUE;
        ELSE
            RETURN FALSE;
        END IF;
    END IF;
    v_did_insert := FALSE;
    INSERT INTO public.allowed_emails (email, note, via)
    VALUES (v_email, 'invited_by:' || v_inviter::text, 'personal')
    ON CONFLICT (email) DO NOTHING
    RETURNING TRUE INTO v_did_insert;
    IF v_did_insert IS TRUE AND v_remaining IS NOT NULL THEN
        UPDATE public.users SET invite_uses_remaining = invite_uses_remaining - 1 WHERE id = v_inviter;
    END IF;
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.redeem_invite(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.redeem_invite(TEXT, TEXT) TO anon, authenticated;

-- Same signature (a trigger function) as the 2026-08-29 definition. What changed: the ledger row
-- is still written for every invited admission (the exactly-once marker, and the record of who
-- brought whom), but only a personal-code admission refills an invite and leaves the row unsent
-- for send-social-push's "Your invite came back" push. A campaign or roll admission is written
-- with earns_invite = FALSE and push_sent = TRUE, so it refills nothing and no push reads it. An
-- admission with no recorded `via` (everything before this migration, and anything allowlisted
-- by hand with an invited_by note) keeps the rule it was admitted under and earns as before.
CREATE OR REPLACE FUNCTION public.credit_invite_earnback()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_note     TEXT;
    v_via      TEXT;
    v_inviter  UUID;
    v_earns    BOOLEAN;
    v_credited UUID;
BEGIN
    -- FAST PATH 1: already decided. Single PRIMARY KEY probe.
    IF EXISTS (SELECT 1 FROM public.invite_earnbacks WHERE invitee_id = NEW.user_id) THEN
        RETURN NEW;
    END IF;

    -- FAST PATH 2: was this photo's owner admitted via an invite code, whose, and how? Two
    -- PRIMARY KEY lookups (users.id, then allowed_emails.email).
    SELECT ae.note, ae.via INTO v_note, v_via
    FROM public.users u
    LEFT JOIN public.allowed_emails ae ON ae.email = lower(u.email)
    WHERE u.id = NEW.user_id;

    -- No allowed_emails row at all (admitted some other way), or a note that doesn't match the
    -- exact 'invited_by:<uuid>' shape redeem_invite() writes. Both are silent no-ops.
    IF v_note IS NULL OR v_note !~ '^invited_by:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
        RETURN NEW;
    END IF;

    v_inviter := substring(v_note FROM 12)::UUID; -- strip the 11-char 'invited_by:' prefix
    v_earns := v_via IS NULL OR v_via = 'personal';

    -- The ledger insert IS the exactly-once guard: whichever concurrent photo insert for this
    -- invitee wins the PRIMARY KEY conflict is the only one that gets a non-NULL v_credited back.
    INSERT INTO public.invite_earnbacks (invitee_id, inviter_id, earns_invite, push_sent)
    VALUES (NEW.user_id, v_inviter, v_earns, NOT v_earns)
    ON CONFLICT (invitee_id) DO NOTHING
    RETURNING inviter_id INTO v_credited;

    IF v_credited IS NULL OR NOT v_earns THEN
        RETURN NEW;
    END IF;

    -- WHERE id = v_credited silently matches zero rows if the inviter's account was since
    -- deleted. AND invite_uses_remaining IS NOT NULL keeps NULL ("unlimited") from ever becoming
    -- finite by way of an increment.
    UPDATE public.users
    SET invite_uses_remaining = invite_uses_remaining + 1
    WHERE id = v_credited
      AND invite_uses_remaining IS NOT NULL;

    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    -- Fires on every photo insert, forever. Must never be the reason a photo upload fails.
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.credit_invite_earnback() FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------
-- B-11 (server half): the caller's own inviter
-- ------------------------------------------------------------
-- Who let the signed-in caller in, and how: the user id in their own allowlist row's
-- 'invited_by:<uuid>' note (the same note every admission path writes: personal, campaign or roll
-- code), and that row's `via` ('personal', 'campaign', 'roll'; NULL for anyone admitted before
-- via was recorded). The email comes from auth.users for auth.uid(), never from a parameter, so
-- nobody can ask about anyone else. No row when there is no session, no allowlist row, a note of
-- any other shape (the owner, an approved invite request), or an inviter whose account no longer
-- exists. Replaces the inviter_id the app reads from invite_preview before sign-in; see the
-- comment above invite_preview.
CREATE OR REPLACE FUNCTION public.get_own_inviter()
RETURNS TABLE(inviter_id uuid, via text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT u.id, ae.via
    FROM auth.users au
    JOIN public.allowed_emails ae ON ae.email = lower(au.email)
    JOIN public.users u
      ON ae.note ~ '^invited_by:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
     AND u.id = substring(ae.note FROM 12)::uuid
    WHERE au.id = auth.uid()
      AND u.id <> au.id
    LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.get_own_inviter() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_own_inviter() TO authenticated;

-- ------------------------------------------------------------
-- B-10: push-poll indexes
-- ------------------------------------------------------------
-- send-develop-push reads push_sent = false AND roll_id IS NOT NULL AND develops_at <= now().
-- Personal photos never match and are never marked, so the old partial held nearly every
-- personal photo ever taken. Built before the old one is dropped, so the poll is never without
-- an index. Dropping an index removes no data.
CREATE INDEX IF NOT EXISTS photos_unpushed_roll_develop_idx
    ON public.photos (develops_at) WHERE push_sent = FALSE AND roll_id IS NOT NULL;
DROP INDEX IF EXISTS public.photos_unpushed_develop_idx;

-- send-social-push's new-posts poll (push_sent = false), the sibling of post_tags_unpushed_idx.
CREATE INDEX IF NOT EXISTS posts_unpushed_idx
    ON public.posts (push_sent) WHERE push_sent = FALSE;

-- ------------------------------------------------------------
-- B-12: the invite gate trigger function is not callable
-- ------------------------------------------------------------
REVOKE ALL ON FUNCTION public.gate_new_auth_user() FROM PUBLIC, anon, authenticated;

-- Verify (owner, read-only):
--   select has_function_privilege('anon', 'public.gate_new_auth_user()', 'EXECUTE');      -- false
--   select indexname from pg_indexes where indexname in
--     ('photos_unpushed_roll_develop_idx', 'photos_unpushed_develop_idx', 'posts_unpushed_idx');
--   select via, count(*) from public.allowed_emails group by 1;                           -- NULLs only, until the next admission
--   select earns_invite, count(*) from public.invite_earnbacks group by 1;                -- all true, until the next non-personal first photo

-- Folded in from supabase/migrations/2026-10-01_user_reports_detail.sql (pending).
--
-- `list_user_reports` returned the latest reason and a count, so the dashboard could not say who
-- reported someone. It now returns, per reported account: every open report with its reporter,
-- reason and time, and whether that reporter follows or has blocked the account; and a few facts
-- about the account itself (display name, member number, join date, posts, how many people have
-- blocked it, whether it is hidden from discovery). The shape changes, so the old function is
-- dropped first. Owner-only as before, and `is_owner() IS NOT TRUE` so a NULL answer refuses,
-- the same guard `list_photo_reports` uses. The dashboard falls back to the old fields until
-- this is applied.

DROP FUNCTION IF EXISTS public.list_user_reports();

CREATE FUNCTION public.list_user_reports()
 RETURNS TABLE(report_id uuid, reported_id uuid, reported_username text, reason text,
               report_count bigint, created_at timestamp with time zone,
               reported_display_name text, reported_number integer,
               reported_joined_at timestamp with time zone, reported_posts bigint,
               reported_blocked_by bigint, reported_hidden boolean, reporters jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    IF public.is_owner() IS NOT TRUE THEN
        RETURN;
    END IF;

    RETURN QUERY
    WITH counts AS (
        SELECT ur.reported_id,
               COUNT(DISTINCT ur.reporter_id) AS report_count,
               MIN(ur.created_at)             AS first_reported_at
        FROM public.user_reports ur
        WHERE NOT ur.handled
        GROUP BY ur.reported_id
    ),
    latest AS (
        SELECT DISTINCT ON (ur.reported_id) ur.id, ur.reported_id, ur.reason
        FROM public.user_reports ur
        WHERE NOT ur.handled
        ORDER BY ur.reported_id, ur.created_at DESC
    ),
    who AS (
        SELECT ur.reported_id,
               jsonb_agg(jsonb_build_object(
                   'username',     ru.username,
                   'display_name', ru.display_name,
                   'reason',       ur.reason,
                   'created_at',   ur.created_at,
                   'follows',      EXISTS (SELECT 1 FROM public.follows f
                                           WHERE f.follower_id = ur.reporter_id
                                             AND f.following_id = ur.reported_id),
                   'blocked',      EXISTS (SELECT 1 FROM public.blocks b
                                           WHERE b.blocker_id = ur.reporter_id
                                             AND b.blocked_id = ur.reported_id)
               ) ORDER BY ur.created_at ASC) AS reporters
        FROM public.user_reports ur
        LEFT JOIN public.users ru ON ru.id = ur.reporter_id
        WHERE NOT ur.handled
        GROUP BY ur.reported_id
    )
    SELECT latest.id,
           latest.reported_id,
           u.username,
           latest.reason,
           counts.report_count,
           counts.first_reported_at,
           u.display_name,
           u.signup_ordinal,
           u.created_at,
           (SELECT COUNT(*) FROM public.posts po WHERE po.user_id = u.id),
           (SELECT COUNT(*) FROM public.blocks b WHERE b.blocked_id = u.id),
           u.hidden_from_discovery,
           who.reporters
    FROM latest
    JOIN counts         ON counts.reported_id = latest.reported_id
    JOIN who            ON who.reported_id = latest.reported_id
    JOIN public.users u ON u.id = latest.reported_id
    ORDER BY counts.first_reported_at ASC;
END;
$function$;

REVOKE ALL ON FUNCTION public.list_user_reports() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_user_reports() TO authenticated;

-- Check: as the owner in the dashboard, or here (returns rows only for the owner's session):
--   select reported_username, report_count, reporters from public.list_user_reports();

-- Folded in from supabase/migrations/2026-10-01_admin_dashboard_batch.sql (pending).
--
-- Five owner-only RPCs for the dashboard, all SECURITY DEFINER with search_path pinned, all gated
-- inside their own bodies by `is_owner() IS NOT TRUE` (a NULL answer refuses, the guard
-- list_photo_reports uses), EXECUTE revoked from PUBLIC and anon and granted to authenticated.
-- Nothing here adds a table, a column, a policy or a grant on a table. Rerunnable as a whole.
--
--   1. admin_where()                       where people are, by the phone's IANA time zone
--                                          (client_versions.timezone, 2026-09-29_client_timezone.sql).
--   2. admin_set_user_hidden(uuid, bool)   the first server path that writes
--                                          users.hidden_from_discovery; until now it was set by hand
--                                          in the SQL editor. Refuses the owner and the review login.
--   3. admin_user_recent_posts(uuid, int)  one account's newest posts with their storage paths.
--   4. admin_overview()                    two open review findings fixed (docs/reviews/OPEN.md,
--                                          raised 2026-09-01), return shape unchanged.
--   5. admin_push_health(int)              pushes per New York day per kind, from the ledgers the
--                                          push functions already write. No edge function changes.

-- ---------------------------------------------------------------------------------------------
-- 1. Where people are. One row per distinct client_versions.timezone (NULL is its own row: a
--    build older than the stamp, or a value report_client_version refused). Excludes the owner
--    and the review login (username applereview, or a hidden account named applereview plus
--    digits), so the panel counts people.
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_where()
 RETURNS TABLE(timezone text, people bigint, seen_this_week bigint)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    IF public.is_owner() IS NOT TRUE THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT cv.timezone,
           count(*)::bigint,
           (count(*) FILTER (WHERE cv.updated_at > now() - interval '7 days'))::bigint
    FROM public.client_versions cv
    WHERE cv.user_id IS DISTINCT FROM public.owner_user_id()
      AND NOT EXISTS (
          SELECT 1 FROM public.users u
          WHERE u.id = cv.user_id
            AND (lower(u.username) = 'applereview'
                 OR (u.hidden_from_discovery AND lower(u.username) ~ '^applereview[0-9]*$')))
    GROUP BY cv.timezone
    ORDER BY 2 DESC, 1 ASC NULLS LAST;
END;
$function$;
REVOKE ALL ON FUNCTION public.admin_where() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_where() TO authenticated;

-- ---------------------------------------------------------------------------------------------
-- 2. Hide or show an account in suggestions. hidden_from_discovery is a suggestion filter, not a
--    privacy boundary: the app drops these accounts from every Find friends section, and they
--    neither earn Founding 100 nor take a seat in its count. Profiles, posts, search, follows and
--    rolls are untouched. Returns true when the account exists and now holds p_hidden (setting
--    the value it already had counts, Postgres reports the row as updated); false for anyone but
--    the owner, for a NULL argument, for an unknown id, for the owner's own account, and for the
--    review login (which must stay hidden).
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_set_user_hidden(p_user_id uuid, p_hidden boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    IF public.is_owner() IS NOT TRUE THEN
        RETURN false;
    END IF;
    IF p_user_id IS NULL OR p_hidden IS NULL OR p_user_id = public.owner_user_id() THEN
        RETURN false;
    END IF;
    IF EXISTS (
        SELECT 1 FROM public.users u
        WHERE u.id = p_user_id
          AND (lower(u.username) = 'applereview'
               OR (u.hidden_from_discovery AND lower(u.username) ~ '^applereview[0-9]*$'))
    ) THEN
        RETURN false;
    END IF;

    UPDATE public.users SET hidden_from_discovery = p_hidden WHERE id = p_user_id;
    RETURN FOUND;
END;
$function$;
REVOKE ALL ON FUNCTION public.admin_set_user_hidden(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_user_hidden(uuid, boolean) TO authenticated;

-- ---------------------------------------------------------------------------------------------
-- 3. One account's newest posts, newest first, p_limit capped to 0..30 (NULL reads as 9). Hidden
--    and covered posts included: this is the owner's review view. Paths are the photo's, as in
--    list_photo_reports; posts carry the same three paths denormalized and kept in step.
--    hidden is true when either the post or its photo is hidden (set_photo_hidden sets both).
--    Served by posts_user_created_idx (user_id, created_at DESC).
--
--    Signing: the owner can sign these paths through "photos: readable when shared to a post"
--    (any post the owner follows the author of, is tagged in, or has in the Spotlight queue, not
--    hidden, not blocked either way), through "photos: owner reads reported" (a photo with an open
--    report), or the owner's own folder. A hidden post with no open report, or a post by someone
--    the owner neither follows nor is tagged by, comes back with paths that will not sign.
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_user_recent_posts(p_user_id uuid, p_limit integer DEFAULT 9)
 RETURNS TABLE(post_id uuid, photo_id uuid, created_at timestamp with time zone, caption text,
               thumb_path text, feed_path text, storage_path text, hidden boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    IF public.is_owner() IS NOT TRUE THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT po.id,
           po.photo_id,
           po.created_at,
           po.caption,
           ph.thumb_path,
           ph.feed_path,
           ph.storage_path,
           (po.hidden OR ph.hidden)
    FROM public.posts po
    JOIN public.photos ph ON ph.id = po.photo_id
    WHERE po.user_id = p_user_id
    ORDER BY po.created_at DESC NULLS LAST, po.id DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 9), 0), 30);
END;
$function$;
REVOKE ALL ON FUNCTION public.admin_user_recent_posts(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_user_recent_posts(uuid, integer) TO authenticated;

-- ---------------------------------------------------------------------------------------------
-- 4. admin_overview, two fixes, same jsonb keys (production's definition read back 2026-10-01,
--    identical to schema.sql's, with only these two changes):
--
--    a. attention.never_asked_notifications now counts exactly what admin_reach()'s never_asked
--       counts: every account (auth.users) with neither a notifications_authorized nor a
--       notifications_denied event. It used to also require no device_tokens row, and to count
--       public.users, so the two panels showed different numbers for the same question.
--    b. week.reveals compared an 8-day "now" (day >= today - 7, today included) against a 7-day
--       "prev". Both windows are now 7 UTC days: now = today and the 6 days before it, prev = the
--       7 days before that. usage_events.day is a UTC date, so "today" is read in UTC explicitly.
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_overview()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH gate AS (SELECT public.is_owner() AS ok),
  w AS (
    SELECT now() AS t_now,
           now() - interval '7 days'  AS t0,
           now() - interval '14 days' AS t1,
           ((now() AT TIME ZONE 'utc')::date - 6)  AS d0,
           ((now() AT TIME ZONE 'utc')::date - 13) AS d1
  )
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'generated_at', (SELECT t_now FROM w),

    'totals', jsonb_build_object(
      'users',     (SELECT count(*) FROM public.users),
      'ever_shot', (SELECT count(DISTINCT user_id) FROM public.photos),
      'photos',    (SELECT count(*) FROM public.photos),
      'rolls',     (SELECT count(*) FROM public.rolls)
    ),

    'week', jsonb_build_object(
      'new_users', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.users, w WHERE created_at >= t0),
        'prev', (SELECT count(*) FROM public.users, w WHERE created_at >= t1 AND created_at < t0)),
      'active_shooters', jsonb_build_object(
        'now',  (SELECT count(DISTINCT user_id) FROM public.photos, w WHERE taken_at >= t0),
        'prev', (SELECT count(DISTINCT user_id) FROM public.photos, w WHERE taken_at >= t1 AND taken_at < t0)),
      'shots', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.photos, w WHERE taken_at >= t0),
        'prev', (SELECT count(*) FROM public.photos, w WHERE taken_at >= t1 AND taken_at < t0)),
      'posts', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.posts, w WHERE created_at >= t0),
        'prev', (SELECT count(*) FROM public.posts, w WHERE created_at >= t1 AND created_at < t0)),
      'reveals', jsonb_build_object(
        'now',  (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events, w
                  WHERE event = 'reveal_watched' AND day >= d0),
        'prev', (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events, w
                  WHERE event = 'reveal_watched' AND day >= d1 AND day < d0)),
      'invites_redeemed', jsonb_build_object(
        'now',  (SELECT count(*) FROM public.allowed_emails, w
                  WHERE note LIKE 'invited_by:%' AND added_at >= t0),
        'prev', (SELECT count(*) FROM public.allowed_emails, w
                  WHERE note LIKE 'invited_by:%' AND added_at >= t1 AND added_at < t0))
    ),

    -- Which surface an invite share came from. All-time volume, since the
    -- question is "does the reveal placement get used at all", not this week only.
    'invite_sources', jsonb_build_object(
      'profile', (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events WHERE event = 'invite_shared_profile'),
      'feed',    (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events WHERE event = 'invite_shared_feed'),
      'reveal',  (SELECT coalesce(sum(occurrences), 0) FROM public.usage_events WHERE event = 'invite_shared_reveal')
    ),

    -- New users per day, oldest first, last 14 days. A trend strip for the panel.
    'signups_daily', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
               'day', to_char(dd, 'MM-DD'),
               'n',   (SELECT count(*) FROM public.users u
                        WHERE u.created_at >= dd AND u.created_at < dd + interval '1 day'))
             ORDER BY dd), '[]'::jsonb)
      FROM generate_series((current_date - 13)::timestamptz, current_date::timestamptz, interval '1 day') dd
    ),

    'attention', jsonb_build_object(
      -- admin_reach()'s never_asked, exactly: everyone the prompt never reached.
      'never_asked_notifications', (
        SELECT count(*) FROM auth.users u
        WHERE NOT EXISTS (SELECT 1 FROM public.activation_events a
                          WHERE a.user_id = u.id AND a.event = 'notifications_authorized')
          AND NOT EXISTS (SELECT 1 FROM public.activation_events a
                          WHERE a.user_id = u.id AND a.event = 'notifications_denied')),
      'invite_senders_ever', (
        SELECT count(DISTINCT substring(note FROM 12))
        FROM public.allowed_emails WHERE note LIKE 'invited_by:%'),
      'days_since_last_roll', (
        SELECT floor(extract(epoch FROM now() - max(created_at)) / 86400)::int
        FROM public.rolls)
    )
  ) ELSE NULL END;
$function$;
REVOKE ALL ON FUNCTION public.admin_overview() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_overview() TO authenticated;

-- ---------------------------------------------------------------------------------------------
-- 5. Push health: per New York day, per kind, for the last p_days days (1..90, NULL reads as
--    14), oldest first. Sparse: a day and kind with nothing recorded has no row. Built only from
--    what the push functions already write:
--
--      social    push_deliveries, every kind but develop (comment, comment_like, post_reaction,
--                photo_comment, photo_reaction, tag, follow, followup, earnback,
--                spotlight_chosen), written by send-social-push. One row per (kind, source,
--                recipient), stamped at its latest attempt. sent = delivered rows, failed = rows
--                not delivered (every device refused, retried up to three runs). A recipient with
--                no device at all is written as delivered, so sent counts "settled", not "landed
--                on a phone".
--      develop   push_deliveries kind develop, written by send-develop-push. Same semantics.
--      digest    digest_state.last_sent_at, written by send-daily-digest. ONE row per person,
--                overwritten on every digest, so only each person's latest digest survives:
--                earlier days undercount. Written even when APNs refused every device, so
--                failed is NULL (not recorded).
--      one_shot  one_shot_push, written by send-one-shot-push. A claim is made before sending
--                and sent_at is set only when a device accepted. sent = rows with sent_at, by
--                that day; failed = claims never sent, by their claim day.
--
--    Not recorded anywhere with a time, so absent here: "reacted to a photo you're in" (sent with
--    no ledger key), the owner's own report and ops alert pushes (push_sent booleans only), and
--    notify-owner.
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_push_health(p_days integer DEFAULT 14)
 RETURNS TABLE(day date, kind text, sent bigint, failed bigint)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_first date := (now() AT TIME ZONE 'America/New_York')::date
                    - (LEAST(GREATEST(COALESCE(p_days, 14), 1), 90) - 1);
    v_from  timestamptz := v_first::timestamp AT TIME ZONE 'America/New_York';
BEGIN
    IF public.is_owner() IS NOT TRUE THEN
        RETURN;
    END IF;

    RETURN QUERY
    WITH ledger AS (
        SELECT (pd.updated_at AT TIME ZONE 'America/New_York')::date AS d,
               CASE WHEN pd.kind = 'develop' THEN 'develop' ELSE 'social' END AS k,
               count(*) FILTER (WHERE pd.delivered)     AS s,
               count(*) FILTER (WHERE NOT pd.delivered) AS f
        FROM public.push_deliveries pd
        WHERE pd.updated_at >= v_from
        GROUP BY 1, 2
        UNION ALL
        SELECT (ds.last_sent_at AT TIME ZONE 'America/New_York')::date,
               'digest',
               count(*),
               NULL::bigint
        FROM public.digest_state ds
        WHERE ds.last_sent_at >= v_from
        GROUP BY 1
        UNION ALL
        SELECT (COALESCE(o.sent_at, o.claimed_at) AT TIME ZONE 'America/New_York')::date,
               'one_shot',
               count(o.sent_at),
               count(*) FILTER (WHERE o.sent_at IS NULL)
        FROM public.one_shot_push o
        WHERE COALESCE(o.sent_at, o.claimed_at) >= v_from
        GROUP BY 1
    )
    SELECT l.d, l.k, l.s, l.f
    FROM ledger l
    ORDER BY l.d ASC, l.k ASC;
END;
$function$;
REVOKE ALL ON FUNCTION public.admin_push_health(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_push_health(integer) TO authenticated;

-- Check, as the owner in the dashboard (each returns nothing, false or NULL for anyone else):
--   select * from public.admin_where();
--   select * from public.admin_user_recent_posts('<user id>', 9);
--   select admin_overview() -> 'attention' -> 'never_asked_notifications',
--          admin_overview() -> 'attention' -> 'never_asked_notifications' = admin_reach() -> 'never_asked';  -- true
--   select * from public.admin_push_health(14);

-- ---------------------------------------------------------------------------------------------
-- 6. Founding 100 counts member numbers only (2026-10-01). `_ratchet_badges` skipped accounts
--    hidden from discovery, which kept the App Review login out of the hundred. That login has
--    had no number since 2026-09-29, and the dashboard can now hide a real person from
--    suggestions (`admin_set_user_hidden`), which must not move anyone's Founding rank. Same
--    signature; the body is production's as of 2026-10-01 with only the founding_100 test
--    changed. Identical results today: the only hidden account has no number.
CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id
      -- 2026-10-01: a seat is a member NUMBER, nothing else. Until today an account hidden from
      -- discovery took no seat, which was how the App Review login was kept out; since
      -- 2026-09-29 that login has no number at all, so the hidden test is gone. Hiding a real
      -- person from suggestions (the dashboard can now) must not move anyone's Founding rank.
      -- 2026-09-29: an account with no number (the review login, which no longer takes one)
      -- never earns it. Without this line a NULL ordinal counts nobody ahead of it, so the
      -- rank test below would read 0 and pass.
      AND u.signup_ordinal IS NOT NULL
      AND (SELECT count(*) FROM public.users x
           WHERE x.signup_ordinal IS NOT NULL AND x.signup_ordinal <= u.signup_ordinal) <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) ,
    -- see five_more_badges.sql's header for the full reasoning.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. See five_more_badges.sql's own comment for the full
    -- >= vs = reasoning and the shared-earned_at behaviour.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row -- NEW. See PART 1's matching block for the full comment.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house -- NEW. Identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron -- NEW. Identical lineage join to brought_someone above, rn = 5
    -- over this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls you shot into before they developed.
    -- REWRITTEN (2026-08-18_cover_to_cover_ten_rolls.sql). It used to mean
    -- "every developed roll you were ever a member of contains a photo of
    -- yours", which had the floor at ONE roll and turned out to be trivial:
    -- of its first five holders, three earned it by joining a single roll
    -- and shooting into it. It was also unearnable forever after one miss,
    -- because the missed roll counts against you permanently -- easy for a
    -- brand-new account and impossible for an engaged one, which is exactly
    -- backwards. Cumulative counting fixes both: it always progresses, one
    -- skipped roll never poisons it, and ten is real work.
    -- Same rank-the-nth shape as every other threshold badge here, so a
    -- later eleventh roll can never displace the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one -- NEW. See PART 1's matching block for what "developed but
    -- never shared" means here and why develops_at (not is_developed) is
    -- the condition.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular -- NEW. Seven distinct app_open days. Not retroactive; see
    -- this file's header.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting.
    -- Was pure tenure: "now() >= created_at + 1 year", nothing else. That made
    -- it the only badge in the catalogue reachable by doing nothing, which is
    -- survivable at silver and wrong at gold -- and 14 of 48 accounts have never
    -- shot a single frame, so the first cohort to reach a passive gold badge
    -- would have been mostly dormant accounts collecting a medal for existing.
    --
    -- Now it needs a frame taken ON OR AFTER the first anniversary. Monotonic
    -- like everything else here: once true it stays true, and it is never
    -- blocked -- miss your anniversary week and any later frame still earns it,
    -- unlike a "shot during month twelve" window which would shut forever.
    -- earned_at is that qualifying frame, the honest instant both halves became
    -- true, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door -- NEW. Same lineage join as patron/brought_someone, rn = 10.
    -- Ten is chosen off real numbers, not a round figure: the top inviter in
    -- production has 24 joined invitees and the next has 9, so ten is held by
    -- exactly one account today with a second one invite away. Twenty would
    -- have sat empty for years.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in -- NEW. Reacted to SOMEBODY ELSE'S photo. The mirror of
    -- well_met, which fires when someone reacts to yours: one rewards being
    -- seen, this one rewards looking.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame -- NEW. Somebody tagged you in a photo. Nothing you can do to
    -- cause it, which is the point: it marks being part of someone's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter -- NEW. You tagged someone else in one of your own posts.
    -- Self-tags excluded, or this would fire for anyone who tapped their own
    -- face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it -- NEW. Wrote a caption. Reads posts.caption, NOT photos.caption:
    -- both columns exist, but a caption is typed when a frame is posted, so
    -- photos.caption holds 0 rows in production against posts.caption's 47.
    -- Written against photos first, which made the badge unearnable by anyone
    -- -- caught because the backfill granted it to nobody at all.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames -- NEW. The tenth frame ever shot, ranked so earned_at pins to
    -- that frame and a later eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN people follow you.
    -- Shipped as "somebody followed you", which the backfill granted to all 48
    -- accounts: every account HAS a follower by construction, because
    -- 2026-08-14_auto_follow_owner_backfill.sql wires one up at signup. A badge
    -- every account holds on arrival is a side effect wearing a pill, and it
    -- dilutes the bronze rung it sits on.
    -- Five was tried first and was still too generous, landing on 35 of 48.
    -- Measured across candidate thresholds -- 5:35, 8:24, 10:22, 12:20, 15:14 --
    -- ten is where the curve flattens, and the last round number before the
    -- badge starts excluding people who genuinely have an audience.
    -- Ranked rather than counted so earned_at pins to the tenth follow and an
    -- eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked_follows AS (
        SELECT f.created_at,
               ROW_NUMBER() OVER (ORDER BY f.created_at ASC, f.follower_id ASC) AS rn
        FROM public.follows f
        WHERE f.following_id = p_user_id
    )
    SELECT p_user_id, 'good_company', created_at
    FROM ranked_follows
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotlight (2026-09-25): a frame of theirs chosen and published in Spotlight. earned_at is
    -- the week's publish time. A frame taken out after publish still counts (the badge stays);
    -- one removed before publish never went out, so it does not. publish_spotlight_week runs
    -- this for each chosen person inside its own transaction.
    -- Hardening (2026-09-25): a hidden photo or a covered post never earns it, the same rule
    -- publish_spotlight_week counts by.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotlight', MIN(w.published_at)
    FROM public.spotlight_entries e
    JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = p_user_id
      AND e.chosen_at IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (e.removed_at IS NULL OR e.removed_at >= w.published_at)
      AND NOT po.hidden
      AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
      AND NOT public.post_is_covered(po.user_id, po.created_at)
    HAVING MIN(w.published_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- recruiter (2026-09-29): three people who joined through this user, however they came in
    -- (the same 'invited_by:<uuid>' lineage as brought_someone, patron and open_door: a personal,
    -- campaign or roll code), are still shooting a month in: the account is at least 30 days old
    -- and took a frame on or after its 30th day. earned_at is the frame that made the third one
    -- count, ranked so a fourth can never move it and a later quiet spell can never take it away.
    -- Index path: allowed_emails_note_idx, users_email_lower_idx, then the photos (user_id,
    -- taken_at) index for the first late frame.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH qualifying AS (
        SELECT u.id AS invitee_id, late.taken_at AS qualified_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        CROSS JOIN LATERAL (
            SELECT p.taken_at
            FROM public.photos p
            WHERE p.user_id = u.id
              AND p.taken_at >= u.created_at + INTERVAL '30 days'
            ORDER BY p.taken_at ASC
            LIMIT 1
        ) late
        WHERE ae.note = 'invited_by:' || p_user_id::text
          AND u.id <> p_user_id
          AND u.created_at <= now() - INTERVAL '30 days'
    ), ranked AS (
        SELECT qualified_at,
               ROW_NUMBER() OVER (ORDER BY qualified_at ASC, invitee_id ASC) AS rn
        FROM qualifying
    )
    SELECT p_user_id, 'recruiter', qualified_at
    FROM ranked
    WHERE rn = 3
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST.
    -- Was ten, which the catalogue outgrew: adding seven badges in one day took
    -- its holders from 3 to 9 without anyone doing anything, because a fixed
    -- count gets easier every time the catalogue grows. Twenty is 80% of the 25
    -- a normal account can actually obtain (the other four are hand-granted or
    -- the closed founding window), so it reads as "you have nearly everything"
    -- rather than "you have a third of it".
    -- Still must run after every predicate above in this same pass: it is the
    -- only one that reads the ledger it writes to. WHERE badge_id NOT IN
    -- ('full_set', ...) is the explicit cannot-count-itself guarantee, and keeps the
    -- editorial spotlight badge and the owner-awarded feedback and bug_catcher (2026-09-29)
    -- out of a count meant to be reached by effort.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id
          AND eb.badge_id NOT IN ('full_set', 'spotlight', 'feedback', 'bug_catcher')
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$function$;

-- Folded in from supabase/migrations/2026-10-06_spotlight_develop_week.sql (NOT YET APPLIED to production).
-- Spotlight: a frame can also go up in the week it developed (2026-10-06, nightly review
-- findings in docs/reviews/OPEN.md, both raised 2026-09-27). NOT YET APPLIED to production.
--
-- 1. The rule. put_up_for_spotlight (2026-09-26_spotlight_shot_this_week.sql) needs the post
--    made this week AND the photo shot this week. A roll frame shot Sunday night whose roll
--    develops after Monday 04:00 New York could not go up in the week it was shot (it was not
--    developed yet, so it could not be posted) and was refused in the next (shot last week), so
--    it could never go up at all. The same for a personal frame shot just before the boundary.
--    A frame now fits a week when it was SHOT that week, or DEVELOPED that week no more than
--    eight days after it was shot:
--
--        taken_at IS NOT NULL AND (
--            spotlight_week_key(taken_at) = week
--         OR (develops_at IS NOT NULL
--             AND spotlight_week_key(develops_at) = week
--             AND develops_at <= taken_at + 8 days))
--
--    Why that does not open the door to old frames: photos.develops_at is not client-writable
--    after insert (UPDATE on photos is column-scoped and leaves it out); a roll frame's is pinned
--    to rolls.reveal_at at insert by pin_roll_photo_develops_at and moved only by
--    set_roll_reveal_at, which bounds a reveal to seven days after the roll was made and refuses
--    once it has developed; a personal frame's is its capture plus the phone's short delay. Every
--    honest frame develops within seven days of being shot, so the eight-day bound (a day of
--    slack for a phone clock) admits all of them and nothing dug out of an older week: a frame
--    can be up in at most two consecutive weeks' windows, the one it was shot in and the one it
--    developed in. The rule lives in one helper, _spotlight_frame_fits_week, which the put-up
--    and the owner's queue both read, so the two cannot drift. The refusal is still
--    'not_this_week'. The app mirrors it (Flim/Models/Spotlight.swift); until the app does, the
--    app keeps hiding the item for such frames, which is the old behaviour, never a wrong offer.
--
-- 2. The queue. An entry put up before the 2026-09-26 rule existed, for a frame shot outside its
--    week, was choosable with nothing to tell it apart. list_spotlight_queue now returns the
--    frame's taken_at and develops_at and `outside_week`, TRUE when the frame does not fit its
--    entry's week by the rule above. A flag for the owner's judgement, like hidden_from_discovery;
--    choose_spotlight_entry does not refuse it. The return shape changes, so the old function is
--    dropped first. Owner-gated inside its body as before; EXECUTE stays revoked from anon.
--
-- Rerunnable as a whole. No table, column, policy or table grant changes.

-- ---------------------------------------------------------------------------------------------
-- 1. The rule, in one place.
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._spotlight_frame_fits_week(
    p_taken_at    TIMESTAMPTZ,
    p_develops_at TIMESTAMPTZ,
    p_week        DATE
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_taken_at IS NOT NULL AND p_week IS NOT NULL AND (
        public.spotlight_week_key(p_taken_at) = p_week
        OR (p_develops_at IS NOT NULL
            AND public.spotlight_week_key(p_develops_at) = p_week
            AND p_develops_at <= p_taken_at + INTERVAL '8 days')
    );
$$;
REVOKE ALL ON FUNCTION public._spotlight_frame_fits_week(TIMESTAMPTZ, TIMESTAMPTZ, DATE) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- 2. put_up_for_spotlight: the shot-this-week check reads the helper. Everything else is the
--    2026-09-26 definition unchanged. Same signature and return shape.
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.put_up_for_spotlight(p_post_id UUID)
RETURNS TABLE (
    week_key                 DATE,
    week_starts_at           TIMESTAMPTZ,
    week_closes_at           TIMESTAMPTZ,
    post_id                  UUID,
    put_up_at                TIMESTAMPTZ,
    replaced_post_id         UUID,
    replaced_post_created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_uid        UUID := auth.uid();
    v_week       DATE := public.spotlight_week_key(now());
    v_post       RECORD;
    v_old_post   UUID;
    v_old_at     TIMESTAMPTZ;
    v_put        TIMESTAMPTZ;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'not_signed_in' USING ERRCODE = 'P0001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('spotlight:' || v_uid::text, 0));

    SELECT po.id, po.photo_id, po.hidden, po.created_at INTO v_post
    FROM public.posts po
    WHERE po.id = p_post_id AND po.user_id = v_uid
    FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_post.photo_id AND ph.user_id = v_uid) THEN
        RAISE EXCEPTION 'not_photographer' USING ERRCODE = 'P0001';
    END IF;
    IF v_post.hidden OR EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = v_post.photo_id AND ph.hidden) THEN
        RAISE EXCEPTION 'hidden' USING ERRCODE = 'P0001';
    END IF;
    IF v_post.created_at IS NULL OR public.spotlight_week_key(v_post.created_at) <> v_week THEN
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;
    -- This week's frame: shot this week, or developed this week (a roll that revealed after
    -- Monday 04:00), never an older frame dug out of the Darkroom. See _spotlight_frame_fits_week.
    IF NOT EXISTS (SELECT 1 FROM public.photos ph
                   WHERE ph.id = v_post.photo_id
                     AND public._spotlight_frame_fits_week(ph.taken_at, ph.develops_at, v_week)) THEN
        RAISE EXCEPTION 'not_this_week' USING ERRCODE = 'P0001';
    END IF;
    IF public.post_is_covered(v_uid, v_post.created_at) THEN
        RAISE EXCEPTION 'covered' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = p_post_id) THEN
        RAISE EXCEPTION 'tagged' USING ERRCODE = 'P0001';
    END IF;

    SELECT e.post_id, po.created_at INTO v_old_post, v_old_at
    FROM public.spotlight_entries e
    LEFT JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = v_uid AND e.week_key = v_week;

    INSERT INTO public.spotlight_entries AS e (post_id, user_id, week_key, put_up_at)
    VALUES (p_post_id, v_uid, v_week, now())
    ON CONFLICT (user_id, week_key) DO UPDATE
        SET post_id   = EXCLUDED.post_id,
            put_up_at = CASE WHEN e.post_id = EXCLUDED.post_id THEN e.put_up_at ELSE EXCLUDED.put_up_at END
        WHERE e.chosen_at IS NULL AND e.removed_at IS NULL
    RETURNING e.put_up_at INTO v_put;
    IF v_put IS NULL THEN
        -- The row exists and is chosen or removed: only possible for a week that has closed.
        RAISE EXCEPTION 'week_closed' USING ERRCODE = 'P0001';
    END IF;

    RETURN QUERY SELECT
        v_week,
        public._spotlight_week_start(v_week),
        public._spotlight_week_start(v_week + 7),
        p_post_id,
        v_put,
        CASE WHEN v_old_post IS DISTINCT FROM p_post_id THEN v_old_post END,
        CASE WHEN v_old_post IS DISTINCT FROM p_post_id THEN v_old_at END;
END;
$$;
REVOKE ALL ON FUNCTION public.put_up_for_spotlight(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.put_up_for_spotlight(UUID) TO authenticated;

-- ---------------------------------------------------------------------------------------------
-- 3. The queue says when each frame was shot and developed, and flags one outside its week.
--    The 2026-09-25_spotlight_hardening.sql definition plus three trailing columns.
-- ---------------------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.list_spotlight_queue(DATE);
CREATE FUNCTION public.list_spotlight_queue(p_week_key DATE DEFAULT NULL)
RETURNS TABLE (
    week_key              DATE,
    published_at          TIMESTAMPTZ,
    week_starts_at        TIMESTAMPTZ,
    post_id               UUID,
    user_id               UUID,
    username              TEXT,
    caption               TEXT,
    thumb_path            TEXT,
    feed_path             TEXT,
    storage_path          TEXT,
    post_created_at       TIMESTAMPTZ,
    put_up_at             TIMESTAMPTZ,
    chosen_at             TIMESTAMPTZ,
    removed_at            TIMESTAMPTZ,
    hidden                BOOLEAN,
    covered               BOOLEAN,
    tagged                BOOLEAN,
    hidden_from_discovery BOOLEAN,
    blocked_with_owner    BOOLEAN,
    taken_at              TIMESTAMPTZ,
    develops_at           TIMESTAMPTZ,
    outside_week          BOOLEAN
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
BEGIN
    IF NOT public.is_owner() THEN
        RETURN;
    END IF;
    RETURN QUERY
    SELECT e.week_key,
           w.published_at,
           public._spotlight_week_start(e.week_key),
           e.post_id,
           e.user_id,
           u.username,
           po.caption,
           po.thumb_path,
           po.feed_path,
           po.storage_path,
           po.created_at,
           e.put_up_at,
           e.chosen_at,
           e.removed_at,
           (po.hidden OR COALESCE(ph.hidden, FALSE)),
           public.post_is_covered(po.user_id, po.created_at),
           EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = e.post_id),
           u.hidden_from_discovery,
           public.is_blocked_either_way(auth.uid(), e.user_id),
           ph.taken_at,
           ph.develops_at,
           NOT public._spotlight_frame_fits_week(ph.taken_at, ph.develops_at, e.week_key)
    FROM public.spotlight_entries e
    JOIN public.posts po ON po.id = e.post_id
    JOIN public.users u ON u.id = e.user_id
    LEFT JOIN public.photos ph ON ph.id = po.photo_id
    LEFT JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    WHERE CASE
            WHEN p_week_key IS NULL THEN public._spotlight_week_pending(e.week_key)
            ELSE e.week_key = p_week_key
          END
    ORDER BY e.week_key DESC, e.put_up_at ASC, e.post_id ASC;
END;
$$;
REVOKE ALL ON FUNCTION public.list_spotlight_queue(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_spotlight_queue(DATE) TO authenticated;


-- Folded in from supabase/migrations/2026-10-06_review_account_by_identity.sql (NOT YET APPLIED to production).
-- The review login is recognised by who it is, not by what it is called (2026-10-06). NOT YET
-- APPLIED. The owner applies it. Idempotent: safe to re-run. Changes no existing row.
--
-- 2026-09-29_review_account_takes_no_seat.sql kept the App Review login out of the member numbers
-- by matching its username, lower(username) ~ '^applereview[0-9]*$'. Two problems, both from the
-- nightly review (docs/reviews/OPEN.md, 2026-09-30):
--
--   1. assign_signup_ordinal gave NULL to ANY new account with a matching username, so a real
--      person who picked "applereview2" lost their member number for good (the number is fixed at
--      signup and lock_signup_ordinal_trigger pins it on every UPDATE).
--   2. The one-time renumbering shift in that migration (folded into schema.sql) was guarded by
--      the same pattern, so a real member who later renamed to "applereview3" would have fired it
--      again on the next schema.sql reapply: their number set to NULL and everyone above them
--      moved down one, out of step with founding_100 badges already granted.
--
-- The review login has one fixed identity: its sign-in address, review@flim-app.com, the only
-- address gate_new_auth_user lets through without an invite and the only one AuthService offers
-- the password sign-in. auth.users.email is written by Auth, not by the app (public.users.email
-- is client-written at signup and is NOT used here), and a change of auth email has to be
-- confirmed from the new inbox, which is the owner's. So:
--
--   a. is_review_account(uuid): true only for the account whose auth email is that address.
--      Internal: EXECUTE revoked from PUBLIC, anon and authenticated.
--   b. assign_signup_ordinal: the review login (by identity) gets NULL at signup; everyone else
--      gets MAX + 1 as before, whatever their username. Takes effect for new signups only.
--   c. The shift (schema.sql's fold and the 2026-09-29 file itself) now fires only for the review
--      login by identity, only if it signed up before the shift existed (auth created_at before
--      2026-09-30), and only while no account holds NULL yet, which was true exactly once: in
--      production before 2026-09-29. Edited in place there, since that block is what reruns; this
--      file carries no shift of its own.
--   d. schema.sql's original backfill (the ROW_NUMBER pass beside the signup_ordinal column) also
--      skips the review login by identity on a rerun, as well as by the old name test.
--
-- Production outcome: none on existing rows. Every number stays where it is; the review login
-- keeps NULL; real members keep theirs. Only who gets NULL at future signups changes.
--
-- Before applying, confirm production's review login really is that address (expect 1 | t):
--   SELECT count(*), bool_and(u.signup_ordinal IS NULL)
--   FROM public.users u JOIN auth.users a ON a.id = u.id
--   WHERE lower(a.email) = 'review@flim-app.com';
-- After applying (expect 1 NULL row, the review login, and no gaps; same numbers as before):
--   SELECT count(*) FILTER (WHERE signup_ordinal IS NULL), count(signup_ordinal),
--          min(signup_ordinal), max(signup_ordinal), count(DISTINCT signup_ordinal)
--   FROM public.users;

-- ---------------------------------------------------------------------------
-- a. Who the review login is
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_review_account(p_user UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM auth.users a
        WHERE a.id = p_user
          AND lower(a.email) = 'review@flim-app.com'
    );
$$;
REVOKE ALL ON FUNCTION public.is_review_account(UUID) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- b. Assignment: the review login gets no number, nobody else is affected by their name
-- ---------------------------------------------------------------------------
-- Same signature, trigger and lock as the 2026-09-29 definition. NEW.id is the caller's own
-- auth.uid() ("users: own row" pins it), and the auth row exists before the profile row does, so
-- the identity is known at INSERT time.
CREATE OR REPLACE FUNCTION public.assign_signup_ordinal()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_next INT;
BEGIN
    -- The App Review login is not a member: no number, no seat. Set explicitly so a crafted
    -- INSERT can never choose one either.
    IF public.is_review_account(NEW.id) THEN
        NEW.signup_ordinal := NULL;
        RETURN NEW;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('public.users.signup_ordinal'));
    -- MAX skips NULLs, so the review login never moves the count.
    SELECT COALESCE(MAX(signup_ordinal), 0) + 1 INTO v_next FROM public.users;
    NEW.signup_ordinal := v_next;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.assign_signup_ordinal() FROM PUBLIC, anon, authenticated;

-- Folded in from supabase/migrations/2026-10-06_waitlist.sql (NOT YET APPLIED to production).
-- The app's waitlist joins the website's invite requests (2026-10-06). NOT YET APPLIED. The owner
-- applies it. Idempotent: safe to re-run. Additive: two columns, one stamp, one new function, and
-- three existing functions replaced. No existing row is deleted; existing rows gain source 'web'
-- (true of all of them) and, where an approval can be read back, approved_at (see 2 below).
--
-- Signing up is invite only. Someone who downloads FLIM without a code meets the "you need an
-- invite" wall on the sign-in screen and leaves. The app gains a "Join the waitlist" form (name and
-- email). The website already has the same ask (request_invite into public.invite_requests, read
-- on the dashboard's Invites panel and in the daily invite digest), so the app writes into that
-- same table: one list, one place the owner lets people in.
--
--   1. invite_requests gains name (the app sends one, the website does not) and source ('web' or
--      'app', default 'web', so request_invite is untouched and still writes 'web').
--   2. invite_requests gains approved_at. handled meant "approved or declined", which cannot say
--      who still needs an email from the owner. approve_invite_request now stamps it (once).
--      Backfill: a handled request whose email holds the 'invite request' allowlist note, the note
--      only approve_invite_request writes, was approved; it gets that row's added_at.
--   3. join_waitlist(p_name, p_email) -> 'joined' | 'invalid' | 'rate_limited'. Anon-callable
--      (the caller has no session), SECURITY DEFINER. The answer never says whether an address
--      already asked, is already allowlisted or already has an account: all are 'joined', and
--      only a new address writes a row (source 'app'). An existing request is kept as it is,
--      name and note included. Rate limited per client on the invite rate table
--      ('waitlist:ip:<address>', 5 an hour, the client key invite_preview uses) under a shared
--      ceiling ('waitlist:global', 300 an hour) that only bounds how fast the table can grow.
--      Checked after the input, so a typo does not spend an attempt; a refused call spends
--      nothing (the bumps roll back with it).
--   4. list_invite_requests() also returns name, source, approved_at and has_account (an auth
--      account with that address exists now), and lists approved requests as well as waiting
--      ones, so the dashboard can show who was let in but has not signed up. Declined requests
--      (handled, never approved) stay out, as before. The return type changes, so it is dropped
--      first. Old dashboard copies keep working: email, note and created_at are still there.
--   5. The owner gate in list, approve and decline_invite_request. `IF NOT is_owner()` let a
--      caller with no JWT subject through (NOT NULL is NULL, and IF NULL skips the RAISE). list
--      and decline now refuse unless `auth.uid() IS NOT NULL AND is_owner()`.
--      approve_invite_request refuses the same way for every call that comes through the API
--      (PostgREST connects as `authenticator`), but still accepts a direct database session:
--      the daily invite digest (send-invite-digest) tells the owner to paste
--      `SELECT public.approve_invite_request('...')` into the SQL editor, which has no JWT at
--      all, and such a session already has full access to every table this touches.
--
-- request_invite is not changed. The digest reads invite_requests directly (handled = false), so
-- app requests appear in it too, with no redeploy.
--
-- Verify after applying (expect: every row 'web' before the app ships; then a count of approved):
--   SELECT source, count(*) FROM public.invite_requests GROUP BY 1;
--   SELECT count(*) FILTER (WHERE approved_at IS NOT NULL) AS approved,
--          count(*) FILTER (WHERE handled AND approved_at IS NULL) AS declined,
--          count(*) FILTER (WHERE NOT handled) AS waiting
--   FROM public.invite_requests;

-- ---------------------------------------------------------------------------------------------
-- 1 and 2. Columns
-- ---------------------------------------------------------------------------------------------
ALTER TABLE public.invite_requests
    ADD COLUMN IF NOT EXISTS name TEXT CHECK (name IS NULL OR char_length(name) BETWEEN 1 AND 60);
ALTER TABLE public.invite_requests
    ADD COLUMN IF NOT EXISTS source TEXT NOT NULL DEFAULT 'web' CHECK (source IN ('web', 'app'));
ALTER TABLE public.invite_requests
    ADD COLUMN IF NOT EXISTS approved_at TIMESTAMPTZ NULL;

-- Still no client access to the table at all; the functions below are the only way in.
ALTER TABLE public.invite_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.invite_requests FROM PUBLIC, anon, authenticated;

-- Approvals made before the stamp existed. Only rows still unstamped, so a rerun changes nothing.
UPDATE public.invite_requests ir
SET approved_at = ae.added_at
FROM public.allowed_emails ae
WHERE ae.email = ir.email
  AND ae.note = 'invite request'
  AND ir.handled
  AND ir.approved_at IS NULL;

-- ---------------------------------------------------------------------------------------------
-- 3. Joining from the app
-- ---------------------------------------------------------------------------------------------
-- Name: runs of whitespace or control characters become one space, then trimmed; 1 to 60
-- characters. Email: trimmed and lower-cased, at most 254 characters, local@domain.tld with a
-- top-level part of two or more letters, digits or hyphens, and none of , ; < > ( ) " or a
-- control character (so the dashboard's "Copy emails" list can only ever paste as one address
-- per entry).
CREATE OR REPLACE FUNCTION public.join_waitlist(p_name TEXT, p_email TEXT)
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_name   TEXT := btrim(regexp_replace(COALESCE(p_name, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
    v_email  TEXT := lower(btrim(COALESCE(p_email, '')));
    v_client TEXT;
BEGIN
    IF char_length(v_name) NOT BETWEEN 1 AND 60
       OR char_length(v_email) > 254
       OR v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[a-z0-9-]{2,}$'
       OR v_email ~ '[[:cntrl:],;<>()"]' THEN
        RETURN 'invalid';
    END IF;

    -- Per client first, then the shared ceiling. A refusal from either is caught here, which
    -- rolls back every counter this block bumped, so a refused call spends nothing.
    v_client := public.invite_rate_client();
    BEGIN
        IF v_client IS NOT NULL THEN
            PERFORM public.bump_invite_rate('waitlist:ip:' || v_client, 5);
        END IF;
        PERFORM public.bump_invite_rate('waitlist:global', 300);
    EXCEPTION WHEN SQLSTATE 'P0003' THEN
        RETURN 'rate_limited';
    END;

    -- Already allowed in, or already an account: nothing to wait for, and nothing written.
    IF EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email)
       OR EXISTS (SELECT 1 FROM auth.users WHERE lower(email) = v_email) THEN
        RETURN 'joined';
    END IF;

    -- Already asked, from the app or the website: the first request stands as it is, so a
    -- stranger who knows the address cannot rename someone else's place in line.
    INSERT INTO public.invite_requests (email, name, source)
    VALUES (v_email, v_name, 'app')
    ON CONFLICT (email) DO NOTHING;

    RETURN 'joined';
END;
$$;
REVOKE ALL ON FUNCTION public.join_waitlist(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.join_waitlist(TEXT, TEXT) TO anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- 4 and 5. The owner's list, approve and decline
-- ---------------------------------------------------------------------------------------------
-- Waiting requests and approved ones; declined ones stay out. Oldest first, as before.
DROP FUNCTION IF EXISTS public.list_invite_requests();
CREATE OR REPLACE FUNCTION public.list_invite_requests()
RETURNS TABLE (
    email       TEXT,
    note        TEXT,
    created_at  TIMESTAMPTZ,
    name        TEXT,
    source      TEXT,
    approved_at TIMESTAMPTZ,
    has_account BOOLEAN
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL OR public.is_owner() IS NOT TRUE THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT ir.email,
           ir.note,
           ir.created_at,
           ir.name,
           ir.source,
           ir.approved_at,
           EXISTS (SELECT 1 FROM auth.users a WHERE lower(a.email) = ir.email)
    FROM public.invite_requests ir
    WHERE NOT ir.handled OR ir.approved_at IS NOT NULL
    ORDER BY ir.created_at ASC;
END;
$$;
REVOKE ALL ON FUNCTION public.list_invite_requests() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_invite_requests() TO authenticated;

-- Same signature and return as before. Lets the email in (allowlist note 'invite request', kept
-- if the email was already allowlisted), marks the request handled, stamps approved_at once.
-- Returns FALSE for an empty email, as before. A request that does not exist still allowlists
-- the email, as before: the digest's SQL and the dashboard both pass an address it listed.
CREATE OR REPLACE FUNCTION public.approve_invite_request(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email TEXT;
BEGIN
    -- Through the API, only the signed-in owner. A direct database session (the SQL editor,
    -- where the invite digest's SQL is pasted) carries no JWT and already has table access.
    IF session_user = 'authenticator'
       AND (auth.uid() IS NULL OR public.is_owner() IS NOT TRUE) THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    v_email := lower(trim(COALESCE(p_email, '')));
    IF v_email = '' THEN
        RETURN FALSE;
    END IF;

    INSERT INTO public.allowed_emails (email, note)
    VALUES (v_email, 'invite request')
    ON CONFLICT (email) DO NOTHING;

    UPDATE public.invite_requests
    SET handled = TRUE,
        approved_at = COALESCE(approved_at, NOW())
    WHERE email = v_email;

    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.approve_invite_request(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_invite_request(TEXT) TO authenticated;

-- Same signature, return and effect as before; only the gate changes.
CREATE OR REPLACE FUNCTION public.decline_invite_request(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email TEXT;
BEGIN
    IF auth.uid() IS NULL OR public.is_owner() IS NOT TRUE THEN
        RAISE EXCEPTION 'owner only';
    END IF;

    v_email := lower(trim(COALESCE(p_email, '')));
    IF v_email = '' THEN
        RETURN FALSE;
    END IF;

    UPDATE public.invite_requests SET handled = TRUE WHERE email = v_email;

    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.decline_invite_request(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decline_invite_request(TEXT) TO authenticated;

-- Folded in from supabase/migrations/2026-10-10_invite_code_hardening.sql (NOT YET APPLIED to production).
-- Invite codes belong to the server, and one client cannot block signups (2026-10-10). NOT YET
-- APPLIED. The owner applies it. Idempotent: safe to re-run. Changes no existing row (checked in
-- production before writing: 0 personal codes clash with a campaign or roll code, 0 malformed,
-- 0 users rows whose email differs from their auth email).
--
-- From the 2026-10-10 audit:
--
--   BE-1  users.invite_code was whatever the client sent at signup, and redeem_invite tried
--         personal codes before campaign codes. Anyone could sign up and give themselves a live
--         campaign code (LAST15, SPOT26) as their personal code. Every later redemption of it was
--         then credited to them, every newcomer followed them, and once their own invites ran out
--         the campaign silently stopped admitting anyone.
--   BE-2  redeem_invite spent only the shared 'global' budget (300 an hour) and a per-email one, so
--         one script with the public key and made-up addresses could block every signup.
--   BE-4  users.email was also whatever the client sent, and credit_invite_earnback, invite_tree
--         and the founding-seats push all trust it to say who invited whom.
--   BE-8  is_email_allowed answered anyone, as fast as they liked, which of a list of addresses
--         are invited (join_waitlist goes out of its way never to reveal that), and request_invite
--         let anyone overwrite the note on someone else's request.
--
-- What changes:
--   a. users_server_fields (BEFORE INSERT on users): email is copied from auth.users, and an
--      invite_code that is malformed, or already taken by a campaign, a roll or another person,
--      is replaced with a fresh server-made one. The app sends a random six-character code and
--      re-reads its row right after the insert (AuthService.setUsername -> refreshCurrentUser), so
--      a replaced code shows up at once; a real client's code is replaced only on a clash.
--   b. guard_campaign_code (BEFORE INSERT OR UPDATE OF code on invite_campaigns): a new campaign
--      code that is already someone's personal code, or a roll's, is refused with a message, so
--      the owner picks another rather than silently killing that person's invites.
--   c. redeem_invite: campaign codes first, then personal, then roll (was personal, campaign,
--      roll). A roll code that is, or ever was, a campaign code is never honoured: roll codes are
--      client-chosen, so a roll made with LAST15 would take its redemptions once it expired. A malformed code is refused before any counter. A per-client key (40 an hour) is
--      bumped before 'global'; a refused call raises, which rolls back every counter it touched,
--      so a client over its own limit never spends the shared one. Return values unchanged.
--   d. invite_preview: the same precedence, made explicit with ORDER BY (UNION ALL ... LIMIT 1
--      never promised an order). Same signature, same return shape, same rate keys.
--   e. is_email_allowed: a per-client key (60 an hour), only for calls through the API
--      (session_user = 'authenticator'). gate_new_auth_user calls it from inside Auth's own
--      insert, where session_user is Auth's role, so account creation is never rate limited.
--      A client over its limit gets an error (the app shows its generic retry message), never a
--      FALSE that would tell a member they are not invited.
--   f. request_invite: ON CONFLICT DO NOTHING, as join_waitlist does. The first request stands.
--
-- Before applying, re-check the clash counts (expect 0 | 0 | 0 | 0 | 0):
--   SELECT (SELECT count(*) FROM public.users u JOIN public.invite_campaigns c ON c.code = u.invite_code),
--          (SELECT count(*) FROM public.users u JOIN public.rolls r ON r.invite_code = u.invite_code),
--          (SELECT count(*) FROM public.users WHERE invite_code !~ '^[A-Z0-9]{6}$'),
--          (SELECT count(*) FROM public.rolls r JOIN public.invite_campaigns c ON c.code = r.invite_code),
--          (SELECT count(*) FROM public.users u JOIN auth.users a ON a.id = u.id
--             WHERE lower(u.email) IS DISTINCT FROM lower(a.email));
--
-- After applying: the next signup's row should carry its auth email and a six-character code
-- (SELECT u.invite_code, u.email = a.email FROM public.users u JOIN auth.users a ON a.id = u.id
--  ORDER BY u.created_at DESC LIMIT 1), and redeem:ip keys appear in invite_rate_keys after the
-- next redemption.

-- ------------------------------------------------------------
-- a. The server's fields on a new users row
-- ------------------------------------------------------------
-- SECURITY DEFINER: authenticated cannot read auth.users. Runs for every insert, whoever makes
-- it; a row with no auth user cannot exist (users.id references auth.users).
CREATE OR REPLACE FUNCTION public.users_server_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_auth_email TEXT;
    v_code       TEXT := UPPER(TRIM(COALESCE(NEW.invite_code, '')));
    v_chars      CONSTANT TEXT := 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    v_tries      INT := 0;
BEGIN
    SELECT a.email INTO v_auth_email FROM auth.users a WHERE a.id = NEW.id;
    IF v_auth_email IS NOT NULL THEN
        NEW.email := v_auth_email;
    END IF;

    WHILE v_code !~ '^[A-Z0-9]{6}$'
       OR EXISTS (SELECT 1 FROM public.invite_campaigns c WHERE c.code = v_code)
       OR EXISTS (SELECT 1 FROM public.rolls r WHERE r.invite_code = v_code)
       OR EXISTS (SELECT 1 FROM public.users u WHERE u.invite_code = v_code AND u.id <> NEW.id)
    LOOP
        v_tries := v_tries + 1;
        IF v_tries > 20 THEN
            RAISE EXCEPTION 'could not make an invite code';
        END IF;
        v_code := '';
        FOR i IN 1..6 LOOP
            v_code := v_code || substr(v_chars, 1 + floor(random() * 36)::INT, 1);
        END LOOP;
    END LOOP;
    NEW.invite_code := v_code;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.users_server_fields() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS users_server_fields_trigger ON public.users;
CREATE TRIGGER users_server_fields_trigger
    BEFORE INSERT ON public.users
    FOR EACH ROW EXECUTE FUNCTION public.users_server_fields();

-- ------------------------------------------------------------
-- b. A campaign code may not be anyone's personal or roll code
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_campaign_code()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.users u WHERE u.invite_code = NEW.code) THEN
        RAISE EXCEPTION 'campaign code % is already a member''s personal invite code; pick another', NEW.code;
    END IF;
    IF EXISTS (SELECT 1 FROM public.rolls r WHERE r.invite_code = NEW.code) THEN
        RAISE EXCEPTION 'campaign code % is already a roll''s invite code; pick another', NEW.code;
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_campaign_code() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS guard_campaign_code_trigger ON public.invite_campaigns;
CREATE TRIGGER guard_campaign_code_trigger
    BEFORE INSERT OR UPDATE OF code ON public.invite_campaigns
    FOR EACH ROW EXECUTE FUNCTION public.guard_campaign_code();

-- ------------------------------------------------------------
-- c. redeem_invite: campaign first, a per-client key
-- ------------------------------------------------------------
-- Same signature and return values as the 2026-09-29 definition (B-7). Each path writes the
-- same note and `via` it always did.
CREATE OR REPLACE FUNCTION public.redeem_invite(p_code TEXT, p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email      TEXT := LOWER(TRIM(p_email));
    v_code       TEXT := UPPER(TRIM(p_code));
    v_client     TEXT := public.invite_rate_client();
    v_inviter    UUID;
    v_remaining  INT;
    v_did_insert BOOLEAN;
    v_campaign   public.invite_campaigns%ROWTYPE;
    v_roll_owner UUID;
BEGIN
    -- No code is anything but six letters and digits; nothing to look up, nothing to count.
    IF v_code IS NULL OR v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN FALSE;
    END IF;
    -- Per client first: one caller runs out of its own allowance long before the shared one.
    IF v_client IS NOT NULL THEN
        PERFORM public.bump_invite_rate('redeem:ip:' || v_client, 40);
    END IF;
    PERFORM public.bump_invite_rate('global', 300);
    PERFORM public.bump_invite_rate('redeem:email:' || v_email, 10);

    -- A campaign code. Checked before personal codes, so a personal code can never stand in
    -- front of a campaign (users_server_fields and guard_campaign_code keep the two apart too).
    SELECT * INTO v_campaign
    FROM public.invite_campaigns c
    WHERE c.code = v_code
      AND NOW() >= c.valid_from AND NOW() < c.valid_until
      AND (c.max_uses IS NULL OR c.uses < c.max_uses)
    FOR UPDATE;
    IF v_campaign.code IS NOT NULL THEN
        v_did_insert := FALSE;
        INSERT INTO public.allowed_emails (email, note, via)
        VALUES (v_email, 'invited_by:' || v_campaign.inviter_id::text, 'campaign')
        ON CONFLICT (email) DO NOTHING
        RETURNING TRUE INTO v_did_insert;
        IF v_did_insert IS TRUE THEN
            UPDATE public.invite_campaigns SET uses = uses + 1 WHERE code = v_campaign.code;
        END IF;
        RETURN TRUE;
    END IF;

    -- A personal code.
    SELECT id, invite_uses_remaining INTO v_inviter, v_remaining
    FROM public.users
    WHERE invite_code = v_code
    FOR UPDATE;
    IF v_inviter IS NOT NULL THEN
        IF v_remaining IS NOT NULL AND v_remaining <= 0 THEN
            RETURN EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email);
        END IF;
        v_did_insert := FALSE;
        INSERT INTO public.allowed_emails (email, note, via)
        VALUES (v_email, 'invited_by:' || v_inviter::text, 'personal')
        ON CONFLICT (email) DO NOTHING
        RETURNING TRUE INTO v_did_insert;
        IF v_did_insert IS TRUE AND v_remaining IS NOT NULL THEN
            UPDATE public.users SET invite_uses_remaining = invite_uses_remaining - 1 WHERE id = v_inviter;
        END IF;
        RETURN TRUE;
    END IF;

    -- A roll code: the creator vouches for whoever holds it, for as long as the roll is open.
    -- Never a code that is, or was, a campaign's: roll codes are client-chosen, and a roll made
    -- with a public campaign code would otherwise take its redemptions once the campaign expired
    -- or filled.
    SELECT r.created_by INTO v_roll_owner
    FROM public.rolls r
    WHERE r.invite_code = v_code
      AND NOT public.is_roll_developed(r.id)
      AND NOT EXISTS (SELECT 1 FROM public.invite_campaigns c WHERE c.code = v_code)
    LIMIT 1;
    IF v_roll_owner IS NULL THEN
        RETURN FALSE;
    END IF;
    INSERT INTO public.allowed_emails (email, note, via)
    VALUES (v_email, 'invited_by:' || v_roll_owner::text, 'roll')
    ON CONFLICT (email) DO NOTHING;
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.redeem_invite(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.redeem_invite(TEXT, TEXT) TO anon, authenticated;

-- ------------------------------------------------------------
-- d. invite_preview: the same precedence, stated
-- ------------------------------------------------------------
-- Same signature, return shape and rate keys as the 2026-09-29 definition. inviter_id is still
-- returned to anon on purpose (see the B-11 note there).
CREATE OR REPLACE FUNCTION public.invite_preview(p_code text)
 RETURNS TABLE(inviter_id uuid, username text, display_name text, roll_name text, kind text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_code   TEXT := UPPER(TRIM(p_code));
    v_client TEXT := public.invite_rate_client();
BEGIN
    IF v_code !~ '^[A-Z0-9]{6}$' THEN
        RETURN;
    END IF;
    IF v_client IS NOT NULL THEN
        PERFORM public.bump_invite_rate('preview:ip:' || v_client, 60);
    END IF;
    -- Its own ceiling, never 'global': looking a code up must not be able to stop anyone from
    -- redeeming one.
    PERFORM public.bump_invite_rate('preview:global', 600);
    PERFORM public.bump_invite_rate('preview:code:' || v_code, 40);
    RETURN QUERY
    SELECT s.inviter_id, s.username, s.display_name, s.roll_name, s.kind
    FROM (
        SELECT u.id AS inviter_id, u.username, u.display_name, NULL::TEXT AS roll_name,
               'campaign'::TEXT AS kind, 1 AS rank
        FROM public.invite_campaigns c
        JOIN public.users u ON u.id = c.inviter_id
        WHERE c.code = v_code
          AND NOW() >= c.valid_from AND NOW() < c.valid_until
          AND (c.max_uses IS NULL OR c.uses < c.max_uses)
        UNION ALL
        SELECT u.id, u.username, u.display_name, NULL::TEXT, 'personal'::TEXT, 2
        FROM public.users u
        WHERE u.invite_code = v_code
          AND (u.invite_uses_remaining IS NULL OR u.invite_uses_remaining > 0)
        UNION ALL
        SELECT u.id, u.username, u.display_name, r.name, 'roll'::TEXT, 3
        FROM public.rolls r
        JOIN public.users u ON u.id = r.created_by
        WHERE r.invite_code = v_code
          AND NOT public.is_roll_developed(r.id)
          AND NOT EXISTS (SELECT 1 FROM public.invite_campaigns c WHERE c.code = v_code)
    ) s
    ORDER BY s.rank
    LIMIT 1;
END;
$function$;
REVOKE ALL ON FUNCTION public.invite_preview(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_preview(text) TO anon, authenticated;

-- ------------------------------------------------------------
-- e. is_email_allowed: a per-client key for API callers
-- ------------------------------------------------------------
-- Same signature and return type. Was LANGUAGE sql STABLE; a counter is a write, so it is
-- plpgsql and VOLATILE now.
CREATE OR REPLACE FUNCTION public.is_email_allowed(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_client TEXT;
BEGIN
    -- Only calls through the API count. gate_new_auth_user runs this inside Auth's own insert
    -- (session_user is Auth's role there), and account creation must never be rate limited.
    IF session_user = 'authenticator' THEN
        v_client := public.invite_rate_client();
        IF v_client IS NOT NULL THEN
            PERFORM public.bump_invite_rate('allowed:ip:' || v_client, 60);
        END IF;
    END IF;
    RETURN EXISTS (
        SELECT 1 FROM public.allowed_emails
        WHERE email = LOWER(TRIM(p_email))
    );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.is_email_allowed(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_email_allowed(TEXT) TO anon, authenticated;

-- ------------------------------------------------------------
-- f. request_invite: the first request stands
-- ------------------------------------------------------------
-- Same signature, return values and rate gate as the original definition; only the conflict
-- branch changes, so a stranger who knows an address cannot rewrite the note the owner reads.
CREATE OR REPLACE FUNCTION public.request_invite(
    p_email TEXT,
    p_note  TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email    TEXT;
    v_note     TEXT;
    v_start    TIMESTAMPTZ;
    v_attempts INT;
BEGIN
    v_email := lower(trim(COALESCE(p_email, '')));

    IF length(v_email) > 254 OR v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' THEN
        RETURN FALSE;
    END IF;

    v_note := NULLIF(left(trim(COALESCE(p_note, '')), 500), '');

    SELECT window_start, attempts INTO v_start, v_attempts
    FROM public.invite_request_rate WHERE id FOR UPDATE;

    IF v_start < NOW() - INTERVAL '1 hour' THEN
        UPDATE public.invite_request_rate SET window_start = NOW(), attempts = 1 WHERE id;
    ELSIF v_attempts >= 60 THEN
        RETURN TRUE;
    ELSE
        UPDATE public.invite_request_rate SET attempts = attempts + 1 WHERE id;
    END IF;

    INSERT INTO public.invite_requests (email, note)
    VALUES (v_email, v_note)
    ON CONFLICT (email) DO NOTHING;

    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.request_invite(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.request_invite(TEXT, TEXT) TO anon, authenticated;

-- Folded in from supabase/migrations/2026-10-12_ops_ledger_fixes.sql (NOT YET APPLIED to production).
-- Two findings from the nightly review (2026-10-12). NOT YET APPLIED. The owner applies it.
-- Idempotent: safe to re-run.
--
-- 1. copy_edge_failures (2026-09-15) copied only ids above the ledger's MAX(id). net._http_response
--    ids are handed out when a request starts, not when its reply lands, so a slow failure that
--    finished after a faster, higher-id failure had already been copied was skipped for good.
--    pg_net keeps six hours of replies (a few hundred rows), so the hourly copy now reads all of
--    them and lets the primary key drop what it already has. A ledger row deleted at 14 days
--    cannot come back: its pg_net row was gone long before.
--
-- 2. The flim-daily-digest schedule this file creates on a fresh database was still the old
--    hourly one ('0 14-23,0-1 * * *'); production has run once a day at 16:00 UTC since
--    2026-10-10. A bootstrap would have quietly gone back to hourly. Aligned here; production
--    already has this schedule, so applying it there changes nothing.

CREATE OR REPLACE FUNCTION public.copy_edge_failures()
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE n INT;
BEGIN
    INSERT INTO public.edge_response_log (id, created, status_code, error_msg, content)
    SELECT r.id, r.created, r.status_code, r.error_msg, LEFT(r.content::text, 300)
    FROM net._http_response r
    WHERE r.status_code IS NULL OR r.status_code NOT IN (200, 204)
    ON CONFLICT (id) DO NOTHING;
    GET DIAGNOSTICS n = ROW_COUNT;
    DELETE FROM public.edge_response_log WHERE created < NOW() - INTERVAL '14 days';
    RETURN n;
END;
$$;
REVOKE ALL ON FUNCTION public.copy_edge_failures() FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'flim-daily-digest') THEN
        PERFORM cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'flim-daily-digest'),
                               schedule := '0 16 * * *');
    END IF;
END;
$$;

-- Folded in from supabase/migrations/2026-10-12_digest_hourly.sql (NOT YET APPLIED to production).
-- The daily digest at noon on each person's own clock (owner's call, 2026-10-12). NOT YET
-- APPLIED. The owner applies it AFTER deploying send-daily-digest: this runs the job every hour,
-- and only the new function sends each person their digest at their local noon (by the zone
-- their phone reports on launch, client_versions.timezone). The old one would send everyone
-- theirs at the first hourly run past 20 hours since their last. Idempotent: safe to re-run.

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'flim-daily-digest') THEN
        PERFORM cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'flim-daily-digest'),
                               schedule := '0 * * * *');
    END IF;
END;
$$;

-- Folded in from supabase/migrations/2026-10-15_open_door.sql (NOT YET APPLIED to production).
-- The open door: let people in without an invite code, up to a daily number (2026-10-15). NOT YET
-- APPLIED. The owner applies it. Idempotent: safe to re-run. Changes no existing row, and with the
-- door shut (as it is created) nothing behaves differently from before.
--
-- Why. Signing up needed a code, and almost nobody arrives with one any more: 0 new accounts from
-- 2026-10-08 to 2026-10-15, while App Store search brought a third of first-time downloads. The
-- waitlist was the way in for everyone else, and it was not used: 3 requests in two months, all
-- from the website, none approved. Asking and waiting is the step people skip.
--
-- What. One switch, public.signup_door, shut by default. While it is open and fewer than
-- daily_cap people came in through it in the last 24 hours:
--
--   1. is_email_allowed answers TRUE for any address, so the app (every shipped version) sends
--      the sign-in code instead of showing the invite field.
--   2. gate_new_auth_user (the server's own gate on auth.users) admits the new account and
--      writes its allowed_emails row with note 'open door', which is how the dashboard and the
--      queries below tell this cohort apart. Nobody is credited with inviting them: the note
--      is not invited_by:<uuid>, so no earnback, no invite push, no Recruiter credit.
--
-- join_waitlist is deliberately NOT changed. It takes any address without proving anyone owns
-- it, so letting it admit would let a few calls fill the day's places with made-up addresses.
-- While the door has room nobody is sent to the waitlist anyway: is_email_allowed says yes.
--
-- The new account auto-follows the owner (auto_follow_owner, unchanged), so the first feed is not
-- empty. Personal, campaign and roll codes keep working exactly as before and take precedence:
-- an address already allowlisted never touches the door.
--
-- The cap counts accounts Auth creates, which happens when the code is SENT, so someone who asks
-- for a code and never types it still uses a place. That is the intended bound: the cap limits
-- how many strangers a bad day can let in, not how many finish.
--
-- Shutting the door again stops new admissions only. Everyone who came in keeps their account
-- and can sign in again, since their allowed_emails row stays.
--
-- Owner controls (SQL editor):
--   Open:   UPDATE public.signup_door SET open = TRUE,  updated_at = NOW();
--   Shut:   UPDATE public.signup_door SET open = FALSE, updated_at = NOW();
--   Cap:    UPDATE public.signup_door SET daily_cap = 50, updated_at = NOW();
--   Status: SELECT open, daily_cap,
--                  (SELECT count(*) FROM public.allowed_emails
--                   WHERE note = 'open door' AND added_at > NOW() - INTERVAL '24 hours') AS last_24h,
--                  (SELECT count(*) FROM public.allowed_emails WHERE note = 'open door') AS ever
--           FROM public.signup_door;
--
-- Verify after applying (expect f, 25, then t, t once opened):
--   SELECT open, daily_cap FROM public.signup_door;
--   SELECT public.signup_door_has_room();
--   SELECT has_function_privilege('anon', 'public.signup_door_has_room()', 'EXECUTE');  -- false

-- ---------------------------------------------------------------------------------------------
-- The switch
-- ---------------------------------------------------------------------------------------------
-- One row only (id can only be TRUE). No client access: the owner flips it in the SQL editor,
-- and only the SECURITY DEFINER functions below read it.
CREATE TABLE IF NOT EXISTS public.signup_door (
    id         BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),
    open       BOOLEAN NOT NULL DEFAULT FALSE,
    daily_cap  INT NOT NULL DEFAULT 25 CHECK (daily_cap BETWEEN 0 AND 1000),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
INSERT INTO public.signup_door (id) VALUES (TRUE) ON CONFLICT (id) DO NOTHING;
ALTER TABLE public.signup_door ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.signup_door FROM PUBLIC, anon, authenticated;

-- The open-door admissions in the last 24 hours are found by note and added_at.
CREATE INDEX IF NOT EXISTS allowed_emails_open_door_idx
    ON public.allowed_emails (added_at) WHERE note = 'open door';

-- TRUE while the door is open and has room today. Read-only; the admitting functions take a lock
-- before asking, so two signups at once cannot both take the last place.
CREATE OR REPLACE FUNCTION public.signup_door_has_room()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT COALESCE((
        SELECT d.open
               AND (SELECT count(*) FROM public.allowed_emails ae
                    WHERE ae.note = 'open door'
                      AND ae.added_at > NOW() - INTERVAL '24 hours') < d.daily_cap
        FROM public.signup_door d
        WHERE d.id
    ), FALSE);
$$;
REVOKE ALL ON FUNCTION public.signup_door_has_room() FROM PUBLIC, anon, authenticated;

-- Lets one address in through the door. Returns TRUE if it is allowed in now (already was, or
-- just admitted), FALSE if the door is shut or full. Called only from the functions below.
CREATE OR REPLACE FUNCTION public.admit_through_door(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_email TEXT := LOWER(TRIM(COALESCE(p_email, '')));
BEGIN
    IF v_email = '' THEN
        RETURN FALSE;
    END IF;
    IF EXISTS (SELECT 1 FROM public.allowed_emails WHERE email = v_email) THEN
        RETURN TRUE;
    END IF;
    -- One admission at a time, so the count the cap reads is never stale.
    PERFORM pg_advisory_xact_lock(hashtext('public.signup_door'));
    IF NOT public.signup_door_has_room() THEN
        RETURN FALSE;
    END IF;
    INSERT INTO public.allowed_emails (email, note)
    VALUES (v_email, 'open door')
    ON CONFLICT (email) DO NOTHING;
    RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.admit_through_door(TEXT) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- 1. is_email_allowed
-- ---------------------------------------------------------------------------------------------
-- From its latest definition (2026-10-10_invite_code_hardening.sql, e), unchanged except the
-- last line. With the door open it answers TRUE for every address, which also stops it saying
-- which addresses are invited. It writes nothing: the row is written when Auth creates the
-- account (2 below), so asking costs no place.
CREATE OR REPLACE FUNCTION public.is_email_allowed(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_client TEXT;
BEGIN
    -- Only calls through the API count. gate_new_auth_user runs this inside Auth's own insert
    -- (session_user is Auth's role there), and account creation must never be rate limited.
    IF session_user = 'authenticator' THEN
        v_client := public.invite_rate_client();
        IF v_client IS NOT NULL THEN
            PERFORM public.bump_invite_rate('allowed:ip:' || v_client, 60);
        END IF;
    END IF;
    RETURN EXISTS (
        SELECT 1 FROM public.allowed_emails
        WHERE email = LOWER(TRIM(p_email))
    ) OR public.signup_door_has_room();
END;
$$;
REVOKE EXECUTE ON FUNCTION public.is_email_allowed(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_email_allowed(TEXT) TO anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- 2. gate_new_auth_user
-- ---------------------------------------------------------------------------------------------
-- From its latest definition (2026-09-09_trust_batch.sql; grants from
-- 2026-09-29_backend_audit_b2_b14.sql). An allowlisted address is let in as before; anyone else
-- comes in through the door if it has room, which writes their 'open door' row.
CREATE OR REPLACE FUNCTION public.gate_new_auth_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.email IS NULL THEN
        RAISE EXCEPTION 'not_invited' USING ERRCODE = 'P0005';
    END IF;
    IF LOWER(TRIM(NEW.email)) = 'review@flim-app.com' THEN
        RETURN NEW;
    END IF;
    IF NOT public.admit_through_door(NEW.email) THEN
        RAISE EXCEPTION 'not_invited' USING ERRCODE = 'P0005';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.gate_new_auth_user() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS gate_new_auth_user_trigger ON auth.users;
CREATE TRIGGER gate_new_auth_user_trigger
    BEFORE INSERT ON auth.users
    FOR EACH ROW EXECUTE FUNCTION public.gate_new_auth_user();

-- Folded in from supabase/migrations/2026-10-15_numbers_open_door.sql (NOT YET APPLIED to production).
-- The nightly numbers tell a code from the open door (2026-10-15). NOT YET APPLIED. The owner
-- applies it. Idempotent: safe to re-run. Changes no row; replaces one function and keeps its
-- grants exactly as they are in production (service_role only).
--
-- Why. invites_redeemed counted every allowed_emails row added on the named day, which was the
-- same thing as "codes redeemed" only while a code was the one way in. Since 2026-10-15_open_door.sql
-- the door writes a row too (note 'open door'), and the owner's own rows and any approved
-- waitlist row ('invite request') were already in the count. A day with ten strangers through
-- the door and no codes would have read as ten invites.
--
-- What. Two lines of public.nightly_numbers(), built from production's live definition
-- (pg_get_functiondef on 2026-10-15, the same body as 2026-09-21_nightly_numbers_day_bound.sql);
-- every other key is byte-identical:
--
--   invites_redeemed  only rows whose note starts with 'invited_by:', the shape every code path
--                     writes (personal, campaign and roll codes alike). The dashboard's
--                     admin_overview already counts it this way, so the two now agree.
--   open_door         new: rows with note 'open door' added on the named day.
--
-- Past ledger rows stay comparable: docs/NUMBERS.md starts on 2026-09-12, and every
-- allowed_emails row added since then is an invited_by: row, so no past invites_redeemed number
-- would have read differently under this filter.
--
-- scripts/nightly_numbers.sh writes open_door as the ledger's last column (docs/NUMBERS.md);
-- older rows simply have no cell there. Applying this before the script change ships is safe
-- (the script ignores keys it does not name); the script before this is applied writes a blank.
--
-- Verify after applying (expect true, true, false):
--   SELECT public.nightly_numbers() ? 'open_door', public.nightly_numbers() ? 'invites_redeemed',
--          has_function_privilege('authenticated', 'public.nightly_numbers()', 'EXECUTE');

CREATE OR REPLACE FUNCTION public.nightly_numbers()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
WITH ny AS (SELECT (NOW() AT TIME ZONE 'America/New_York')::date AS today)
SELECT jsonb_build_object(
    'day', (SELECT (today - 1)::text FROM ny),
    'accounts', (SELECT COUNT(*) FROM public.users u, ny WHERE (u.created_at AT TIME ZONE 'America/New_York')::date < ny.today AND u.username <> 'applereview'),
    'new_accounts', (SELECT COUNT(*) FROM public.users u, ny WHERE (u.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'openers', (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e, ny WHERE e.event = 'app_open' AND e.day = ny.today - 1),
    'openers_7d_avg', (SELECT ROUND(AVG(n)) FROM (
        SELECT d, (SELECT COUNT(DISTINCT user_id) FROM public.usage_events e WHERE e.event = 'app_open' AND e.day = d) n
        FROM ny, generate_series(ny.today - 7, ny.today - 1, INTERVAL '1 day') d) x),
    'shooters', (SELECT COUNT(DISTINCT user_id) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'photos', (SELECT COUNT(*) FROM public.photos p, ny WHERE (p.taken_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'posts', (SELECT COUNT(*) FROM public.posts p, ny WHERE (p.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reactions', (SELECT COUNT(*) FROM public.post_reactions r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'comments', (SELECT COUNT(*) FROM public.post_comments c, ny WHERE (c.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'follows', (SELECT COUNT(*) FROM public.follows f, ny WHERE (f.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'rolls_created', (SELECT COUNT(*) FROM public.rolls r, ny WHERE (r.created_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reveals_watched', (SELECT COUNT(*) FROM public.roll_reveal_views v, ny WHERE (v.completed_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'invites_redeemed', (SELECT COUNT(*) FROM public.allowed_emails a, ny WHERE a.note LIKE 'invited_by:%' AND (a.added_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'open_door', (SELECT COUNT(*) FROM public.allowed_emails a, ny WHERE a.note = 'open door' AND (a.added_at AT TIME ZONE 'America/New_York')::date = ny.today - 1),
    'reciprocal_pairs_7d', (SELECT public.reciprocal_pairs(7)),
    'founding_left', (SELECT 100 - COUNT(*) FROM public.users WHERE signup_ordinal IS NOT NULL AND username <> 'applereview'),
    'photos_missing_renditions_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour' AND (p.thumb_path IS NULL OR p.feed_path IS NULL)),
    'photos_24h', (SELECT COUNT(*) FROM public.photos p WHERE p.taken_at > NOW() - INTERVAL '1 day' AND p.taken_at < NOW() - INTERVAL '1 hour'),
    'develop_pushes_unsent_over_1h', (SELECT COUNT(DISTINCT roll_id) FROM public.photos WHERE roll_id IS NOT NULL AND push_sent = FALSE AND develops_at < NOW() - INTERVAL '1 hour'),
    'push_deliveries_failed_terminal_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE NOT delivered AND attempts >= 3 AND updated_at > NOW() - INTERVAL '1 day'),
    'push_deliveries_24h', (SELECT COUNT(*) FROM public.push_deliveries WHERE updated_at > NOW() - INTERVAL '1 day'),
    'cron_failures_24h', (SELECT COUNT(*) FROM cron.job_run_details WHERE status <> 'succeeded' AND start_time > NOW() - INTERVAL '1 day'),
    'edge_non_200_24h', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '1 day' AND status_code IS NOT NULL),
    'edge_timeouts_24h', (SELECT COUNT(*) FROM public.edge_response_log WHERE created > NOW() - INTERVAL '1 day' AND status_code IS NULL),
    'ops_alerts_unsent', (SELECT COUNT(*) FROM public.ops_alerts WHERE NOT push_sent),
    'crash_rows_24h', (SELECT COUNT(*) FROM public.crash_diagnostics WHERE kind IN ('crash','hang') AND created_at > NOW() - INTERVAL '1 day'),
    'reports_unnotified', (SELECT (SELECT COUNT(*) FROM public.photo_reports WHERE NOT push_sent) + (SELECT COUNT(*) FROM public.user_reports WHERE NOT push_sent)),
    'db_mb', (SELECT ROUND(pg_database_size(current_database()) / 1048576.0)),
    'storage_gb', (SELECT ROUND(COALESCE(SUM((metadata->>'size')::bigint), 0) / 1073741824.0, 2) FROM storage.objects WHERE bucket_id = 'photos')
);
$$;
REVOKE ALL ON FUNCTION public.nightly_numbers() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nightly_numbers() TO service_role;

-- ============================================================
-- 2026-10-26_comment_threads.sql
-- ============================================================
-- Comment threads: a reply knows which comment it answers (2026-10-26). NOT YET APPLIED. The
-- owner applies it. Idempotent: safe to re-run. Adds one nullable column to each comment table
-- and changes no existing behaviour by itself: a build that never sends parent_id writes exactly
-- what it wrote before.
--
-- Why. A reply was a comment whose text began with "@name", and nothing tied it to the comment
-- it answered. The feed card and the post screen rank comments by likes, so a liked reply
-- climbed above the comment it was answering and read as an answer to nothing (owner, 2026-10-26:
-- a reply about a game release sat above the comment that announced it). The owner chose real
-- threads over guessing from the "@name" text.
--
-- What.
--   1. post_comments.parent_id and photo_comments.parent_id: the top-level comment a reply
--      belongs to, NULL for a top-level comment. Deliberately NO foreign key: when a comment
--      with replies is deleted, its replies keep the id, and the app shows "Comment unavailable"
--      where the comment was, so the replies still read as answers. A foreign key would either
--      delete other people's replies with it (CASCADE) or forget which thread they were in
--      (SET NULL). The trigger below checks the id instead, at insert.
--   2. A BEFORE INSERT OR UPDATE OF parent_id trigger on each table that
--        - refuses a parent on another post or photo (a crafted request, never the app),
--        - flattens a reply to a reply onto that reply's own parent, so a thread is one level,
--        - refuses a reply to someone blocked either way, the rule the read policies already
--          apply to seeing their comments at all,
--        - and turns a parent that no longer exists (deleted while the reply was being typed)
--          into a top-level comment rather than refusing it: the text still names who it was for.
--   3. A one-time link of replies written before this, from their leading "@name", to that
--      person's latest earlier comment on the same post or photo. Section 3, separable.
--
-- Read access needs no change: the policies are row filters, and the new column is covered by the
-- tables' existing grants to authenticated. No UPDATE policy exists on either table, so a client
-- cannot move a comment between threads after the fact.
--
-- Verify after applying:
--   SELECT count(*) FROM public.post_comments  WHERE parent_id IS NOT NULL;   -- the linked replies
--   SELECT count(*) FROM public.photo_comments WHERE parent_id IS NOT NULL;
--   SELECT count(*) FROM public.post_comments c JOIN public.post_comments p ON p.id = c.parent_id
--   WHERE p.parent_id IS NOT NULL;                                             -- 0: one level only

-- ---------------------------------------------------------------------------------------------
-- 1. The column
-- ---------------------------------------------------------------------------------------------
ALTER TABLE public.post_comments  ADD COLUMN IF NOT EXISTS parent_id UUID;
ALTER TABLE public.photo_comments ADD COLUMN IF NOT EXISTS parent_id UUID;
CREATE INDEX IF NOT EXISTS post_comments_parent_idx  ON public.post_comments  (parent_id) WHERE parent_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS photo_comments_parent_idx ON public.photo_comments (parent_id) WHERE parent_id IS NOT NULL;

-- ---------------------------------------------------------------------------------------------
-- 2. The checks
-- ---------------------------------------------------------------------------------------------
-- SECURITY DEFINER so the parent is found whatever the inserting user's read policy says; the
-- block check below is what stands in for that policy.
CREATE OR REPLACE FUNCTION public.post_comment_thread_parent()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_post   UUID;
    v_author UUID;
    v_parent UUID;
BEGIN
    IF NEW.parent_id IS NULL THEN
        RETURN NEW;
    END IF;
    SELECT post_id, user_id, parent_id INTO v_post, v_author, v_parent
    FROM public.post_comments WHERE id = NEW.parent_id;
    IF NOT FOUND THEN
        NEW.parent_id := NULL;
        RETURN NEW;
    END IF;
    IF v_post IS DISTINCT FROM NEW.post_id THEN
        RAISE EXCEPTION 'comment_parent_elsewhere' USING ERRCODE = '23514';
    END IF;
    IF public.is_blocked_either_way(NEW.user_id, v_author) THEN
        RAISE EXCEPTION 'comment_parent_blocked' USING ERRCODE = '42501';
    END IF;
    IF v_parent IS NOT NULL THEN
        NEW.parent_id := v_parent;
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.post_comment_thread_parent() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS post_comment_thread_parent_trigger ON public.post_comments;
CREATE TRIGGER post_comment_thread_parent_trigger
    BEFORE INSERT OR UPDATE OF parent_id ON public.post_comments
    FOR EACH ROW EXECUTE FUNCTION public.post_comment_thread_parent();

CREATE OR REPLACE FUNCTION public.photo_comment_thread_parent()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_photo  UUID;
    v_author UUID;
    v_parent UUID;
BEGIN
    IF NEW.parent_id IS NULL THEN
        RETURN NEW;
    END IF;
    SELECT photo_id, user_id, parent_id INTO v_photo, v_author, v_parent
    FROM public.photo_comments WHERE id = NEW.parent_id;
    IF NOT FOUND THEN
        NEW.parent_id := NULL;
        RETURN NEW;
    END IF;
    IF v_photo IS DISTINCT FROM NEW.photo_id THEN
        RAISE EXCEPTION 'comment_parent_elsewhere' USING ERRCODE = '23514';
    END IF;
    IF public.is_blocked_either_way(NEW.user_id, v_author) THEN
        RAISE EXCEPTION 'comment_parent_blocked' USING ERRCODE = '42501';
    END IF;
    IF v_parent IS NOT NULL THEN
        NEW.parent_id := v_parent;
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.photo_comment_thread_parent() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS photo_comment_thread_parent_trigger ON public.photo_comments;
CREATE TRIGGER photo_comment_thread_parent_trigger
    BEFORE INSERT OR UPDATE OF parent_id ON public.photo_comments
    FOR EACH ROW EXECUTE FUNCTION public.photo_comment_thread_parent();

-- ---------------------------------------------------------------------------------------------
-- 3. Replies written before threads
-- ---------------------------------------------------------------------------------------------
-- A comment still without a parent whose text opens with "@name", where that person (not the
-- comment's own author) commented earlier on the same post or photo, joins the thread of their
-- latest earlier comment. Oldest first, one row at a time, so a reply to an earlier reply finds
-- that reply already linked and the trigger flattens it onto the same thread. The name is read
-- the way the app reads a mention: letters, digits and underscores after the "@". Rerunnable: a
-- linked comment is never looked at again. A link the trigger refuses (a pair blocked since) is
-- skipped, and the rest carry on.
DO $$
DECLARE
    c RECORD;
    v_target UUID;
BEGIN
    FOR c IN
        SELECT id, post_id, user_id, created_at,
               lower(substring(body FROM '^@([[:alnum:]_]+)')) AS name
        FROM public.post_comments
        WHERE parent_id IS NULL AND body ~ '^@[[:alnum:]_]+'
        ORDER BY created_at, id
    LOOP
        SELECT p.id INTO v_target
        FROM public.post_comments p
        JOIN public.users u ON u.id = p.user_id
        WHERE p.post_id = c.post_id
          AND p.created_at < c.created_at
          AND p.user_id <> c.user_id
          AND lower(u.username) = c.name
        ORDER BY p.created_at DESC
        LIMIT 1;
        IF v_target IS NOT NULL THEN
            BEGIN
                UPDATE public.post_comments SET parent_id = v_target WHERE id = c.id;
            EXCEPTION WHEN OTHERS THEN
                NULL;   -- a pair blocked since: that reply stays where it was
            END;
        END IF;
    END LOOP;

    FOR c IN
        SELECT id, photo_id, user_id, created_at,
               lower(substring(body FROM '^@([[:alnum:]_]+)')) AS name
        FROM public.photo_comments
        WHERE parent_id IS NULL AND body ~ '^@[[:alnum:]_]+'
        ORDER BY created_at, id
    LOOP
        SELECT p.id INTO v_target
        FROM public.photo_comments p
        JOIN public.users u ON u.id = p.user_id
        WHERE p.photo_id = c.photo_id
          AND p.created_at < c.created_at
          AND p.user_id <> c.user_id
          AND lower(u.username) = c.name
        ORDER BY p.created_at DESC
        LIMIT 1;
        IF v_target IS NOT NULL THEN
            BEGIN
                UPDATE public.photo_comments SET parent_id = v_target WHERE id = c.id;
            EXCEPTION WHEN OTHERS THEN
                NULL;   -- a pair blocked since: that reply stays where it was
            END;
        END IF;
    END LOOP;
END;
$$;

-- ============================================================
-- 2026-11-14_17_month_boxes.sql
-- ============================================================
-- FLIM 1.7, production step 1 of 2: putting shots away and choosing a box's cover (Blend 4, 12b).
-- APPLIED to production 2026-11-14 by the owner (verified: column, table, function, visibility).
--
-- ADDITIVE and safe for 1.6: a new column that defaults to false, a table only 1.7 writes, and
-- post_visible_to taught to skip put-away posts (none exist until 1.7 puts one away). Apply any
-- time BEFORE 1.7 is released, so 1.7's first reads of posts.put_away never hit a missing column.
-- Already on FLIM Dev as supabase/migrations-v2/2026-10-30 (sections 2 to 3) and 2026-10-30b.
-- Then append to supabase/schema.sql and move into supabase/migrations/ with the date applied.

-- A post you put away stays on your page and leaves everyone else's.
ALTER TABLE public.posts ADD COLUMN IF NOT EXISTS put_away BOOLEAN NOT NULL DEFAULT FALSE;
GRANT UPDATE (put_away) ON public.posts TO authenticated;

-- Production's body (2026-09-13_followers_only_reads) plus two things: the author always sees
-- their own posts, and a put-away post is seen by nobody else, tags included. Every feed, page
-- and month read already goes through this.
CREATE OR REPLACE FUNCTION public.post_visible_to(p_viewer UUID, p_post_id UUID, p_author UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_viewer = p_author
        OR (NOT COALESCE((SELECT po.put_away FROM public.posts po WHERE po.id = p_post_id), FALSE)
            AND (public.can_see_posts_of(p_viewer, p_author)
                 OR EXISTS (SELECT 1 FROM public.post_tags t WHERE t.post_id = p_post_id AND t.tagged_user_id = p_viewer)));
$$;
REVOKE ALL ON FUNCTION public.post_visible_to(UUID, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_visible_to(UUID, UUID, UUID) TO authenticated;

-- A month's box: its chosen cover. Readable by anyone who can see the owner's posts.
CREATE TABLE IF NOT EXISTS public.month_boxes (
    user_id        UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    month_start    DATE NOT NULL,
    cover_photo_id UUID REFERENCES public.photos(id) ON DELETE SET NULL,
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (user_id, month_start)
);
ALTER TABLE public.month_boxes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.month_boxes FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.month_boxes TO authenticated;
DROP POLICY IF EXISTS "month_boxes: readable by friends" ON public.month_boxes;
CREATE POLICY "month_boxes: readable by friends"
    ON public.month_boxes FOR SELECT TO authenticated
    USING (public.can_see_posts_of(auth.uid(), user_id));
DROP POLICY IF EXISTS "month_boxes: own" ON public.month_boxes;
CREATE POLICY "month_boxes: own"
    ON public.month_boxes FOR ALL TO authenticated
    USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

-- Each boxed month's chosen cover the caller may see: a cover that was put away, hidden or
-- blocked falls back to the month's own on the client.
CREATE OR REPLACE FUNCTION public.month_box_covers(p_user UUID)
RETURNS TABLE (month_start DATE, cover_path TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT b.month_start, COALESCE(po.thumb_path, po.feed_path, po.storage_path)
    FROM public.month_boxes b
    JOIN LATERAL (
        SELECT p.* FROM public.posts p
        WHERE p.photo_id = b.cover_photo_id AND p.user_id = b.user_id AND NOT p.hidden
        ORDER BY p.created_at DESC LIMIT 1
    ) po ON TRUE
    WHERE b.user_id = p_user
      AND auth.uid() IS NOT NULL
      AND NOT public.is_blocked_either_way(auth.uid(), p_user)
      AND public.post_visible_to(auth.uid(), po.id, po.user_id);
$$;
REVOKE ALL ON FUNCTION public.month_box_covers(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.month_box_covers(UUID) TO authenticated;

-- ===========================================================================
-- 2026-11-15_17_review_fixes.sql (FLIM 1.7 step 1b, applied to production 2026-11-15)
-- ===========================================================================
-- FLIM 1.7, production step 1b: the nightly review's fixes to step 1 (2026-11-15). ADDITIVE and
-- safe for 1.6: it only reads put_away, which nothing sets before 1.7, and narrows a cover read
-- only 1.7 makes. Apply any time; step 1 (01_month_boxes.sql) is already on production.
-- Then append to supabase/schema.sql and move into supabase/migrations/ with the date applied.

-- 1. A put-away post leaves Spotlight too. "Put-away shots stay yours" held everywhere except the
--    Spotlight read path: the posts and storage policies OR in spotlight_post_public, which never
--    read put_away, so a chosen frame put away later stayed readable by every signed-in user.
--    Production's body (2026-09-25_spotlight_hardening) plus the put_away test on the published
--    branch; the owner's own review branch is unchanged.
CREATE OR REPLACE FUNCTION public.spotlight_post_public(p_post_id UUID, p_viewer UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_viewer IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.spotlight_entries e
        WHERE e.post_id = p_post_id
          AND e.removed_at IS NULL
          AND (
                (e.chosen_at IS NOT NULL
                 AND NOT COALESCE((SELECT po.put_away FROM public.posts po WHERE po.id = e.post_id), FALSE)
                 AND EXISTS (SELECT 1 FROM public.spotlight_weeks w
                             WHERE w.week_key = e.week_key AND w.published_at IS NOT NULL))
             OR (p_viewer = auth.uid() AND public.is_owner(p_viewer))
          )
    );
$$;
REVOKE ALL ON FUNCTION public.spotlight_post_public(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.spotlight_post_public(UUID, UUID) TO authenticated;

--    And the strip, the past weeks and a person's shelf skip it for everyone but its author.
--    Production's body (schema.sql's last definition) plus that one line.
CREATE OR REPLACE FUNCTION public._spotlight_weeks_for(p_user_id UUID, p_before DATE, p_limit INT)
RETURNS TABLE (week_key DATE, published_at TIMESTAMPTZ, frames JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT w.week_key, w.published_at, f.frames
    FROM public.spotlight_weeks w
    CROSS JOIN LATERAL (
        SELECT jsonb_agg(jsonb_build_object(
                   'post_id',         e.post_id,
                   'photo_id',        po.photo_id,
                   'user_id',         e.user_id,
                   'username',        u.username,
                   'display_name',    u.display_name,
                   'avatar_path',     u.avatar_path,
                   'thumb_path',      po.thumb_path,
                   'feed_path',       po.feed_path,
                   'storage_path',    po.storage_path,
                   'post_created_at', po.created_at,
                   'chosen_at',       e.chosen_at
               ) ORDER BY e.chosen_at, e.post_id) AS frames
        FROM public.spotlight_entries e
        JOIN public.posts po ON po.id = e.post_id
        JOIN public.users u ON u.id = e.user_id
        WHERE e.week_key = w.week_key
          AND e.chosen_at IS NOT NULL
          AND e.removed_at IS NULL
          AND (p_user_id IS NULL OR e.user_id = p_user_id)
          AND NOT po.hidden
          AND (NOT po.put_away OR po.user_id = auth.uid())
          AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
          AND NOT public.is_blocked_either_way(auth.uid(), po.user_id)
          AND public.covered_post_visible(auth.uid(), po.user_id, po.created_at)
    ) f
    WHERE auth.uid() IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (p_before IS NULL OR w.week_key < p_before)
      AND f.frames IS NOT NULL
    ORDER BY w.week_key DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 12), 1), 52);
$$;
REVOKE ALL ON FUNCTION public._spotlight_weeks_for(UUID, DATE, INT) FROM PUBLIC, anon, authenticated;

-- 2. A box's chosen cover, only when the caller may actually see its post, covered windows
--    included: it skipped covered_post_visible, handing a covered post's path to a friend the
--    storage policy then refused. (One post per person per photo, posts_user_id_photo_id_key, so
--    the lateral finds at most one row.)
CREATE OR REPLACE FUNCTION public.month_box_covers(p_user UUID)
RETURNS TABLE (month_start DATE, cover_path TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT b.month_start, COALESCE(po.thumb_path, po.feed_path, po.storage_path)
    FROM public.month_boxes b
    JOIN LATERAL (
        SELECT p.* FROM public.posts p
        WHERE p.photo_id = b.cover_photo_id AND p.user_id = b.user_id AND NOT p.hidden
          AND public.post_visible_to(auth.uid(), p.id, p.user_id)
          AND public.covered_post_visible(auth.uid(), p.user_id, p.created_at)
        ORDER BY p.created_at DESC LIMIT 1
    ) po ON TRUE
    WHERE b.user_id = p_user
      AND auth.uid() IS NOT NULL
      AND NOT public.is_blocked_either_way(auth.uid(), p_user);
$$;
REVOKE ALL ON FUNCTION public.month_box_covers(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.month_box_covers(UUID) TO authenticated;

-- ===========================================================================
-- 2026-11-21_17_mutual_friends.sql (FLIM 1.7 step 2, applied to production 2026-11-21)
-- ===========================================================================
-- FLIM 1.7, production step 2 of 2: friends by request. NOT additive.
--
-- A friend is someone you follow who follows you back; following someone who doesn't follow
-- you is asking to be friends, and until they do, neither sees the other's posts (tags aside).
-- Every existing one-way follow becomes a request (61 of 969 on 2026-11-13).
--
-- ORDER (owner, 2026-11-14): 1.7 live on the App Store, THEN app_release_gate.minimum_version
-- set to '1.7' so every 1.6 install must update, THEN this. 1.6 would show a Follow button that
-- no longer shows anyone's posts. Never before the minimum version is raised.
-- APPLIED to production 2026-11-21 (from supabase/release-1.7/02_mutual_friends.sql), after 1.7
-- went live and minimum_version became '1.7', with FRIENDS_MUTUAL=1 set the same minute.
-- Already on FLIM Dev as section 1 of supabase/migrations-v2/2026-10-30.
-- THE SAME DAY IT IS APPLIED: append this file to supabase/schema.sql and move it into
-- supabase/migrations/ with the date, or a fresh bootstrap keeps the one-way can_see_posts_of
-- while production is mutual (nightly review, 2026-11-15).

CREATE OR REPLACE FUNCTION public.can_see_posts_of(p_viewer UUID, p_author UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p_viewer IS NOT NULL AND (
        p_viewer = p_author
        OR (EXISTS (SELECT 1 FROM public.follows f WHERE f.follower_id = p_viewer AND f.following_id = p_author)
            AND EXISTS (SELECT 1 FROM public.follows f WHERE f.follower_id = p_author AND f.following_id = p_viewer))
    );
$$;
REVOKE ALL ON FUNCTION public.can_see_posts_of(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_see_posts_of(UUID, UUID) TO authenticated;

-- ===========================================================================
-- 2026-11-22_171_seals.sql (FLIM 1.7.1 seals, applied to production 2026-11-22, not FLIM Dev)
-- ===========================================================================
-- FLIM 1.7.1: seals (docs/SEALS_1_7_1.md, section 4). APPLIED to production 2026-11-22; not applied to FLIM Dev.
--
-- Apply BEFORE the 1.7.1 build reaches testers (the app falls back to no progress if the RPC is
-- missing, so applying early is safe). Safe for 1.7.0 clients: it adds two functions, keeps
-- mark_own_badges_seen() unchanged, and changes only which of an account's own seals comes
-- first when it has never chosen one (section 4). Rerunnable.
--
-- 1. _ratchet_badges: Good Company becomes TEN FRIENDS. Re-issued in full from production's body
--    (identical to schema.sql's 2026-10-01 definition, checked 2026-11-22) with only the
--    good_company block and its comment changed. The ratchet never deletes a row, so everyone who
--    holds Good Company today keeps it.
-- 2. own_seal_progress(): progress toward every seal the caller has not earned yet.
-- 3. mark_own_badge_seen(p_badge_id): marks one seal seen (the sheet clears one red dot per card).
-- 4. _resolve_effective_displayed_badges: the automatic default ("rarest") sorts by tier first,
--    then fewest holders, then newest, as the 1.7.1 page seal is specified.

-- 1. Good Company: ten friends. ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._ratchet_badges(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    -- first_light: their first frame ever, full stop.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'first_light', MIN(p.taken_at)
    FROM public.photos p
    WHERE p.user_id = p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_roll: shot into the roll on both sides of its halfway point, on a
    -- roll that actually developed.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'full_roll', MIN(agg.earned_at)
    FROM (
        SELECT
            BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
            MIN(p.taken_at) FILTER (WHERE p.taken_at >= r.created_at + INTERVAL '6 hours') AS earned_at
        FROM public.rolls r
        JOIN public.photos p ON p.roll_id = r.id AND p.user_id = p_user_id
        WHERE public.is_roll_developed(r.id)
        GROUP BY r.id, r.created_at
    ) agg
    WHERE agg.shot_early AND agg.earned_at IS NOT NULL
    HAVING MIN(agg.earned_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- darkroom: had a perfect reveal-opening streak at some point, across
    -- every developed roll they were ever a member of. Frozen the instant
    -- this INSERT first lands -- a later skipped reveal no longer removes it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'darkroom', MAX(v.viewed_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    LEFT JOIN public.roll_reveal_views v
        ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
    WHERE rm.user_id = p_user_id
      AND public.is_roll_developed(r.id)
    HAVING COUNT(r.id) > 0 AND COUNT(r.id) = COUNT(v.viewed_at)
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- founding_100: signup_ordinal <= 100. earned_at = the account's own
    -- created_at (the ordinal was decided at signup), never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT u.id, 'founding_100', u.created_at
    FROM public.users u
    WHERE u.id = p_user_id
      -- 2026-10-01: a seat is a member NUMBER, nothing else. Until today an account hidden from
      -- discovery took no seat, which was how the App Review login was kept out; since
      -- 2026-09-29 that login has no number at all, so the hidden test is gone. Hiding a real
      -- person from suggestions (the dashboard can now) must not move anyone's Founding rank.
      -- 2026-09-29: an account with no number (the review login, which no longer takes one)
      -- never earns it. Without this line a NULL ordinal counts nobody ahead of it, so the
      -- rank test below would read 0 and pass.
      AND u.signup_ordinal IS NOT NULL
      AND (SELECT count(*) FROM public.users x
           WHERE x.signup_ordinal IS NOT NULL AND x.signup_ordinal <= u.signup_ordinal) <= 100
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- first_in: first to open a roll's reveal, on a roll with >= 2 MEMBERS
    -- (an empty race beats no one). Ranked with a deterministic tiebreak so
    -- this is stable forever once earned.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    )
    SELECT p_user_id, 'first_in', MIN(r.viewed_at)
    FROM ranked r
    JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
    WHERE r.user_id = p_user_id AND r.rn = 1
    HAVING MIN(r.viewed_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- roll_maker: created a roll that went on to hold at least one photo
    -- from anyone. The photo requirement keeps this from being farmable by
    -- creating and abandoning empty rolls.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'roll_maker', MIN(r.created_at)
    FROM public.rolls r
    WHERE r.created_by = p_user_id
      AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id)
    HAVING MIN(r.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- brought_someone: someone signed up using this user's invite code.
    -- Records only that it happened and when (u.created_at), never who.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'brought_someone', MIN(u.created_at)
    FROM public.allowed_emails ae
    JOIN public.users u ON lower(u.email) = ae.email
    WHERE ae.note = 'invited_by:' || p_user_id::text
    HAVING MIN(u.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- joined_in: joined a roll (roll_members) that somebody ELSE created.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'joined_in', MIN(rm.joined_at)
    FROM public.roll_members rm
    JOIN public.rolls r ON r.id = rm.roll_id
    WHERE rm.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(rm.joined_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chipped_in: shot at least one photo into a roll they did not create.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chipped_in', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.rolls r ON r.id = p.roll_id
    WHERE p.user_id = p_user_id
      AND r.created_by <> p_user_id
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- shared: posted a frame to the feed, full stop. earned_at is the
    -- honest global first posts.created_at; the covered-post gate is
    -- applied at READ time by profile_badges, not here.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'shared', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- well_met: somebody ELSE reacted to one of their photos. Excludes
    -- self-reactions. Deliberately photo_reactions (not post_reactions) ,
    -- see five_more_badges.sql's header for the full reasoning.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'well_met', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE p.user_id = p_user_id
      AND pr.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_house: a roll reaches >= 5 DISTINCT CONTRIBUTORS, and this user
    -- is one of them. See five_more_badges.sql's own comment for the full
    -- >= vs = reasoning and the shared-earned_at behaviour.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 5
    )
    SELECT p_user_id, 'full_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- front_row -- NEW. See PART 1's matching block for the full comment.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT roll_id, user_id, viewed_at,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY viewed_at ASC, user_id ASC) AS rn
        FROM public.roll_reveal_views
    ), qualifying_rolls AS (
        SELECT roll_id FROM public.roll_members GROUP BY roll_id HAVING COUNT(*) >= 2
    ), my_wins AS (
        SELECT r.roll_id, r.viewed_at,
               ROW_NUMBER() OVER (ORDER BY r.viewed_at ASC, r.roll_id ASC) AS frn
        FROM ranked r
        JOIN qualifying_rolls qr ON qr.roll_id = r.roll_id
        WHERE r.user_id = p_user_id AND r.rn = 1
    )
    SELECT p_user_id, 'front_row', viewed_at
    FROM my_wins
    WHERE frn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- packed_house -- NEW. Identical to full_house above, rn = 10 not 5.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH roll_contributors AS (
        SELECT p.roll_id, p.user_id AS contributor_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        WHERE p.roll_id IS NOT NULL
        GROUP BY p.roll_id, p.user_id
    ), ranked AS (
        SELECT roll_id, contributor_id, first_shot,
               ROW_NUMBER() OVER (PARTITION BY roll_id ORDER BY first_shot ASC, contributor_id ASC) AS rn
        FROM roll_contributors
    ), roll_threshold AS (
        SELECT roll_id, first_shot AS threshold_at
        FROM ranked
        WHERE rn = 10
    )
    SELECT p_user_id, 'packed_house', MIN(rt.threshold_at)
    FROM roll_threshold rt
    JOIN ranked me ON me.roll_id = rt.roll_id AND me.contributor_id = p_user_id
    HAVING MIN(rt.threshold_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- patron -- NEW. Identical lineage join to brought_someone above, rn = 5
    -- over this caller's own invitees ordered by their own created_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'patron', created_at
    FROM ranked
    WHERE rn = 5
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- cover_to_cover: ten rolls you shot into before they developed.
    -- REWRITTEN (2026-08-18_cover_to_cover_ten_rolls.sql). It used to mean
    -- "every developed roll you were ever a member of contains a photo of
    -- yours", which had the floor at ONE roll and turned out to be trivial:
    -- of its first five holders, three earned it by joining a single roll
    -- and shooting into it. It was also unearnable forever after one miss,
    -- because the missed roll counts against you permanently -- easy for a
    -- brand-new account and impossible for an engaged one, which is exactly
    -- backwards. Cumulative counting fixes both: it always progresses, one
    -- skipped roll never poisons it, and ten is real work.
    -- Same rank-the-nth shape as every other threshold badge here, so a
    -- later eleventh roll can never displace the recorded earned_at.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH mine AS (
        SELECT p.roll_id, MIN(p.taken_at) AS first_shot
        FROM public.photos p
        JOIN public.rolls r ON r.id = p.roll_id
        WHERE p.user_id = p_user_id
          AND public.is_roll_developed(r.id)
        GROUP BY p.roll_id
    ), ranked AS (
        SELECT first_shot,
               ROW_NUMBER() OVER (ORDER BY first_shot ASC, roll_id ASC) AS rn
        FROM mine
    )
    SELECT p_user_id, 'cover_to_cover', first_shot
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- kept_one -- NEW. See PART 1's matching block for what "developed but
    -- never shared" means here and why develops_at (not is_developed) is
    -- the condition.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH kept AS (
        SELECT p.taken_at, p.id,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
          AND p.develops_at <= now()
          AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id)
    )
    SELECT p_user_id, 'kept_one', taken_at
    FROM kept
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- regular -- NEW. Seven distinct app_open days. Not retroactive; see
    -- this file's header.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH days AS (
        SELECT DISTINCT day
        FROM public.usage_events
        WHERE user_id = p_user_id AND event = 'app_open'
    ), ranked AS (
        SELECT day, ROW_NUMBER() OVER (ORDER BY day ASC) AS rn
        FROM days
    )
    SELECT p_user_id, 'regular', day::timestamptz
    FROM ranked
    WHERE rn = 7
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- one_year: a year old, AND still shooting.
    -- Was pure tenure: "now() >= created_at + 1 year", nothing else. That made
    -- it the only badge in the catalogue reachable by doing nothing, which is
    -- survivable at silver and wrong at gold -- and 14 of 48 accounts have never
    -- shot a single frame, so the first cohort to reach a passive gold badge
    -- would have been mostly dormant accounts collecting a medal for existing.
    --
    -- Now it needs a frame taken ON OR AFTER the first anniversary. Monotonic
    -- like everything else here: once true it stays true, and it is never
    -- blocked -- miss your anniversary week and any later frame still earns it,
    -- unlike a "shot during month twelve" window which would shut forever.
    -- earned_at is that qualifying frame, the honest instant both halves became
    -- true, never now().
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'one_year', MIN(p.taken_at)
    FROM public.photos p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.user_id = p_user_id
      AND p.taken_at >= u.created_at + INTERVAL '1 year'
    HAVING MIN(p.taken_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- open_door -- NEW. Same lineage join as patron/brought_someone, rn = 10.
    -- Ten is chosen off real numbers, not a round figure: the top inviter in
    -- production has 24 joined invitees and the next has 9, so ten is held by
    -- exactly one account today with a second one invite away. Twenty would
    -- have sat empty for years.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH invitees AS (
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || p_user_id::text
    ), ranked AS (
        SELECT created_at,
               ROW_NUMBER() OVER (ORDER BY created_at ASC, invitee_id ASC) AS rn
        FROM invitees
    )
    SELECT p_user_id, 'open_door', created_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- chimed_in -- NEW. Reacted to SOMEBODY ELSE'S photo. The mirror of
    -- well_met, which fires when someone reacts to yours: one rewards being
    -- seen, this one rewards looking.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'chimed_in', MIN(pr.created_at)
    FROM public.photo_reactions pr
    JOIN public.photos p ON p.id = pr.photo_id
    WHERE pr.user_id = p_user_id
      AND p.user_id <> p_user_id
    HAVING MIN(pr.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- in_frame -- NEW. Somebody tagged you in a photo. Nothing you can do to
    -- cause it, which is the point: it marks being part of someone's roll.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'in_frame', MIN(pt.created_at)
    FROM public.post_tags pt
    WHERE pt.tagged_user_id = p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotter -- NEW. You tagged someone else in one of your own posts.
    -- Self-tags excluded, or this would fire for anyone who tapped their own
    -- face once.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotter', MIN(pt.created_at)
    FROM public.post_tags pt
    JOIN public.posts po ON po.id = pt.post_id
    WHERE po.user_id = p_user_id
      AND pt.tagged_user_id <> p_user_id
    HAVING MIN(pt.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- said_it -- NEW. Wrote a caption. Reads posts.caption, NOT photos.caption:
    -- both columns exist, but a caption is typed when a frame is posted, so
    -- photos.caption holds 0 rows in production against posts.caption's 47.
    -- Written against photos first, which made the badge unearnable by anyone
    -- -- caught because the backfill granted it to nobody at all.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'said_it', MIN(po.created_at)
    FROM public.posts po
    WHERE po.user_id = p_user_id
      AND po.caption IS NOT NULL
      AND btrim(po.caption) <> ''
    HAVING MIN(po.created_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- ten_frames -- NEW. The tenth frame ever shot, ranked so earned_at pins to
    -- that frame and a later eleventh can never move it.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT p.taken_at,
               ROW_NUMBER() OVER (ORDER BY p.taken_at ASC, p.id ASC) AS rn
        FROM public.photos p
        WHERE p.user_id = p_user_id
    )
    SELECT p_user_id, 'ten_frames', taken_at
    FROM ranked
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- good_company: TEN FRIENDS (2026-11-22, 1.7.1). A friend is someone you follow who follows
    -- you back, the same both-directions test can_see_posts_of has used since 1.7. Was "ten
    -- people follow you" (2026-08-18_good_company_ten.sql), which stopped meaning anything once
    -- 1.7 turned a one-way follow into a request: it rewarded requests nobody had answered.
    -- earned_at is the moment the tenth friendship formed, the later of its two follow rows,
    -- ranked so an eleventh can never move it. A pair with no timestamp on either row (none
    -- exist; follows.created_at defaults to now()) is skipped rather than inserting a NULL
    -- earned_at, and own_seal_progress counts friends with the same test. Unfollowing later never
    -- takes it away: nothing here deletes a row. Index path: follows_follower_idx for my rows,
    -- the follows primary key (follower_id, following_id) for each one back.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH friends AS (
        SELECT mine.following_id AS friend_id,
               GREATEST(mine.created_at, back.created_at) AS formed_at
        FROM public.follows mine
        JOIN public.follows back
            ON back.follower_id = mine.following_id AND back.following_id = mine.follower_id
        WHERE mine.follower_id = p_user_id
          AND GREATEST(mine.created_at, back.created_at) IS NOT NULL
    ), ranked_friends AS (
        SELECT formed_at,
               ROW_NUMBER() OVER (ORDER BY formed_at ASC, friend_id ASC) AS rn
        FROM friends
    )
    SELECT p_user_id, 'good_company', formed_at
    FROM ranked_friends
    WHERE rn = 10
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- spotlight (2026-09-25): a frame of theirs chosen and published in Spotlight. earned_at is
    -- the week's publish time. A frame taken out after publish still counts (the badge stays);
    -- one removed before publish never went out, so it does not. publish_spotlight_week runs
    -- this for each chosen person inside its own transaction.
    -- Hardening (2026-09-25): a hidden photo or a covered post never earns it, the same rule
    -- publish_spotlight_week counts by.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    SELECT p_user_id, 'spotlight', MIN(w.published_at)
    FROM public.spotlight_entries e
    JOIN public.spotlight_weeks w ON w.week_key = e.week_key
    JOIN public.posts po ON po.id = e.post_id
    WHERE e.user_id = p_user_id
      AND e.chosen_at IS NOT NULL
      AND w.published_at IS NOT NULL
      AND (e.removed_at IS NULL OR e.removed_at >= w.published_at)
      AND NOT po.hidden
      AND NOT EXISTS (SELECT 1 FROM public.photos ph WHERE ph.id = po.photo_id AND ph.hidden)
      AND NOT public.post_is_covered(po.user_id, po.created_at)
    HAVING MIN(w.published_at) IS NOT NULL
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- recruiter (2026-09-29): three people who joined through this user, however they came in
    -- (the same 'invited_by:<uuid>' lineage as brought_someone, patron and open_door: a personal,
    -- campaign or roll code), are still shooting a month in: the account is at least 30 days old
    -- and took a frame on or after its 30th day. earned_at is the frame that made the third one
    -- count, ranked so a fourth can never move it and a later quiet spell can never take it away.
    -- Index path: allowed_emails_note_idx, users_email_lower_idx, then the photos (user_id,
    -- taken_at) index for the first late frame.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH qualifying AS (
        SELECT u.id AS invitee_id, late.taken_at AS qualified_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        CROSS JOIN LATERAL (
            SELECT p.taken_at
            FROM public.photos p
            WHERE p.user_id = u.id
              AND p.taken_at >= u.created_at + INTERVAL '30 days'
            ORDER BY p.taken_at ASC
            LIMIT 1
        ) late
        WHERE ae.note = 'invited_by:' || p_user_id::text
          AND u.id <> p_user_id
          AND u.created_at <= now() - INTERVAL '30 days'
    ), ranked AS (
        SELECT qualified_at,
               ROW_NUMBER() OVER (ORDER BY qualified_at ASC, invitee_id ASC) AS rn
        FROM qualifying
    )
    SELECT p_user_id, 'recruiter', qualified_at
    FROM ranked
    WHERE rn = 3
    ON CONFLICT (user_id, badge_id) DO NOTHING;

    -- full_set: TWENTY other badge ids, LAST.
    -- Was ten, which the catalogue outgrew: adding seven badges in one day took
    -- its holders from 3 to 9 without anyone doing anything, because a fixed
    -- count gets easier every time the catalogue grows. Twenty is 80% of the 25
    -- a normal account can actually obtain (the other four are hand-granted or
    -- the closed founding window), so it reads as "you have nearly everything"
    -- rather than "you have a third of it".
    -- Still must run after every predicate above in this same pass: it is the
    -- only one that reads the ledger it writes to. WHERE badge_id NOT IN
    -- ('full_set', ...) is the explicit cannot-count-itself guarantee, and keeps the
    -- editorial spotlight badge and the owner-awarded feedback and bug_catcher (2026-09-29)
    -- out of a count meant to be reached by effort.
    INSERT INTO public.earned_badges (user_id, badge_id, earned_at)
    WITH ranked AS (
        SELECT eb.earned_at,
               ROW_NUMBER() OVER (ORDER BY eb.earned_at ASC, eb.badge_id ASC) AS rn
        FROM public.earned_badges eb
        WHERE eb.user_id = p_user_id
          AND eb.badge_id NOT IN ('full_set', 'spotlight', 'feedback', 'bug_catcher')
    )
    SELECT p_user_id, 'full_set', earned_at
    FROM ranked
    WHERE rn = 20
    ON CONFLICT (user_id, badge_id) DO NOTHING;
END;
$function$;
REVOKE ALL ON FUNCTION public._ratchet_badges(UUID) FROM PUBLIC, anon, authenticated;

-- 2. own_seal_progress(): how close the caller is to every seal they have not earned yet. ---------
--    One row per earnable seal that has a progress form (docs/SEALS_1_7_1.md section 2) and is
--    not in the caller's earned_badges. Zero arguments, pinned to auth.uid(), like every other
--    "own" badge function: nobody can read anyone else's progress.
--
--    It ratchets first, the same call refresh_own_badges makes, so the rows are read after
--    everything already true has been recorded. That is what makes "earned exactly when current
--    reaches target" hold: every count below is the predicate of the matching _ratchet_badges
--    block with the rank-the-Nth step replaced by a count, so current >= target can only happen
--    for a seal the ratchet has just written, and that seal is filtered out. Calling this records
--    a newly earned seal (with seen_at NULL, so its red dot shows), exactly as refresh does.
--
--    Forms:
--      count          ten_frames 10, regular 7, good_company 10, front_row 5, cover_to_cover 10,
--                     kept_one 10, patron 5, open_door 10, recruiter 3, full_set 20
--      closest roll   full_house 5, packed_house 10: the most photographers (distinct people with
--                     a frame in it, the ratchet's roll_contributors) on any roll you shot into
--      all of them    darkroom: reveals opened / developed rolls you are a member of. No row
--                     until at least one of your rolls has developed (0 of 0 would read as done).
--      two steps      full_roll: 1 = shot into a developed roll in its first 6 hours, 2 = also
--                     shot into that same roll 6 hours or more after it was created.
--                     roll_maker: 1 = started a roll, 2 = one of your rolls holds a frame (anyone's).
--      date           one_year: due_at = the first anniversary of the account, current/target 0/0.
--    current is capped at target (it can only reach it for a seal written this call).
--
--    Cost: the ratchet (the same pass profile_badges runs on every page view) plus a handful of
--    per-user index lookups: photos_user_idx, photos_roll_user_idx, roll_members_user_idx, the
--    roll_reveal_views and follows primary keys, the usage_events primary key,
--    allowed_emails_note_idx and users_email_lower_idx.
CREATE OR REPLACE FUNCTION public.own_seal_progress()
RETURNS TABLE (badge_id TEXT, current INT, target INT, due_at TIMESTAMPTZ)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    v_me UUID := auth.uid();
BEGIN
    IF v_me IS NULL THEN
        RETURN;
    END IF;

    PERFORM public._ratchet_badges(v_me);

    RETURN QUERY
    WITH my_rolls AS (
        -- Rolls you shot into (photos.roll_id is a foreign key, so each one exists).
        SELECT DISTINCT p.roll_id
        FROM public.photos p
        WHERE p.user_id = v_me AND p.roll_id IS NOT NULL
    ), developed_rolls AS MATERIALIZED (
        -- is_roll_developed once per roll of yours (cover_to_cover and full_roll both use it),
        -- rather than once per row of rolls before the join.
        SELECT mr.roll_id
        FROM my_rolls mr
        WHERE public.is_roll_developed(mr.roll_id)
    ), invitees AS (
        -- The invite lineage brought_someone, patron, open_door and recruiter all read.
        SELECT u.id AS invitee_id, u.created_at
        FROM public.allowed_emails ae
        JOIN public.users u ON lower(u.email) = ae.email
        WHERE ae.note = 'invited_by:' || v_me::text
    ), closest AS (
        -- full_house / packed_house: earned when a roll you shot into has N contributors.
        SELECT COALESCE(MAX(c.photographers), 0)::int AS photographers
        FROM (
            SELECT COUNT(DISTINCT p.user_id) AS photographers
            FROM my_rolls mr
            JOIN public.photos p ON p.roll_id = mr.roll_id
            GROUP BY mr.roll_id
        ) c
    ), reveals AS (
        -- darkroom: COUNT(r.id) = COUNT(v.viewed_at) over developed rolls you are a member of.
        SELECT COUNT(v.viewed_at)::int AS opened, COUNT(*)::int AS counted
        FROM public.roll_members rm
        LEFT JOIN public.roll_reveal_views v
            ON v.roll_id = rm.roll_id AND v.user_id = rm.user_id
        WHERE rm.user_id = v_me
          AND public.is_roll_developed(rm.roll_id)
    ), full_roll_steps AS (
        -- full_roll: a developed roll with a frame of yours on both sides of created_at + 6h.
        SELECT CASE
                   WHEN COALESCE(BOOL_OR(agg.shot_early AND agg.shot_late), FALSE) THEN 2
                   WHEN COALESCE(BOOL_OR(agg.shot_early), FALSE) THEN 1
                   ELSE 0
               END AS done
        FROM (
            SELECT BOOL_OR(p.taken_at < r.created_at + INTERVAL '6 hours') AS shot_early,
                   BOOL_OR(p.taken_at >= r.created_at + INTERVAL '6 hours') AS shot_late
            FROM developed_rolls d
            JOIN public.rolls r ON r.id = d.roll_id
            JOIN public.photos p ON p.roll_id = r.id AND p.user_id = v_me
            GROUP BY r.id
        ) agg
    ), progress (badge_id, current, target, due_at) AS (
        SELECT 'ten_frames'::text,
               (SELECT COUNT(*) FROM public.photos p WHERE p.user_id = v_me)::int,
               10, NULL::timestamptz
        UNION ALL
        SELECT 'regular',
               (SELECT COUNT(DISTINCT ue.day) FROM public.usage_events ue
                WHERE ue.user_id = v_me AND ue.event = 'app_open')::int,
               7, NULL
        UNION ALL
        SELECT 'good_company',
               (SELECT COUNT(*)
                FROM public.follows mine
                JOIN public.follows back
                    ON back.follower_id = mine.following_id AND back.following_id = mine.follower_id
                WHERE mine.follower_id = v_me
                  AND GREATEST(mine.created_at, back.created_at) IS NOT NULL)::int,
               10, NULL
        UNION ALL
        -- front_row: rolls where you are rn = 1 by (viewed_at, user_id) and the roll has at
        -- least two members; "no earlier view" is that same rank without a whole-table window.
        SELECT 'front_row',
               (SELECT COUNT(*)
                FROM public.roll_reveal_views v
                WHERE v.user_id = v_me
                  AND NOT EXISTS (
                      SELECT 1 FROM public.roll_reveal_views o
                      WHERE o.roll_id = v.roll_id
                        AND (o.viewed_at < v.viewed_at
                             OR (o.viewed_at = v.viewed_at AND o.user_id < v.user_id)))
                  AND (SELECT COUNT(*) FROM public.roll_members m WHERE m.roll_id = v.roll_id) >= 2)::int,
               5, NULL
        UNION ALL
        SELECT 'full_house', (SELECT cl.photographers FROM closest cl), 5, NULL
        UNION ALL
        SELECT 'packed_house', (SELECT cl.photographers FROM closest cl), 10, NULL
        UNION ALL
        SELECT 'cover_to_cover',
               (SELECT COUNT(*) FROM developed_rolls)::int,
               10, NULL
        UNION ALL
        SELECT 'kept_one',
               (SELECT COUNT(*) FROM public.photos p
                WHERE p.user_id = v_me
                  AND p.develops_at <= now()
                  AND NOT EXISTS (SELECT 1 FROM public.posts po WHERE po.photo_id = p.id))::int,
               10, NULL
        UNION ALL
        SELECT 'patron', (SELECT COUNT(*) FROM invitees)::int, 5, NULL
        UNION ALL
        SELECT 'open_door', (SELECT COUNT(*) FROM invitees)::int, 10, NULL
        UNION ALL
        SELECT 'recruiter',
               (SELECT COUNT(*) FROM invitees i
                WHERE i.invitee_id <> v_me
                  AND i.created_at <= now() - INTERVAL '30 days'
                  AND EXISTS (SELECT 1 FROM public.photos p
                              WHERE p.user_id = i.invitee_id
                                AND p.taken_at >= i.created_at + INTERVAL '30 days'))::int,
               3, NULL
        UNION ALL
        SELECT 'darkroom', rv.opened, rv.counted, NULL
        FROM reveals rv
        WHERE rv.counted > 0
        UNION ALL
        SELECT 'full_roll', (SELECT fr.done FROM full_roll_steps fr), 2, NULL
        UNION ALL
        SELECT 'roll_maker',
               (SELECT CASE
                           WHEN EXISTS (SELECT 1 FROM public.rolls r
                                        WHERE r.created_by = v_me
                                          AND EXISTS (SELECT 1 FROM public.photos p WHERE p.roll_id = r.id))
                               THEN 2
                           WHEN EXISTS (SELECT 1 FROM public.rolls r WHERE r.created_by = v_me)
                               THEN 1
                           ELSE 0
                       END),
               2, NULL
        UNION ALL
        -- full_set: read after the ratchet, so it counts what it just wrote, with the same
        -- exclusions as its block.
        SELECT 'full_set',
               (SELECT COUNT(*) FROM public.earned_badges eb
                WHERE eb.user_id = v_me
                  AND eb.badge_id NOT IN ('full_set', 'spotlight', 'feedback', 'bug_catcher'))::int,
               20, NULL
        UNION ALL
        SELECT 'one_year', 0, 0, u.created_at + INTERVAL '1 year'
        FROM public.users u
        WHERE u.id = v_me AND u.created_at IS NOT NULL
    )
    SELECT pr.badge_id, LEAST(pr.current, pr.target), pr.target, pr.due_at
    FROM progress pr
    WHERE NOT EXISTS (
        SELECT 1 FROM public.earned_badges eb
        WHERE eb.user_id = v_me AND eb.badge_id = pr.badge_id
    )
    ORDER BY pr.badge_id;
END;
$$;
REVOKE ALL ON FUNCTION public.own_seal_progress() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.own_seal_progress() TO authenticated;

-- 3. mark_own_badge_seen(p_badge_id): one seal's red dot, cleared when its card opens. ------------
--    Same posture as mark_own_badges_seen() (which stays, unchanged, for 1.7.0): pinned to
--    auth.uid(), so a caller can only ever mark their own row. An id the caller does not hold,
--    or NULL, matches nothing and does nothing.
CREATE OR REPLACE FUNCTION public.mark_own_badge_seen(p_badge_id TEXT)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    UPDATE public.earned_badges
    SET seen_at = now()
    WHERE user_id = auth.uid()
      AND badge_id = p_badge_id
      AND seen_at IS NULL;
$$;
REVOKE ALL ON FUNCTION public.mark_own_badge_seen(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_own_badge_seen(TEXT) TO authenticated;

-- 4. The automatic default: tier first, then fewest holders, then newest. -------------------------
--    With no choice made (displayed_badges NULL), this used to pin founder, founding_crew and
--    founding_100 first and sort everything else by fewest holders then OLDEST earned_at, with no
--    notion of tier: a rare accent seal beat a common gold one. 1.7.1 shows one seal, specified as
--    "your rarest: tier first, then fewest holders, then newest", and 1.7.0 already shows the
--    front of this list, so both read the same order from here.
--    tier_rank mirrors ProfileBadgeKind.tier (Flim/Models/ProfileIdentity.swift): the founding
--    rung keeps its fixed ladder (founder, founding_crew, founding_100), then gold, silver,
--    bronze, accent; an id added later without a line here sorts last until it gets one.
--    Re-tier a seal in Swift and here together. An explicit choice is unchanged: stored order,
--    never re-sorted, so a chosen seal is always the first row (unless it is a covered 'shared',
--    which a stranger never sees). Same signature and return shape.
CREATE OR REPLACE FUNCTION public._resolve_effective_displayed_badges(p_profile_id UUID, p_viewer UUID)
RETURNS TABLE (badge_id TEXT, earned_at TIMESTAMPTZ)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_selection TEXT[];
BEGIN
    SELECT u.displayed_badges INTO v_selection
    FROM public.users u
    WHERE u.id = p_profile_id;

    IF v_selection IS NULL THEN
        RETURN QUERY
        SELECT c.badge_id, c.earned_at
        FROM (
            SELECT eb.badge_id, eb.earned_at,
                   CASE
                       WHEN eb.badge_id = 'founder'       THEN 0
                       WHEN eb.badge_id = 'founding_crew' THEN 1
                       WHEN eb.badge_id = 'founding_100'  THEN 2
                       WHEN eb.badge_id IN ('full_set', 'front_row', 'packed_house', 'cover_to_cover',
                                            'open_door', 'one_year', 'spotlight') THEN 3
                       WHEN eb.badge_id IN ('patron', 'darkroom', 'first_in', 'kept_one', 'regular',
                                            'recruiter', 'feedback', 'bug_catcher') THEN 4
                       WHEN eb.badge_id IN ('full_roll', 'roll_maker', 'brought_someone', 'well_met',
                                            'full_house', 'spotter', 'in_frame', 'good_company') THEN 5
                       WHEN eb.badge_id IN ('first_light', 'shared', 'joined_in', 'chipped_in',
                                            'chimed_in', 'said_it', 'ten_frames') THEN 6
                       ELSE 7
                   END AS tier_rank,
                   rarity.holder_count
            FROM public.earned_badges eb
            JOIN (
                SELECT eb2.badge_id, COUNT(DISTINCT eb2.user_id) AS holder_count
                FROM public.earned_badges eb2
                GROUP BY eb2.badge_id
            ) rarity ON rarity.badge_id = eb.badge_id
            WHERE eb.user_id = p_profile_id
              AND (
                  eb.badge_id <> 'shared'
                  OR public.covered_post_visible(p_viewer, p_profile_id, eb.earned_at)
              )
        ) c
        ORDER BY c.tier_rank ASC, c.holder_count ASC, c.earned_at DESC, c.badge_id ASC
        LIMIT 4;
        RETURN;
    END IF;

    -- Explicit selection, possibly '{}' (show none). Never reordered.
    RETURN QUERY
    SELECT eb.badge_id, eb.earned_at
    FROM unnest(v_selection) WITH ORDINALITY AS sel(badge_id, ord)
    JOIN public.earned_badges eb
        ON eb.user_id = p_profile_id AND eb.badge_id = sel.badge_id
    WHERE eb.badge_id <> 'shared'
       OR public.covered_post_visible(p_viewer, p_profile_id, eb.earned_at)
    ORDER BY sel.ord ASC;
END;
$$;
REVOKE ALL ON FUNCTION public._resolve_effective_displayed_badges(UUID, UUID) FROM PUBLIC, anon, authenticated;

-- Check, signed in (each is the caller's own state only):
--   select * from public.own_seal_progress();
--   select public.mark_own_badge_seen('ten_frames');

-- ===========================================================================
-- 2026-11-24_1711_decline_friend_request.sql (FLIM 1.7.11, applied to production 2026-11-24, not FLIM Dev)
-- ===========================================================================
-- 1.7.11: decline a friend request.
--
-- Since 1.7 a follow nobody has answered is a friend request (can_see_posts_of is mutual). The
-- person asked could only hide it on their own phone ("Not now"): the request stayed live, came
-- back on another device, and the asker's button said Requested forever. RLS lets you delete only
-- the follows rows you made, so declining someone else's request needs this function.
--
-- Quiet by design (owner, 2026-11-24): no push, no row anywhere saying it happened. The asker's
-- button goes back to Add friend; they can ask again later, and Block covers anyone who keeps
-- asking. It removes only a PENDING request: if you already follow them back you are friends, and
-- Remove friend (deleting your own row) is the way out of that.
--
-- Additive: one new function, nothing existing changes, safe to apply before 1.7.11 ships.
-- Rerunnable.

CREATE OR REPLACE FUNCTION public.decline_friend_request(p_requester uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_me uuid := auth.uid();
    v_removed integer;
BEGIN
    IF v_me IS NULL THEN
        RAISE EXCEPTION 'not signed in' USING ERRCODE = '42501';
    END IF;

    DELETE FROM public.follows f
    WHERE f.follower_id = p_requester
      AND f.following_id = v_me
      AND NOT EXISTS (
          SELECT 1 FROM public.follows mine
          WHERE mine.follower_id = v_me AND mine.following_id = p_requester
      );
    GET DIAGNOSTICS v_removed = ROW_COUNT;
    RETURN v_removed > 0;
END;
$function$;

REVOKE ALL ON FUNCTION public.decline_friend_request(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decline_friend_request(uuid) TO authenticated;

-- Folded in from supabase/migrations/2026-12-20_permanent_blocks.sql (applied 2026-12-20).
-- Permanent blocks: a block the owner sets that neither person can undo from the app.
--
-- A block row is otherwise the blocker's to delete ("blocks: delete own"). A permanent one is
-- refused at delete time with an error rather than filtered out by the policy, so the app's
-- Unblock sees the failure and puts the block back on screen instead of showing an unblock that
-- did not happen. Only the app's own roles are refused: deleting the account still cascades its
-- blocks away (referential actions run as the table owner), and the owner can still remove one
-- from the database.
--
-- The app cannot make a block permanent: a permanent flag on an insert from the app is cleared.
-- There is no update policy on blocks, so it cannot be changed afterwards either.

alter table public.blocks add column if not exists permanent boolean not null default false;

create or replace function public.blocks_guard_permanent()
returns trigger
language plpgsql
set search_path = public
as $$
begin
    if current_user in ('authenticated', 'anon') then
        if tg_op = 'INSERT' then
            new.permanent := false;
            return new;
        elsif tg_op = 'DELETE' and old.permanent then
            raise exception 'This block cannot be removed' using errcode = '42501';
        end if;
    end if;
    return coalesce(new, old);
end;
$$;

drop trigger if exists blocks_guard_permanent_trigger on public.blocks;
create trigger blocks_guard_permanent_trigger
    before insert or delete on public.blocks
    for each row execute function public.blocks_guard_permanent();

-- Folded in from supabase/migrations/2026-12-20_crash_recent_events.sql (applied 2026-12-20).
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

-- Folded in from supabase/migrations/2026-12-31_admin_health_and_codes.sql (applied 2026-12-30).
-- Two owner-only reads for the admin page (web/admin.html). No table, grant or data changes.
-- Both answer NULL to anyone who is not the owner, like every other admin_ function. The page
-- shows "Not available yet" on their panels until this is applied.

-- Crashes, hangs and freezes: per version, and the newest fifty. Breadcrumbs are left out: they
-- are diagnostics the app sends about itself, not something that went wrong for a person.
-- The app reports a crash on a later launch, so `at` is when it happened, not when it arrived.
CREATE OR REPLACE FUNCTION public.admin_crashes(p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH gate AS (SELECT public.is_owner() AS ok),
  c AS (
    SELECT d.id, d.user_id, d.kind, COALESCE(d.app_version, 'unknown') AS version, d.app_build,
           d.device_model, d.os_version, d.detail, d.recent_events,
           COALESCE(d.occurred_at, d.created_at) AS at, d.created_at
    FROM public.crash_diagnostics d
    WHERE d.kind <> 'breadcrumb'
      AND d.created_at > now() - make_interval(days => LEAST(GREATEST(COALESCE(p_days, 30), 1), 365))
  )
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'last_7d', (SELECT count(*) FROM c WHERE created_at > now() - interval '7 days'),
    'versions', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'version', v.version, 'crashes', v.crashes, 'freezes', v.freezes, 'other', v.other,
               'people', v.people, 'last', v.last) ORDER BY v.last DESC)
      FROM (
        SELECT version,
               count(*) FILTER (WHERE kind = 'crash') AS crashes,
               count(*) FILTER (WHERE kind = 'freeze') AS freezes,
               count(*) FILTER (WHERE kind NOT IN ('crash', 'freeze')) AS other,
               count(DISTINCT user_id) AS people,
               max(at) AS last
        FROM c GROUP BY version
      ) v), '[]'::jsonb),
    'recent', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'id', r.id, 'kind', r.kind, 'version', r.version, 'build', r.app_build,
               'device', r.device_model, 'os', r.os_version, 'who', u.username,
               'detail', left(r.detail, 1000), 'at', r.at, 'events', r.recent_events)
             ORDER BY r.at DESC)
      FROM (SELECT * FROM c ORDER BY at DESC LIMIT 50) r
      LEFT JOIN public.users u ON u.id = r.user_id), '[]'::jsonb)
  ) ELSE NULL END;
$function$;
REVOKE ALL ON FUNCTION public.admin_crashes(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_crashes(integer) TO authenticated;

-- Invite codes made by hand or by the outreach job, with their uses, and how new people got in.
-- A use is an email let in by the code, which is not yet an account.
CREATE OR REPLACE FUNCTION public.admin_codes()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH gate AS (SELECT public.is_owner() AS ok)
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'codes', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'code', c.code, 'note', c.note, 'uses', c.uses, 'max_uses', c.max_uses,
               'from', c.valid_from, 'until', c.valid_until,
               'outreach', COALESCE(c.note LIKE 'outreach %', FALSE))
             ORDER BY c.valid_from DESC, c.code)
      FROM public.invite_campaigns c), '[]'::jsonb),
    'ways_in_30d', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('via', w.via, 'let_in', w.let_in, 'accounts', w.accounts)
                       ORDER BY w.let_in DESC, w.via)
      FROM (
        SELECT COALESCE(ae.via, CASE WHEN ae.note = 'invite request' THEN 'request' ELSE 'other' END) AS via,
               count(*) AS let_in,
               count(*) FILTER (WHERE EXISTS (
                 SELECT 1 FROM auth.users a WHERE lower(a.email) = ae.email)) AS accounts
        FROM public.allowed_emails ae
        WHERE ae.added_at > now() - interval '30 days'
        GROUP BY 1
      ) w), '[]'::jsonb)
  ) ELSE NULL END;
$function$;
REVOKE ALL ON FUNCTION public.admin_codes() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_codes() TO authenticated;
