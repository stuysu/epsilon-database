ALTER TYPE site_perms ADD VALUE IF NOT EXISTS 'APPLICATIONS';
ALTER TYPE site_perms ADD VALUE IF NOT EXISTS 'CLUBS';
ALTER TYPE site_perms ADD VALUE IF NOT EXISTS 'OPPORTUNITIES';
-- Run the statements above ON THEIR OWN first and commit them before running
-- the rest of this file: a new enum value can't be used in the transaction
-- that adds it.
--
-- SU Applications and the site changes that ship with it, in one migration:
--   1. SU Applications
--   2. Site permissions (CLUBS, OPPORTUNITIES)
--   3. Application colors
--   4. Account to Anonymity ID links and personal emails
--   5. Images in club posts and announcements
--   6. Club admin activity log and analytics

BEGIN;

-- ============================================================
-- SU Applications: tables, rules, results and cron jobs
-- ============================================================

CREATE TYPE application_anonymity  AS ENUM ('full', 'hybrid');
CREATE TYPE application_status     AS ENUM ('draft', 'open', 'closed', 'results_released', 'archived');
CREATE TYPE application_event_kind AS ENUM ('submitted', 'additional_info', 'status_update', 'action_needed', 'review');
CREATE TYPE application_decision   AS ENUM ('accepted', 'rejected');

CREATE TABLE applications (
    id                  SERIAL PRIMARY KEY,
    public_id           CHAR(24) NOT NULL UNIQUE DEFAULT encode(extensions.gen_random_bytes(12), 'hex'),
    slug                TEXT NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9-]{1,64}$'
                            AND slug NOT IN ('admin', 'setup', 'disclosures')),
    title               TEXT NOT NULL CHECK (char_length(title) BETWEEN 1 AND 128),
    organizer           TEXT NOT NULL DEFAULT 'Student Union' CHECK (char_length(organizer) <= 80),
    summary             TEXT NOT NULL DEFAULT '' CHECK (char_length(summary) <= 600),
    description_md      TEXT NOT NULL DEFAULT '',
    form_url            TEXT CONSTRAINT applications_form_url_check
                            CHECK (form_url ~ '^https://(docs\.google\.com/forms/|forms\.gle/)'),
    -- Google Forms prefill field for the anonymity ID, e.g. entry.123456789
    form_id_param       TEXT CHECK (char_length(form_id_param) <= 100 AND form_id_param ~ '^entry\.[0-9]+$'),
    anonymity           application_anonymity NOT NULL DEFAULT 'hybrid',
    status              application_status NOT NULL DEFAULT 'draft',
    opens_at            TIMESTAMPTZ,
    deadline            TIMESTAMPTZ,
    acceptance_md       TEXT NOT NULL DEFAULT '',
    rejection_md        TEXT NOT NULL DEFAULT '',
    results_released_at TIMESTAMPTZ,
    -- set once anyone reads the viewer list; blocks reopening
    viewers_read_at     TIMESTAMPTZ,
    -- version check for set_application_results
    results_saved_at    TIMESTAMPTZ,
    created_by          INT REFERENCES users(id) ON DELETE SET NULL,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT applications_deadline_after_opens CHECK (deadline IS NULL OR opens_at IS NULL OR deadline > opens_at),
    -- forms.gle short links drop prefill parameters
    CONSTRAINT applications_prefill_needs_full_link CHECK (form_id_param IS NULL OR form_url !~ '^https://forms\.gle/')
);
CREATE INDEX applications_created_by ON applications (created_by);

-- hybrid only; deliberately NO timestamps (timing would let admins correlate views with form submissions)
CREATE TABLE application_viewers (
    id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    user_id        INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    UNIQUE (application_id, user_id)
);
CREATE INDEX application_viewers_user ON application_viewers (user_id);

CREATE TABLE application_events (
    id             SERIAL PRIMARY KEY,
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    anonymity_id   CHAR(8) CHECK (anonymity_id ~ '^[0-9A-F]{8}$'),  -- NULL = broadcast to everyone
    kind           application_event_kind NOT NULL,
    title          TEXT NOT NULL CHECK (char_length(title) <= 200),
    body_md        TEXT NOT NULL DEFAULT '',
    created_at     TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE INDEX application_events_lookup ON application_events (application_id, anonymity_id);
CREATE UNIQUE INDEX application_events_one_submission ON application_events (application_id, anonymity_id)
    WHERE kind = 'submitted';

CREATE TABLE application_results (
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    anonymity_id   CHAR(8) NOT NULL CHECK (anonymity_id ~ '^[0-9A-F]{8}$'),
    decision       application_decision NOT NULL,
    PRIMARY KEY (application_id, anonymity_id)
);

-- result reveals only; status checks are never recorded
CREATE TABLE application_reveals (
    id             SERIAL PRIMARY KEY,
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    user_id        INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    anonymity_id   CHAR(8) NOT NULL CHECK (anonymity_id ~ '^[0-9A-F]{8}$'),
    purpose        TEXT NOT NULL CHECK (purpose IN ('result')),
    created_at     TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (application_id, user_id, anonymity_id, purpose)
);
CREATE INDEX application_reveals_user ON application_reveals (user_id);

-- distinct unknown IDs per user, to cap result guessing; purged 30 days after release; no API access
CREATE TABLE application_reveal_failures (
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    user_id        INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    anonymity_id   CHAR(8) NOT NULL CHECK (anonymity_id ~ '^[0-9A-F]{8}$'),
    PRIMARY KEY (application_id, user_id, anonymity_id)
);
CREATE INDEX application_reveal_failures_user ON application_reveal_failures (user_id);

-- status-check rate limit per account, across all applications: this hour's count only; no API access
CREATE TABLE application_status_checks (
    user_id        INT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    window_start   TIMESTAMPTZ NOT NULL,
    calls          INT NOT NULL
);

-- per-application access for APPLICATIONS holders besides the creator
CREATE TABLE application_reviewers (
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    user_id        INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    added_by       INT REFERENCES users(id) ON DELETE SET NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (application_id, user_id)
);
CREATE INDEX application_reviewers_user ON application_reviewers (user_id);

-- no FK on application_id, so entries outlive deleted drafts
CREATE TABLE application_activity (
    id             BIGSERIAL PRIMARY KEY,
    application_id INT,
    actor_id       INT REFERENCES users(id) ON DELETE SET NULL,
    action         TEXT NOT NULL,
    details        JSONB NOT NULL DEFAULT '{}',
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX application_activity_lookup ON application_activity (application_id, created_at DESC);
CREATE INDEX application_activity_actor ON application_activity (actor_id);

CREATE TABLE user_anonymity (
    user_id       INT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    drive_file_id TEXT NOT NULL CHECK (char_length(drive_file_id) <= 200),
    updated_at    TIMESTAMPTZ DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE user_anonymity_history (
    user_id       INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    drive_file_id TEXT NOT NULL CHECK (char_length(drive_file_id) <= 200),
    replaced_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, drive_file_id)
);

CREATE TABLE apply_settings (
    id              INT PRIMARY KEY CHECK (id = 1),
    hero_title      TEXT,
    hero_subtitle   TEXT,
    hero_image_path TEXT
);
INSERT INTO apply_settings (id) VALUES (1) ON CONFLICT DO NOTHING;

CREATE EXTENSION IF NOT EXISTS moddatetime SCHEMA extensions;
-- Only content changes, so editors can use updated_at as a version.
CREATE OR REPLACE FUNCTION public.touch_application()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF (NEW.slug, NEW.title, NEW.organizer, NEW.summary, NEW.description_md, NEW.form_url, NEW.form_id_param,
        NEW.anonymity, NEW.status, NEW.opens_at, NEW.deadline, NEW.acceptance_md, NEW.rejection_md)
       IS DISTINCT FROM (OLD.slug, OLD.title, OLD.organizer, OLD.summary, OLD.description_md, OLD.form_url,
        OLD.form_id_param, OLD.anonymity, OLD.status, OLD.opens_at, OLD.deadline, OLD.acceptance_md, OLD.rejection_md) THEN
        NEW.updated_at := clock_timestamp();
    ELSE
        NEW.updated_at := OLD.updated_at;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER handle_updated_at BEFORE UPDATE ON applications
    FOR EACH ROW EXECUTE PROCEDURE public.touch_application();
CREATE TRIGGER handle_updated_at BEFORE UPDATE ON user_anonymity
    FOR EACH ROW EXECUTE PROCEDURE extensions.moddatetime(updated_at);

-- 013_DATABASE_FUNCS.sql has no equivalent identity helper.
CREATE OR REPLACE FUNCTION public.current_user_id()
RETURNS INT
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
    SELECT u.id FROM users AS u WHERE u.email = (auth.jwt() ->> 'email');
$$;

-- Holds APPLICATIONS or ADMIN: may create applications and use the apply bucket.
CREATE OR REPLACE FUNCTION public.is_apply_admin()
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM permissions AS p
        JOIN users AS u ON u.id = p.user_id
        WHERE u.email = (auth.jwt() ->> 'email')
          AND p.permission IN ('ADMIN', 'APPLICATIONS')
    );
$$;

-- Helpers
-- Site ADMIN, or an APPLICATIONS holder who created or reviews this application.
CREATE OR REPLACE FUNCTION public.is_apply_admin_for(p_application_id INT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM permissions AS p
        JOIN users AS u ON u.id = p.user_id
        WHERE u.email = (auth.jwt() ->> 'email')
          AND (p.permission = 'ADMIN' OR (p.permission = 'APPLICATIONS' AND (
              EXISTS (SELECT 1 FROM applications AS a WHERE a.id = p_application_id AND a.created_by = u.id)
              OR EXISTS (SELECT 1 FROM application_reviewers AS r
                  WHERE r.application_id = p_application_id AND r.user_id = u.id))))
    );
$$;

-- Site ADMIN, or the creator while they hold APPLICATIONS. Manages reviewers.
CREATE OR REPLACE FUNCTION public.is_apply_owner(p_application_id INT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
    SELECT public.is_admin(public.current_user_id()) OR EXISTS (
        SELECT 1 FROM applications AS a
        JOIN permissions AS p ON p.user_id = a.created_by AND p.permission = 'APPLICATIONS'
        WHERE a.id = p_application_id AND a.created_by = public.current_user_id()
    );
$$;

CREATE OR REPLACE FUNCTION public.log_application_activity(p_application_id INT, p_action TEXT, p_details JSONB)
RETURNS VOID
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$
    INSERT INTO application_activity (application_id, actor_id, action, details)
    VALUES (p_application_id, public.current_user_id(), p_action, coalesce(p_details, '{}'));
$$;

-- Row-level security
DO $$
DECLARE
    t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY['applications', 'application_viewers',
        'application_events', 'application_results', 'application_reveals',
        'application_reveal_failures', 'application_status_checks', 'application_reviewers',
        'application_activity', 'user_anonymity', 'user_anonymity_history', 'apply_settings']
    LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
        -- Remove inherited Supabase defaults, then grant only the intended API.
        EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', t);
    END LOOP;
END;
$$;

-- The created_by clause lets INSERT ... RETURNING see the new row.
CREATE POLICY "Enable read access to application admins"
ON public.applications FOR SELECT TO authenticated
USING (public.is_apply_admin_for(id) OR (created_by = public.current_user_id() AND public.is_apply_admin()));
CREATE POLICY "Enable insert access to application admins"
ON public.applications FOR INSERT TO authenticated
WITH CHECK (public.is_apply_admin() AND created_by = public.current_user_id());
CREATE POLICY "Enable update access to application admins"
ON public.applications FOR UPDATE TO authenticated
USING (public.is_apply_admin_for(id)) WITH CHECK (public.is_apply_admin_for(id));
CREATE POLICY "Enable delete access to application admins"
ON public.applications FOR DELETE TO authenticated
USING (public.is_apply_admin_for(id));

-- application_viewers, reveal failures, status checks, reviewers and the
-- anonymity history have no policies; they are reached only through RPCs.
CREATE POLICY "Enable read access to application admins"
ON public.application_events FOR SELECT TO authenticated
USING (public.is_apply_admin_for(application_id));
CREATE POLICY "Enable insert access to application admins"
ON public.application_events FOR INSERT TO authenticated
WITH CHECK (public.is_apply_admin_for(application_id));
CREATE POLICY "Enable delete access to application admins"
ON public.application_events FOR DELETE TO authenticated
USING (public.is_apply_admin_for(application_id));
CREATE POLICY "Enable read access to application admins"
ON public.application_results FOR SELECT TO authenticated
USING (public.is_apply_admin_for(application_id));
CREATE POLICY "Enable read access to application admins"
ON public.application_activity FOR SELECT TO authenticated
USING (CASE WHEN application_id IS NULL THEN public.is_admin(public.current_user_id())
    ELSE public.is_apply_admin_for(application_id) END);

CREATE POLICY "Users can read their own anonymity file"
ON public.user_anonymity FOR SELECT TO authenticated
USING (user_id = public.current_user_id());
CREATE POLICY "Enable public read access to application settings"
ON public.apply_settings FOR SELECT TO anon, authenticated USING (TRUE);
CREATE POLICY "Enable update access to site admins"
ON public.apply_settings FOR UPDATE TO authenticated
USING (public.is_admin(public.current_user_id())) WITH CHECK (public.is_admin(public.current_user_id()));

-- A deliberately filtered definer view exposes only safe listing columns.
-- The base table has admin-only RLS, so admins can reload decision messages;
-- authenticated students can never read them through the base table or view.
-- security_barrier prevents caller predicates being pushed before this filter.
CREATE VIEW public.applications_public WITH (security_barrier = TRUE) AS
SELECT a.id, a.public_id, a.slug, a.title, a.organizer, a.summary, a.description_md,
    CASE WHEN v.form_visible THEN a.form_url END AS form_url,
    CASE WHEN v.form_visible THEN a.form_id_param END AS form_id_param,
    a.anonymity, a.status, a.opens_at, a.deadline, a.results_released_at,
    a.created_at, a.updated_at
FROM public.applications AS a
CROSS JOIN LATERAL (SELECT public.is_apply_admin_for(a.id) AS can_manage) AS m
CROSS JOIN LATERAL (SELECT m.can_manage OR (a.status = 'open'
    AND (a.opens_at IS NULL OR a.opens_at <= now()) AND (a.deadline IS NULL OR a.deadline > now())) AS form_visible) AS v
-- archived without release means it was called off
WHERE (a.status <> 'draft' AND (a.status <> 'archived' OR a.results_released_at IS NOT NULL)) OR m.can_manage;
REVOKE ALL ON applications_public FROM PUBLIC, anon, authenticated;
GRANT SELECT ON applications_public TO authenticated;
GRANT SELECT, DELETE ON applications TO authenticated;
-- id, public_id, timestamps, release, viewers_read_at and created_by are server-set
GRANT INSERT (slug, title, organizer, summary, description_md, form_url, form_id_param, anonymity,
    status, opens_at, deadline, acceptance_md, rejection_md) ON applications TO authenticated;
GRANT UPDATE (slug, title, organizer, summary, description_md, form_url, form_id_param, anonymity,
    status, opens_at, deadline, acceptance_md, rejection_md) ON applications TO authenticated;
GRANT SELECT, DELETE ON application_events TO authenticated;
GRANT INSERT (application_id, anonymity_id, kind, title, body_md) ON application_events TO authenticated;
-- no direct reveal reads: get_application_people leaves out the ID
GRANT SELECT ON application_results, application_activity TO authenticated;
GRANT SELECT ON user_anonymity TO authenticated;
GRANT SELECT ON apply_settings TO anon, authenticated;
GRANT UPDATE (hero_title, hero_subtitle, hero_image_path) ON apply_settings TO authenticated;
GRANT USAGE ON SEQUENCE applications_id_seq, application_events_id_seq TO authenticated;

-- RPCs
CREATE OR REPLACE FUNCTION public.record_application_view(p_application_id INT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    -- Shared lock prevents an anonymity change racing the first viewer insert.
    PERFORM 1 FROM applications
    WHERE id = p_application_id AND anonymity = 'hybrid' AND status = 'open'
      AND (opens_at IS NULL OR opens_at <= now()) AND (deadline IS NULL OR deadline > now())
    FOR SHARE;
    IF FOUND THEN
        INSERT INTO application_viewers (application_id, user_id)
        VALUES (p_application_id, caller_id) ON CONFLICT DO NOTHING;
    END IF;
END;
$$;

-- Records nothing about which application or ID was checked; only an hourly count per account.
CREATE OR REPLACE FUNCTION public.get_my_application_events(p_application_id INT, p_anonymity_id TEXT)
RETURNS TABLE(kind application_event_kind, title TEXT, body_md TEXT, created_at TIMESTAMPTZ, is_broadcast BOOLEAN)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
    normalized_id TEXT := upper(p_anonymity_id);
    call_count INT;
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    IF normalized_id IS NULL OR normalized_id !~ '^[0-9A-F]{8}$' THEN
        RAISE EXCEPTION 'invalid anonymity id';
    END IF;
    PERFORM 1 FROM applications WHERE id = p_application_id AND status <> 'draft';
    IF NOT FOUND THEN RAISE EXCEPTION 'application not available'; END IF;
    INSERT INTO application_status_checks AS c (user_id, window_start, calls)
    VALUES (caller_id, date_trunc('hour', now()), 1)
    ON CONFLICT (user_id) DO UPDATE
    SET calls = CASE WHEN c.window_start = EXCLUDED.window_start THEN c.calls + 1 ELSE 1 END,
        window_start = EXCLUDED.window_start
    RETURNING c.calls INTO call_count;
    IF call_count > 100 THEN RAISE EXCEPTION 'too many status checks, try again later'; END IF;
    RETURN QUERY SELECT e.kind, e.title, e.body_md, e.created_at, e.anonymity_id IS NULL
    FROM application_events AS e WHERE e.application_id = p_application_id
      AND (e.anonymity_id = normalized_id OR e.anonymity_id IS NULL)
    ORDER BY e.created_at DESC, e.id DESC;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_application_broadcasts(p_application_id INT)
RETURNS TABLE(kind TEXT, title TEXT, body_md TEXT, created_at TIMESTAMPTZ)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF public.current_user_id() IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    PERFORM 1 FROM applications AS a WHERE a.id = p_application_id AND a.status <> 'draft';
    IF NOT FOUND THEN RAISE EXCEPTION 'application not available'; END IF;
    RETURN QUERY SELECT e.kind::TEXT, e.title, e.body_md, e.created_at
    FROM application_events AS e
    WHERE e.application_id = p_application_id AND e.anonymity_id IS NULL
    ORDER BY e.created_at DESC, e.id DESC;
END;
$$;

-- Home's cards in one call.
CREATE OR REPLACE FUNCTION public.get_application_broadcasts_many(p_application_ids INT[])
RETURNS TABLE(application_id INT, kind TEXT, title TEXT, body_md TEXT, created_at TIMESTAMPTZ)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF public.current_user_id() IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    IF cardinality(p_application_ids) > 200 THEN RAISE EXCEPTION 'too many applications'; END IF;
    RETURN QUERY SELECT e.application_id, e.kind::TEXT, e.title, e.body_md, e.created_at
    FROM application_events AS e JOIN applications AS a ON a.id = e.application_id
    WHERE e.application_id = ANY (p_application_ids) AND e.anonymity_id IS NULL AND a.status <> 'draft'
    ORDER BY e.created_at DESC, e.id DESC;
END;
$$;

CREATE OR REPLACE FUNCTION public.reveal_application_result(p_application_id INT, p_anonymity_id TEXT)
RETURNS TABLE(decision TEXT, message_md TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
    normalized_id TEXT := upper(p_anonymity_id);
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    IF normalized_id IS NULL OR normalized_id !~ '^[0-9A-F]{8}$' THEN
        RAISE EXCEPTION 'invalid anonymity id';
    END IF;
    -- An organizer could reveal a chosen ID, then watch who else reveals it.
    IF public.is_apply_admin_for(p_application_id) THEN
        RAISE EXCEPTION 'organizers can’t view results for applications they manage';
    END IF;
    PERFORM 1 FROM users WHERE id = caller_id FOR NO KEY UPDATE;
    -- archiving keeps released results viewable, as the old site did
    PERFORM 1 FROM applications WHERE id = p_application_id
        AND (status = 'results_released' OR (status = 'archived' AND results_released_at IS NOT NULL)) FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'results not released'; END IF;
    IF EXISTS (SELECT 1 FROM application_reveals AS r
        WHERE r.application_id = p_application_id AND r.user_id = caller_id
          AND r.purpose = 'result' AND r.anonymity_id <> normalized_id) THEN
        RAISE EXCEPTION 'result already revealed with another id';
    END IF;
    -- A few unknown IDs are allowed, so a typo cannot lock out the real ID.
    -- Retrying an ID already counted costs nothing.
    IF NOT EXISTS (SELECT 1 FROM application_reveals AS r
        WHERE r.application_id = p_application_id AND r.user_id = caller_id AND r.purpose = 'result')
       AND NOT EXISTS (SELECT 1 FROM application_reveal_failures AS f
        WHERE f.application_id = p_application_id AND f.user_id = caller_id AND f.anonymity_id = normalized_id)
       AND (SELECT count(*) FROM application_reveal_failures AS f
        WHERE f.application_id = p_application_id AND f.user_id = caller_id) >= 10 THEN
        RAISE EXCEPTION 'too many unknown anonymity ids';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM application_results AS r
        WHERE r.application_id = p_application_id AND r.anonymity_id = normalized_id) THEN
        INSERT INTO application_reveal_failures (application_id, user_id, anonymity_id)
        VALUES (p_application_id, caller_id, normalized_id) ON CONFLICT DO NOTHING;
        RETURN QUERY SELECT 'unknown'::TEXT, ''::TEXT;
        RETURN;
    END IF;
    INSERT INTO application_reveals (application_id, user_id, anonymity_id, purpose)
    VALUES (p_application_id, caller_id, normalized_id, 'result') ON CONFLICT DO NOTHING;
    RETURN QUERY SELECT r.decision::TEXT,
        CASE r.decision WHEN 'accepted' THEN a.acceptance_md ELSE a.rejection_md END
    FROM applications AS a JOIN application_results AS r
        ON r.application_id = a.id AND r.anonymity_id = normalized_id
    WHERE a.id = p_application_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_reveal_attempts(p_application_id INT)
RETURNS INT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT greatest(0, 10 - count(*))::INT FROM application_reveal_failures
    WHERE application_id = p_application_id AND user_id = public.current_user_id();
$$;

CREATE OR REPLACE FUNCTION public.list_reveal_lockouts(p_application_id INT)
RETURNS TABLE(user_id INT, first_name TEXT, last_name TEXT, email TEXT, attempts INT)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    PERFORM 1 FROM applications AS a WHERE a.id = p_application_id AND a.results_released_at IS NOT NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'results not released'; END IF;
    RETURN QUERY SELECT u.id, u.first_name::TEXT, u.last_name::TEXT, u.email, count(*)::INT
    FROM application_reveal_failures AS f JOIN users AS u ON u.id = f.user_id
    WHERE f.application_id = p_application_id
      AND NOT EXISTS (SELECT 1 FROM application_reveals AS r
        WHERE r.application_id = f.application_id AND r.user_id = f.user_id AND r.purpose = 'result')
    GROUP BY u.id HAVING count(*) >= 10
    ORDER BY u.last_name, u.first_name, u.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.reset_reveal_attempts(p_application_id INT, p_user_id INT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    removed INT;
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    PERFORM 1 FROM applications WHERE id = p_application_id AND results_released_at IS NOT NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'results not released'; END IF;
    DELETE FROM application_reveal_failures WHERE application_id = p_application_id AND user_id = p_user_id;
    GET DIAGNOSTICS removed = ROW_COUNT;
    IF removed > 0 THEN
        PERFORM public.log_application_activity(p_application_id, 'reveal_attempts_reset',
            jsonb_build_object('user_id', p_user_id));
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_anonymity_file()
RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT drive_file_id FROM user_anonymity WHERE user_id = public.current_user_id();
$$;

-- Insert-if-absent: a second device must never silently replace the secret.
CREATE OR REPLACE FUNCTION public.set_my_anonymity_file(p_file_id TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
    current_file TEXT;
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    IF p_file_id IS NULL OR p_file_id !~ '^[A-Za-z0-9_-]{1,200}$' THEN
        RAISE EXCEPTION 'invalid anonymity file id';
    END IF;
    INSERT INTO user_anonymity (user_id, drive_file_id) VALUES (caller_id, p_file_id)
    ON CONFLICT (user_id) DO NOTHING;
    SELECT drive_file_id INTO current_file FROM user_anonymity WHERE user_id = caller_id;
    IF current_file IS DISTINCT FROM p_file_id THEN RAISE EXCEPTION 'anonymity file already set'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.replace_my_anonymity_file(p_old_file_id TEXT, p_new_file_id TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
    current_file TEXT;
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    IF p_new_file_id IS NULL OR p_new_file_id !~ '^[A-Za-z0-9_-]{1,200}$' THEN
        RAISE EXCEPTION 'invalid anonymity file id';
    END IF;
    SELECT drive_file_id INTO current_file FROM user_anonymity WHERE user_id = caller_id FOR UPDATE;
    IF current_file IS DISTINCT FROM p_old_file_id THEN
        RAISE EXCEPTION 'anonymity file changed on another device';
    END IF;
    IF current_file IS NULL THEN
        INSERT INTO user_anonymity (user_id, drive_file_id) VALUES (caller_id, p_new_file_id)
        ON CONFLICT (user_id) DO NOTHING;
        IF NOT FOUND THEN RAISE EXCEPTION 'anonymity file changed on another device'; END IF;
        RETURN;
    END IF;
    IF current_file = p_new_file_id THEN RETURN; END IF;
    -- each new file is a new set of IDs
    IF (SELECT count(*) FROM user_anonymity_history
        WHERE user_id = caller_id AND replaced_at > now() - INTERVAL '30 days') >= 5 THEN
        RAISE EXCEPTION 'you’ve replaced your anonymity file too many times recently';
    END IF;
    INSERT INTO user_anonymity_history (user_id, drive_file_id) VALUES (caller_id, current_file)
    ON CONFLICT (user_id, drive_file_id) DO UPDATE SET replaced_at = now();
    DELETE FROM user_anonymity_history WHERE user_id = caller_id AND drive_file_id = p_new_file_id;
    UPDATE user_anonymity SET drive_file_id = p_new_file_id WHERE user_id = caller_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_anonymity_history()
RETURNS TABLE(drive_file_id TEXT, replaced_at TIMESTAMPTZ)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT h.drive_file_id, h.replaced_at FROM user_anonymity_history AS h
    WHERE h.user_id = public.current_user_id() ORDER BY h.replaced_at DESC, h.drive_file_id;
$$;

-- Swaps a file from the caller's own history back in; the current one goes to history.
CREATE OR REPLACE FUNCTION public.restore_my_anonymity_file(p_file_id TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
    current_file TEXT;
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    SELECT drive_file_id INTO current_file FROM user_anonymity WHERE user_id = caller_id FOR UPDATE;
    DELETE FROM user_anonymity_history WHERE user_id = caller_id AND drive_file_id = p_file_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'anonymity file not in your history'; END IF;
    IF current_file IS NOT NULL AND current_file <> p_file_id THEN
        INSERT INTO user_anonymity_history (user_id, drive_file_id) VALUES (caller_id, current_file)
        ON CONFLICT (user_id, drive_file_id) DO UPDATE SET replaced_at = now();
    END IF;
    INSERT INTO user_anonymity (user_id, drive_file_id) VALUES (caller_id, p_file_id)
    ON CONFLICT (user_id) DO UPDATE SET drive_file_id = EXCLUDED.drive_file_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.import_application_ids(
    p_application_id INT, p_ids TEXT[], p_kind application_event_kind,
    p_title TEXT, p_body_md TEXT DEFAULT '')
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    inserted_count INT;
    unique_count INT;
    duplicate_count INT;
    invalid_ids JSONB;
    event_ids JSONB;
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    PERFORM 1 FROM applications WHERE id = p_application_id FOR NO KEY UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'application not found'; END IF;
    SELECT coalesce(jsonb_agg(value) FILTER (WHERE value IS NULL OR value !~ '^[0-9A-F]{8}$'), '[]'),
        count(DISTINCT value) FILTER (WHERE value ~ '^[0-9A-F]{8}$')::INT,
        count(*) FILTER (WHERE value ~ '^[0-9A-F]{8}$')::INT
    INTO invalid_ids, unique_count, duplicate_count
    FROM (SELECT upper(btrim(item)) AS value FROM unnest(p_ids) AS item) AS normalized;
    duplicate_count := duplicate_count - unique_count;
    -- Re-importing submissions is idempotent; other kinds may repeat.
    -- event_ids lets an undo remove exactly these rows.
    WITH inserted AS (
        INSERT INTO application_events (application_id, anonymity_id, kind, title, body_md)
        SELECT p_application_id, value, p_kind, p_title, p_body_md
        FROM (SELECT DISTINCT upper(btrim(item)) AS value FROM unnest(p_ids) AS item) AS normalized
        WHERE value ~ '^[0-9A-F]{8}$'
        ON CONFLICT (application_id, anonymity_id) WHERE kind = 'submitted' DO NOTHING
        RETURNING id)
    SELECT count(*)::INT, coalesce(jsonb_agg(id ORDER BY id), '[]') INTO inserted_count, event_ids FROM inserted;
    RETURN jsonb_build_object('inserted', inserted_count, 'event_ids', event_ids, 'invalid', invalid_ids,
        'duplicates_in_input', duplicate_count, 'already_imported', unique_count - inserted_count);
END;
$$;

CREATE OR REPLACE FUNCTION public.post_application_broadcast(
    p_application_id INT, p_kind application_event_kind, p_title TEXT, p_body_md TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    PERFORM 1 FROM applications WHERE id = p_application_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'application not found'; END IF;
    INSERT INTO application_events (application_id, anonymity_id, kind, title, body_md)
    VALUES (p_application_id, NULL, p_kind, p_title, p_body_md);
END;
$$;

-- p_expected_saved_at is the results_saved_at the caller loaded (NULL if none).
CREATE OR REPLACE FUNCTION public.set_application_results(
    p_application_id INT, p_accepted TEXT[], p_rejected TEXT[], p_expected_saved_at TIMESTAMPTZ)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    app RECORD;
    accepted_ids TEXT[];
    rejected_ids TEXT[];
    saved_at TIMESTAMPTZ := clock_timestamp();
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    -- Serialize replacement and release, so a release cannot see half a new set.
    SELECT a.results_released_at, a.results_saved_at INTO app
    FROM applications AS a WHERE a.id = p_application_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'application not found'; END IF;
    IF app.results_released_at IS NOT NULL THEN
        RAISE EXCEPTION 'results cannot change after release';
    END IF;
    IF app.results_saved_at IS DISTINCT FROM p_expected_saved_at THEN
        RAISE EXCEPTION 'results were changed by someone else. Reload to see them.';
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(coalesce(p_accepted, '{}') || coalesce(p_rejected, '{}')) AS item
        WHERE item IS NULL OR upper(btrim(item)) !~ '^[0-9A-F]{8}$') THEN
        RAISE EXCEPTION 'invalid anonymity id';
    END IF;
    SELECT coalesce(array_agg(DISTINCT upper(btrim(item))), '{}') INTO accepted_ids FROM unnest(p_accepted) AS item;
    SELECT coalesce(array_agg(DISTINCT upper(btrim(item))), '{}') INTO rejected_ids FROM unnest(p_rejected) AS item;
    IF accepted_ids && rejected_ids THEN RAISE EXCEPTION 'accepted and rejected ids overlap'; END IF;
    DELETE FROM application_results WHERE application_id = p_application_id;
    INSERT INTO application_results (application_id, anonymity_id, decision)
    SELECT p_application_id, item, 'accepted'::application_decision FROM unnest(accepted_ids) AS item
    UNION ALL
    SELECT p_application_id, item, 'rejected'::application_decision FROM unnest(rejected_ids) AS item;
    UPDATE applications SET results_saved_at = saved_at WHERE id = p_application_id;
    PERFORM public.log_application_activity(p_application_id, 'results_saved',
        jsonb_build_object('accepted', cardinality(accepted_ids), 'rejected', cardinality(rejected_ids)));
    RETURN jsonb_build_object('accepted', cardinality(accepted_ids), 'rejected', cardinality(rejected_ids),
        'saved_at', saved_at);
END;
$$;

-- After release: decisions for IDs that were left out. Existing decisions never change.
CREATE OR REPLACE FUNCTION public.add_released_results(
    p_application_id INT, p_accepted TEXT[], p_rejected TEXT[])
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    accepted_ids TEXT[];
    rejected_ids TEXT[];
    added_accepted INT;
    added_rejected INT;
BEGIN
    IF NOT public.is_apply_owner(p_application_id) THEN RAISE EXCEPTION 'application owner required'; END IF;
    PERFORM 1 FROM applications WHERE id = p_application_id AND results_released_at IS NOT NULL FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'results not released'; END IF;
    IF EXISTS (SELECT 1 FROM unnest(coalesce(p_accepted, '{}') || coalesce(p_rejected, '{}')) AS item
        WHERE item IS NULL OR upper(btrim(item)) !~ '^[0-9A-F]{8}$') THEN
        RAISE EXCEPTION 'invalid anonymity id';
    END IF;
    SELECT coalesce(array_agg(DISTINCT upper(btrim(item))), '{}') INTO accepted_ids FROM unnest(p_accepted) AS item;
    SELECT coalesce(array_agg(DISTINCT upper(btrim(item))), '{}') INTO rejected_ids FROM unnest(p_rejected) AS item;
    IF accepted_ids && rejected_ids THEN RAISE EXCEPTION 'accepted and rejected ids overlap'; END IF;
    INSERT INTO application_results (application_id, anonymity_id, decision)
    SELECT p_application_id, item, 'accepted' FROM unnest(accepted_ids) AS item ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS added_accepted = ROW_COUNT;
    INSERT INTO application_results (application_id, anonymity_id, decision)
    SELECT p_application_id, item, 'rejected' FROM unnest(rejected_ids) AS item ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS added_rejected = ROW_COUNT;
    IF added_accepted + added_rejected > 0 THEN
        PERFORM public.log_application_activity(p_application_id, 'results_added_after_release',
            jsonb_build_object('accepted', added_accepted, 'rejected', added_rejected));
    END IF;
    RETURN jsonb_build_object('added', added_accepted + added_rejected,
        'already_decided', cardinality(accepted_ids) + cardinality(rejected_ids) - added_accepted - added_rejected);
END;
$$;

CREATE OR REPLACE FUNCTION public.release_application_results(p_application_id INT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    app RECORD;
    undecided INT;
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    SELECT a.acceptance_md, a.rejection_md INTO app
    FROM applications AS a WHERE a.id = p_application_id AND a.status = 'closed' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'application must be closed'; END IF;
    IF NOT EXISTS (SELECT 1 FROM application_results WHERE application_id = p_application_id) THEN
        RAISE EXCEPTION 'enter results before releasing';
    END IF;
    -- results can't change after release, so nobody may be left out
    SELECT count(DISTINCT e.anonymity_id) INTO undecided FROM application_events AS e
    WHERE e.application_id = p_application_id AND e.kind = 'submitted'
      AND NOT EXISTS (SELECT 1 FROM application_results AS r
        WHERE r.application_id = e.application_id AND r.anonymity_id = e.anonymity_id);
    IF undecided > 0 THEN RAISE EXCEPTION '% submitted IDs have no decision', undecided; END IF;
    IF btrim(app.acceptance_md) = '' AND EXISTS (SELECT 1 FROM application_results
        WHERE application_id = p_application_id AND decision = 'accepted') THEN
        RAISE EXCEPTION 'write the acceptance message first';
    END IF;
    IF btrim(app.rejection_md) = '' AND EXISTS (SELECT 1 FROM application_results
        WHERE application_id = p_application_id AND decision = 'rejected') THEN
        RAISE EXCEPTION 'write the rejection message first';
    END IF;
    UPDATE applications SET status = 'results_released', results_released_at = now()
    WHERE id = p_application_id;
    INSERT INTO application_events (application_id, kind, title)
    VALUES (p_application_id, 'review', 'Results are out');
END;
$$;

-- Empty until results are released; then only result reveals. No IDs, times or
-- shared-ID flags: each could match a name to that person's form answers.
CREATE OR REPLACE FUNCTION public.get_application_people(p_application_id INT)
RETURNS TABLE(user_id INT, first_name TEXT, last_name TEXT, email TEXT, purpose TEXT, decision TEXT)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    RETURN QUERY SELECT u.id, u.first_name::TEXT, u.last_name::TEXT, u.email,
        r.purpose, result.decision::TEXT
    FROM application_reveals AS r
    JOIN applications AS a ON a.id = r.application_id
    JOIN users AS u ON u.id = r.user_id
    LEFT JOIN application_results AS result ON result.application_id = r.application_id
        AND result.anonymity_id = r.anonymity_id
    WHERE r.application_id = p_application_id AND r.purpose = 'result'
      AND (a.status = 'results_released' OR (a.status = 'archived' AND a.results_released_at IS NOT NULL))
    ORDER BY u.last_name, u.first_name, u.id;
END;
$$;

-- Shared checks for reading viewer emails. Marks viewers_read_at, which stops
-- the application reopening, and logs the first read.
CREATE OR REPLACE FUNCTION public.read_application_viewers(p_application_id INT)
RETURNS TEXT[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    app RECORD;
    emails TEXT[];
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    SELECT a.anonymity, a.status, a.viewers_read_at INTO app
    FROM applications AS a WHERE a.id = p_application_id FOR NO KEY UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'application not found'; END IF;
    IF app.anonymity <> 'hybrid' THEN RAISE EXCEPTION 'hybrid application required'; END IF;
    -- Polling while open would show when each viewer joined.
    IF app.status IN ('draft', 'open') THEN
        RAISE EXCEPTION 'viewer emails are available after the application closes';
    END IF;
    -- A very short list is close to a list of applicants.
    IF (SELECT count(*) FROM application_viewers WHERE application_id = p_application_id) < 5 THEN
        RAISE EXCEPTION 'fewer than 5 people viewed this application, so their emails stay hidden';
    END IF;
    emails := ARRAY(SELECT u.email FROM application_viewers AS v JOIN users AS u ON u.id = v.user_id
        WHERE v.application_id = p_application_id AND u.active ORDER BY u.email);
    IF app.viewers_read_at IS NULL THEN
        UPDATE applications SET viewers_read_at = now() WHERE id = p_application_id;
        PERFORM public.log_application_activity(p_application_id, 'viewer_emails_read',
            jsonb_build_object('count', cardinality(emails)));
    END IF;
    RETURN emails;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_application_viewer_emails(p_application_id INT)
RETURNS TEXT[]
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    SELECT public.read_application_viewers(p_application_id);
$$;

-- Called by apply-email-viewers with the caller's JWT before sending. Logs the
-- send and returns the recipients, so a direct call can't log a false count.
CREATE OR REPLACE FUNCTION public.claim_application_email(
    p_application_id INT, p_subject TEXT, p_body_sha256 TEXT, p_dry_run BOOLEAN)
RETURNS TEXT[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    emails TEXT[];
    dry_run BOOLEAN := coalesce(p_dry_run, TRUE);
BEGIN
    IF p_subject IS NULL OR btrim(p_subject) = '' OR char_length(p_subject) > 200
       OR p_body_sha256 IS NULL OR p_body_sha256 !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid email';
    END IF;
    emails := public.read_application_viewers(p_application_id);
    -- serializes sends, after read_application_viewers has checked access
    PERFORM 1 FROM applications WHERE id = p_application_id FOR UPDATE;
    IF NOT dry_run THEN
        IF EXISTS (SELECT 1 FROM application_activity
            WHERE application_id = p_application_id AND action = 'viewer_emails_sent'
              AND NOT (details ->> 'dry_run')::BOOLEAN AND details ->> 'body_sha256' = p_body_sha256
              AND details ->> 'subject' = btrim(p_subject)) THEN
            RAISE EXCEPTION 'this exact email was already sent';
        END IF;
        IF EXISTS (SELECT 1 FROM application_activity
            WHERE application_id = p_application_id AND action = 'viewer_emails_sent'
              AND NOT (details ->> 'dry_run')::BOOLEAN AND created_at > now() - INTERVAL '10 minutes') THEN
            RAISE EXCEPTION 'viewers were emailed less than 10 minutes ago';
        END IF;
    END IF;
    PERFORM public.log_application_activity(p_application_id, 'viewer_emails_sent', jsonb_build_object(
        'recipients', cardinality(emails), 'dry_run', dry_run,
        'subject', btrim(p_subject), 'body_sha256', p_body_sha256));
    RETURN emails;
END;
$$;

-- Only applications the caller can manage.
CREATE OR REPLACE FUNCTION public.get_application_submission_counts()
RETURNS TABLE(application_id INT, submitted BIGINT)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_apply_admin() THEN RAISE EXCEPTION 'application admin required'; END IF;
    RETURN QUERY SELECT e.application_id, count(*)
    FROM application_events AS e
    WHERE e.kind = 'submitted' AND e.application_id IN (
        SELECT a.id FROM applications AS a WHERE public.is_apply_admin_for(a.id))
    GROUP BY e.application_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.list_application_reviewers(p_application_id INT)
RETURNS TABLE(user_id INT, first_name TEXT, last_name TEXT, email TEXT, is_owner BOOLEAN)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_apply_owner(p_application_id) THEN RAISE EXCEPTION 'application owner required'; END IF;
    RETURN QUERY SELECT u.id, u.first_name::TEXT, u.last_name::TEXT, u.email, TRUE
    FROM applications AS a JOIN users AS u ON u.id = a.created_by
    WHERE a.id = p_application_id
    UNION ALL
    SELECT u.id, u.first_name::TEXT, u.last_name::TEXT, u.email, FALSE
    FROM application_reviewers AS r
    JOIN users AS u ON u.id = r.user_id
    JOIN applications AS a ON a.id = r.application_id
    WHERE r.application_id = p_application_id AND u.id IS DISTINCT FROM a.created_by
    ORDER BY 5 DESC, 3, 2, 1;
END;
$$;

CREATE OR REPLACE FUNCTION public.add_application_reviewer(p_application_id INT, p_email TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    reviewer_id INT;
BEGIN
    IF NOT public.is_apply_owner(p_application_id) THEN RAISE EXCEPTION 'application owner required'; END IF;
    PERFORM 1 FROM applications WHERE id = p_application_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'application not found'; END IF;
    SELECT u.id INTO reviewer_id FROM users AS u WHERE lower(u.email) = lower(btrim(p_email)) ORDER BY u.id LIMIT 1;
    IF reviewer_id IS NULL THEN RAISE EXCEPTION 'no user with that email'; END IF;
    IF NOT EXISTS (SELECT 1 FROM permissions WHERE user_id = reviewer_id AND permission = 'APPLICATIONS') THEN
        RAISE EXCEPTION 'that user needs the Applications permission first';
    END IF;
    INSERT INTO application_reviewers (application_id, user_id, added_by)
    VALUES (p_application_id, reviewer_id, public.current_user_id()) ON CONFLICT DO NOTHING;
    IF FOUND THEN
        PERFORM public.log_application_activity(p_application_id, 'reviewer_added',
            jsonb_build_object('user_id', reviewer_id));
    END IF;
END;
$$;

-- The old owner stays on as a reviewer.
CREATE OR REPLACE FUNCTION public.transfer_application_ownership(p_application_id INT, p_email TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    old_owner INT;
    new_owner INT;
BEGIN
    IF NOT public.is_apply_owner(p_application_id) THEN RAISE EXCEPTION 'application owner required'; END IF;
    SELECT created_by INTO old_owner FROM applications WHERE id = p_application_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'application not found'; END IF;
    SELECT u.id INTO new_owner FROM users AS u WHERE lower(u.email) = lower(btrim(p_email)) ORDER BY u.id LIMIT 1;
    IF new_owner IS NULL THEN RAISE EXCEPTION 'no user with that email'; END IF;
    IF new_owner IS NOT DISTINCT FROM old_owner THEN RAISE EXCEPTION 'they already own this application'; END IF;
    IF NOT EXISTS (SELECT 1 FROM permissions WHERE user_id = new_owner AND permission = 'APPLICATIONS') THEN
        RAISE EXCEPTION 'that user needs the Applications permission first';
    END IF;
    UPDATE applications SET created_by = new_owner WHERE id = p_application_id;
    DELETE FROM application_reviewers WHERE application_id = p_application_id AND user_id = new_owner;
    IF old_owner IS NOT NULL THEN
        INSERT INTO application_reviewers (application_id, user_id, added_by)
        VALUES (p_application_id, old_owner, public.current_user_id()) ON CONFLICT DO NOTHING;
    END IF;
    PERFORM public.log_application_activity(p_application_id, 'ownership_transferred',
        jsonb_build_object('from_user_id', old_owner, 'to_user_id', new_owner));
END;
$$;

CREATE OR REPLACE FUNCTION public.remove_application_reviewer(p_application_id INT, p_user_id INT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_apply_owner(p_application_id) THEN RAISE EXCEPTION 'application owner required'; END IF;
    DELETE FROM application_reviewers WHERE application_id = p_application_id AND user_id = p_user_id;
    IF FOUND THEN
        PERFORM public.log_application_activity(p_application_id, 'reviewer_removed',
            jsonb_build_object('user_id', p_user_id));
    END IF;
END;
$$;

-- Run by pg_cron as su-apply-close.
CREATE OR REPLACE FUNCTION public.close_expired_applications()
RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    closed_count INT;
BEGIN
    UPDATE applications SET status = 'closed' WHERE status = 'open' AND deadline <= now();
    GET DIAGNOSTICS closed_count = ROW_COUNT;
    RETURN closed_count;
END;
$$;

-- Run by pg_cron as su-apply-purge: keeps only this hour's check counts, and
-- unknown-ID tries until 30 days after release.
CREATE OR REPLACE FUNCTION public.purge_application_records()
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    DELETE FROM application_status_checks WHERE window_start < date_trunc('hour', now());
    DELETE FROM application_reveal_failures AS f USING applications AS a
    WHERE a.id = f.application_id AND a.results_released_at < now() - INTERVAL '30 days';
$$;

CREATE OR REPLACE FUNCTION public.set_application_creator()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF current_user IN ('anon', 'authenticated') THEN
        NEW.created_by := public.current_user_id();
    END IF;
    RETURN NEW;
END;
$$;
CREATE OR REPLACE TRIGGER set_application_creator BEFORE INSERT ON applications
    FOR EACH ROW EXECUTE PROCEDURE public.set_application_creator();

CREATE OR REPLACE FUNCTION public.guard_application_changes()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.status <> 'draft' THEN RAISE EXCEPTION 'only draft applications can be deleted'; END IF;
        RETURN OLD;
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status = 'open' AND NEW.deadline <= now() THEN
            RAISE EXCEPTION 'the deadline has already passed';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.public_id IS DISTINCT FROM OLD.public_id THEN
        RAISE EXCEPTION 'public_id cannot change';
    END IF;
    IF OLD.status <> 'draft' AND NEW.status = 'draft' THEN
        RAISE EXCEPTION 'an opened application cannot return to draft';
    END IF;
    IF OLD.status = 'draft' AND NEW.status = 'archived' THEN
        RAISE EXCEPTION 'delete a draft instead of archiving it';
    END IF;
    -- Migrations run without a JWT and skip this.
    IF OLD.status = 'open' AND public.current_user_id() IS NOT NULL AND NOT public.is_apply_owner(OLD.id)
       AND (NEW.form_url IS DISTINCT FROM OLD.form_url OR NEW.form_id_param IS DISTINCT FROM OLD.form_id_param) THEN
        RAISE EXCEPTION 'only the owner can change the form link while the application is open';
    END IF;
    IF NEW.anonymity IS DISTINCT FROM OLD.anonymity AND (OLD.status <> 'draft'
        OR EXISTS (SELECT 1 FROM application_viewers WHERE application_id = OLD.id)
        OR EXISTS (SELECT 1 FROM application_events WHERE application_id = OLD.id)
        OR EXISTS (SELECT 1 FROM application_reveals WHERE application_id = OLD.id)) THEN
        RAISE EXCEPTION 'anonymity cannot change after opening, views, events or reveals';
    END IF;
    IF OLD.results_released_at IS NOT NULL AND NEW.results_released_at IS NULL THEN
        RAISE EXCEPTION 'results_released_at cannot be cleared';
    END IF;
    IF (OLD.status = 'results_released' OR OLD.results_released_at IS NOT NULL)
       AND NEW.status NOT IN ('results_released', 'archived') THEN
        RAISE EXCEPTION 'released results can only be archived';
    END IF;
    IF OLD.status = 'archived' AND NEW.status NOT IN ('archived', 'closed') THEN
        RAISE EXCEPTION 'an archived application can only be unarchived to closed';
    END IF;
    IF NEW.status = 'open' AND OLD.status <> 'open' THEN
        -- a reopened window would show which viewers are new
        IF OLD.status <> 'draft' AND NEW.viewers_read_at IS NOT NULL THEN
            RAISE EXCEPTION 'this application can’t reopen because viewer emails were read';
        END IF;
        IF NEW.deadline <= now() THEN RAISE EXCEPTION 'the deadline has already passed'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE OR REPLACE TRIGGER guard_application_changes BEFORE INSERT OR UPDATE OR DELETE ON applications
    FOR EACH ROW EXECUTE PROCEDURE public.guard_application_changes();

-- Not SECURITY DEFINER: current_user is the API role here, but the owner inside
-- definer RPCs (so only release_application_results can release) and migrations.
CREATE OR REPLACE FUNCTION public.guard_application_release()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF current_user NOT IN ('anon', 'authenticated') THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status = 'results_released' OR NEW.results_released_at IS NOT NULL THEN
            RAISE EXCEPTION 'results can only be released with release_application_results';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.status = 'results_released' AND OLD.status <> 'results_released')
       OR NEW.results_released_at IS DISTINCT FROM OLD.results_released_at THEN
        RAISE EXCEPTION 'results can only be released with release_application_results';
    END IF;
    IF OLD.results_released_at IS NOT NULL AND (NEW.acceptance_md IS DISTINCT FROM OLD.acceptance_md
        OR NEW.rejection_md IS DISTINCT FROM OLD.rejection_md) THEN
        RAISE EXCEPTION 'decision messages cannot change after release';
    END IF;
    RETURN NEW;
END;
$$;
CREATE OR REPLACE TRIGGER guard_application_release BEFORE INSERT OR UPDATE ON applications
    FOR EACH ROW EXECUTE PROCEDURE public.guard_application_release();

-- API roles have no direct result writes; kept as a backstop.
CREATE OR REPLACE FUNCTION public.guard_application_results()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF current_user IN ('anon', 'authenticated') AND EXISTS (SELECT 1 FROM applications
        WHERE id IN (OLD.application_id, NEW.application_id) AND results_released_at IS NOT NULL) THEN
        RAISE EXCEPTION 'results cannot change after release';
    END IF;
    RETURN coalesce(NEW, OLD);
END;
$$;
CREATE OR REPLACE TRIGGER guard_application_results BEFORE INSERT OR UPDATE OR DELETE ON application_results
    FOR EACH ROW EXECUTE PROCEDURE public.guard_application_results();

CREATE OR REPLACE FUNCTION public.log_application_changes()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    changed_fields JSONB;
    changes JSONB;
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM public.log_application_activity(NEW.id, 'created',
            jsonb_build_object('title', NEW.title, 'status', NEW.status));
    ELSIF TG_OP = 'DELETE' THEN
        PERFORM public.log_application_activity(OLD.id, 'deleted', jsonb_build_object('title', OLD.title));
    ELSE
        IF NEW.status IS DISTINCT FROM OLD.status THEN
            PERFORM public.log_application_activity(NEW.id,
                CASE WHEN NEW.status = 'results_released' THEN 'results_released' ELSE 'status_changed' END,
                jsonb_build_object('from', OLD.status, 'to', NEW.status));
        END IF;
        IF NEW.opens_at IS DISTINCT FROM OLD.opens_at OR NEW.deadline IS DISTINCT FROM OLD.deadline THEN
            PERFORM public.log_application_activity(NEW.id, 'dates_changed', jsonb_build_object(
                'opens_at', NEW.opens_at, 'deadline', NEW.deadline,
                'previous_opens_at', OLD.opens_at, 'previous_deadline', OLD.deadline));
        END IF;
        SELECT coalesce(jsonb_agg(f.name ORDER BY f.ord), '[]'),
            coalesce(jsonb_object_agg(f.name, jsonb_build_object('from', f.old, 'to', f.new))
                FILTER (WHERE f.short), '{}')
        INTO changed_fields, changes
        FROM (VALUES
            (1, 'slug', OLD.slug, NEW.slug, TRUE),
            (2, 'title', OLD.title, NEW.title, TRUE),
            (3, 'organizer', OLD.organizer, NEW.organizer, TRUE),
            (4, 'form_url', OLD.form_url, NEW.form_url, TRUE),
            (5, 'form_id_param', OLD.form_id_param, NEW.form_id_param, TRUE),
            (6, 'anonymity', OLD.anonymity::TEXT, NEW.anonymity::TEXT, TRUE),
            (7, 'summary', OLD.summary, NEW.summary, FALSE),
            (8, 'description_md', OLD.description_md, NEW.description_md, FALSE),
            (9, 'acceptance_md', OLD.acceptance_md, NEW.acceptance_md, FALSE),
            (10, 'rejection_md', OLD.rejection_md, NEW.rejection_md, FALSE)
        ) AS f (ord, name, old, new, short)
        WHERE f.old IS DISTINCT FROM f.new;
        IF jsonb_array_length(changed_fields) > 0 THEN
            PERFORM public.log_application_activity(NEW.id, 'details_changed',
                jsonb_build_object('fields', changed_fields, 'changes', changes));
        END IF;
    END IF;
    RETURN NULL;
END;
$$;
CREATE OR REPLACE TRIGGER log_application_changes AFTER INSERT OR UPDATE OR DELETE ON applications
    FOR EACH ROW EXECUTE PROCEDURE public.log_application_changes();

-- A link made for one ID could show who opened it, so links go to everyone.
CREATE OR REPLACE FUNCTION public.guard_application_event_links()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF NEW.anonymity_id IS NOT NULL
       AND (NEW.title || ' ' || NEW.body_md) ~* '(https?://|mailto:|www\.|\]\()' THEN
        RAISE EXCEPTION 'messages sent to specific IDs can’t include links. Post links in an update to everyone instead.';
    END IF;
    RETURN NEW;
END;
$$;
CREATE OR REPLACE TRIGGER guard_application_event_links BEFORE INSERT OR UPDATE ON application_events
    FOR EACH ROW EXECUTE PROCEDURE public.guard_application_event_links();

-- Counts per kind only, never anonymity IDs.
CREATE OR REPLACE FUNCTION public.log_application_events()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO application_activity (application_id, actor_id, action, details)
        SELECT n.application_id, public.current_user_id(), 'events_posted',
            jsonb_build_object('kind', n.kind, 'broadcast', n.anonymity_id IS NULL, 'count', count(*))
        FROM new_events AS n GROUP BY n.application_id, n.kind, n.anonymity_id IS NULL;
    ELSE
        INSERT INTO application_activity (application_id, actor_id, action, details)
        SELECT o.application_id, public.current_user_id(), 'events_deleted',
            jsonb_build_object('kind', o.kind, 'broadcast', o.anonymity_id IS NULL, 'count', count(*))
        FROM old_events AS o GROUP BY o.application_id, o.kind, o.anonymity_id IS NULL;
    END IF;
    RETURN NULL;
END;
$$;
CREATE OR REPLACE TRIGGER log_application_events_insert AFTER INSERT ON application_events
    REFERENCING NEW TABLE AS new_events FOR EACH STATEMENT EXECUTE PROCEDURE public.log_application_events();
CREATE OR REPLACE TRIGGER log_application_events_delete AFTER DELETE ON application_events
    REFERENCING OLD TABLE AS old_events FOR EACH STATEMENT EXECUTE PROCEDURE public.log_application_events();

CREATE OR REPLACE FUNCTION public.log_application_permission()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF TG_OP IN ('INSERT', 'UPDATE') AND NEW.permission::TEXT = 'APPLICATIONS'
       AND (TG_OP = 'INSERT' OR OLD.permission::TEXT <> 'APPLICATIONS' OR OLD.user_id <> NEW.user_id) THEN
        PERFORM public.log_application_activity(NULL, 'permission_granted', jsonb_build_object('user_id', NEW.user_id));
    END IF;
    IF TG_OP IN ('DELETE', 'UPDATE') AND OLD.permission::TEXT = 'APPLICATIONS'
       AND (TG_OP = 'DELETE' OR NEW.permission::TEXT <> 'APPLICATIONS' OR OLD.user_id <> NEW.user_id) THEN
        PERFORM public.log_application_activity(NULL, 'permission_revoked', jsonb_build_object('user_id', OLD.user_id));
    END IF;
    RETURN NULL;
END;
$$;
CREATE OR REPLACE TRIGGER log_application_permission AFTER INSERT OR UPDATE OR DELETE ON permissions
    FOR EACH ROW EXECUTE PROCEDURE public.log_application_permission();

-- Function grants
-- No anonymous/default PUBLIC execution of helpers or RPCs.
DO $$
DECLARE
    signature TEXT;
BEGIN
    FOREACH signature IN ARRAY ARRAY[
        'current_user_id()', 'is_apply_admin()', 'is_apply_admin_for(integer)', 'is_apply_owner(integer)',
        'record_application_view(integer)',
        'get_my_application_events(integer,text)', 'get_application_broadcasts(integer)',
        'get_application_broadcasts_many(integer[])',
        'reveal_application_result(integer,text)', 'get_my_reveal_attempts(integer)',
        'list_reveal_lockouts(integer)', 'reset_reveal_attempts(integer,integer)',
        'get_my_anonymity_file()', 'set_my_anonymity_file(text)', 'replace_my_anonymity_file(text,text)',
        'get_my_anonymity_history()', 'restore_my_anonymity_file(text)',
        'import_application_ids(integer,text[],application_event_kind,text,text)',
        'post_application_broadcast(integer,application_event_kind,text,text)',
        'set_application_results(integer,text[],text[],timestamp with time zone)',
        'add_released_results(integer,text[],text[])', 'release_application_results(integer)',
        'get_application_people(integer)', 'get_application_viewer_emails(integer)',
        'claim_application_email(integer,text,text,boolean)', 'get_application_submission_counts()',
        'list_application_reviewers(integer)', 'add_application_reviewer(integer,text)',
        'transfer_application_ownership(integer,text)', 'remove_application_reviewer(integer,integer)'
    ]
    LOOP
        EXECUTE 'REVOKE ALL ON FUNCTION public.' || signature || ' FROM PUBLIC, anon';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.' || signature || ' TO authenticated';
    END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_application_changes(), public.guard_application_release(),
    public.guard_application_results(), public.guard_application_event_links(), public.touch_application(),
    public.set_application_creator(), public.log_application_changes(),
    public.log_application_events(), public.log_application_permission(),
    public.log_application_activity(integer, text, jsonb), public.read_application_viewers(integer),
    public.close_expired_applications(), public.purge_application_records() FROM PUBLIC, anon, authenticated;

-- Storage
-- Create a PUBLIC bucket named apply separately in Storage (see README).
CREATE POLICY "Enable public read access to application files"
ON storage.objects FOR SELECT TO anon, authenticated USING (bucket_id = 'apply');
-- heroes/ is the site-wide banner, so site ADMIN only. Others change only their own files.
CREATE POLICY "Allow application admins to upload files"
ON storage.objects FOR INSERT TO authenticated
WITH CHECK (bucket_id = 'apply' AND public.is_apply_admin()
    AND (name NOT LIKE 'heroes/%' OR public.is_admin(public.current_user_id())));
CREATE POLICY "Allow application admins to update files"
ON storage.objects FOR UPDATE TO authenticated
USING (bucket_id = 'apply' AND (public.is_admin(public.current_user_id())
    OR (public.is_apply_admin() AND owner_id = auth.uid()::TEXT AND name NOT LIKE 'heroes/%')))
WITH CHECK (bucket_id = 'apply' AND (public.is_admin(public.current_user_id())
    OR (public.is_apply_admin() AND owner_id = auth.uid()::TEXT AND name NOT LIKE 'heroes/%')));
CREATE POLICY "Allow application admins to delete files"
ON storage.objects FOR DELETE TO authenticated
USING (bucket_id = 'apply' AND (public.is_admin(public.current_user_id())
    OR (public.is_apply_admin() AND owner_id = auth.uid()::TEXT AND name NOT LIKE 'heroes/%')));

-- Scheduled jobs
-- cron.schedule replaces a job with the same name, so this is safe to rerun.
CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule('su-apply-close', '*/5 * * * *', 'SELECT public.close_expired_applications()');
SELECT cron.schedule('su-apply-purge', '7 * * * *', 'SELECT public.purge_application_records()');

-- ============================================================
-- Site permissions: CLUBS and OPPORTUNITIES
-- ============================================================

-- Splits site admin work into permissions that ADMIN hands out from the
-- Permissions page. ADMIN still passes every check.
--   CLUBS          clubs, charters, strikes, messages, announcements, rooms
--   OPPORTUNITIES  opportunities and bulletin imports
-- Users and settings stay ADMIN-only; section 6 opens the club log and
-- analytics to CLUBS.


CREATE OR REPLACE FUNCTION public.caller_has_site_perm(perm site_perms)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.users u
        JOIN public.permissions p ON p.user_id = u.id
        WHERE u.email = (auth.jwt() ->> 'email')
          AND p.permission IN ('ADMIN', perm)
    );
$$;

REVOKE ALL ON FUNCTION public.caller_has_site_perm(site_perms) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.caller_has_site_perm(site_perms) TO authenticated, service_role;

DO $$
DECLARE
    pol record;
    q text;
    c text;
BEGIN
    FOR pol IN
        SELECT schemaname, tablename, policyname, qual, with_check
        FROM pg_policies
        WHERE (schemaname = 'public' AND tablename IN (
                'announcements', 'attendance', 'meetings', 'memberships', 'organizationedits',
                'organizations', 'orgmessages', 'pending_advisors', 'posts', 'room_blocks',
                'room_grants', 'rooms', 'strikes'))
           OR (schemaname = 'storage' AND tablename = 'objects')
    LOOP
        q := replace(pol.qual, 'caller_is_site_admin()', 'caller_has_site_perm(''CLUBS''::site_perms)');
        c := replace(pol.with_check, 'caller_is_site_admin()', 'caller_has_site_perm(''CLUBS''::site_perms)');
        IF q IS DISTINCT FROM pol.qual THEN
            EXECUTE format('ALTER POLICY %I ON %I.%I USING (%s)', pol.policyname, pol.schemaname, pol.tablename, q);
        END IF;
        IF c IS DISTINCT FROM pol.with_check THEN
            EXECUTE format('ALTER POLICY %I ON %I.%I WITH CHECK (%s)', pol.policyname, pol.schemaname, pol.tablename, c);
        END IF;
    END LOOP;

    FOR pol IN
        SELECT tablename, policyname FROM pg_policies
        WHERE schemaname = 'public' AND tablename LIKE 'opportunit%'
          AND policyname = 'Enable all access to site admins'
    LOOP
        EXECUTE format(
            'ALTER POLICY %I ON public.%I USING ((SELECT caller_has_site_perm(''OPPORTUNITIES''::site_perms))) '
            'WITH CHECK ((SELECT caller_has_site_perm(''OPPORTUNITIES''::site_perms)))',
            pol.policyname, pol.tablename);
    END LOOP;
END $$;

DO $$
DECLARE
    fn record;
    def text;
BEGIN
    FOR fn IN
        SELECT p.oid, p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname IN (
            'block_rooms', 'caller_leads_org', 'check_room_block', 'delete_room', 'force_reserve',
            'get_room_share_partners', 'guard_membership_role', 'guard_organization_review',
            'invite_room_share', 'room_meeting_cap', 'update_room', 'attendance_self_checkin_marks',
            'meeting_checkin_code', 'set_organization_late_after', 'import_opportunity_bulletin',
            'update_opportunity')
    LOOP
        def := pg_get_functiondef(fn.oid);
        IF fn.proname IN ('import_opportunity_bulletin', 'update_opportunity') THEN
            def := replace(def, 'p.permission = ''ADMIN''', 'p.permission IN (''ADMIN'', ''OPPORTUNITIES'')');
        ELSE
            def := replace(def, 'caller_is_site_admin()', 'caller_has_site_perm(''CLUBS'')');
            def := replace(def, 'p.permission = ''ADMIN''', 'p.permission IN (''ADMIN'', ''CLUBS'')');
            def := replace(def, 'permissions.permission = ''ADMIN''', 'permissions.permission IN (''ADMIN'', ''CLUBS'')');
        END IF;
        EXECUTE def;
    END LOOP;
END $$;

-- keep at least one site admin
CREATE OR REPLACE FUNCTION public.guard_last_site_admin()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
    IF OLD.permission = 'ADMIN'
        AND (TG_OP = 'DELETE' OR NEW.permission <> 'ADMIN' OR NEW.user_id <> OLD.user_id)
        AND NOT EXISTS (SELECT 1 FROM permissions WHERE permission = 'ADMIN' AND id <> OLD.id) THEN
        RAISE EXCEPTION 'The site needs at least one admin.';
    END IF;
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

DROP TRIGGER IF EXISTS guard_last_site_admin ON public.permissions;
CREATE TRIGGER guard_last_site_admin BEFORE UPDATE OR DELETE ON public.permissions
    FOR EACH ROW EXECUTE FUNCTION public.guard_last_site_admin();

-- logs staff actions; permission changes are new
DO $$
DECLARE def text;
BEGIN
    def := pg_get_functiondef('public.log_admin_table_change'::regproc);
    def := replace(def, 'NOT public.caller_is_site_admin()', 'NOT public.caller_has_site_perm(''CLUBS'')');
    IF position('''permissions''' IN def) = 0 THEN
        def := replace(def, $old$    IF TG_TABLE_NAME = 'users' THEN$old$, $new$    IF TG_TABLE_NAME = 'permissions' THEN
        INSERT INTO admin_actions (actor_id, action, target_type, target_id, details)
        SELECT actor,
               CASE TG_OP WHEN 'INSERT' THEN 'grant_permission' ELSE 'remove_permission' END,
               'user', u.id,
               jsonb_build_object('name', trim(u.first_name || ' ' || u.last_name),
                   'permission', CASE TG_OP WHEN 'INSERT' THEN NEW.permission ELSE OLD.permission END)
        FROM users u
        WHERE u.id = CASE TG_OP WHEN 'INSERT' THEN NEW.user_id ELSE OLD.user_id END;
    ELSIF TG_TABLE_NAME = 'users' THEN$new$);
    END IF;
    EXECUTE def;
END $$;

DROP TRIGGER IF EXISTS log_admin_permissions ON public.permissions;
CREATE TRIGGER log_admin_permissions AFTER INSERT OR DELETE ON public.permissions
    FOR EACH ROW EXECUTE FUNCTION public.log_admin_table_change();


-- ============================================================
-- Application colors
-- ============================================================

-- Each application can have a color, shown as the edge of its row so similar
-- applications are easy to tell apart. Safe to re-run.


ALTER TABLE public.applications ADD COLUMN IF NOT EXISTS color text;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'applications_color_check') THEN
        ALTER TABLE public.applications ADD CONSTRAINT applications_color_check
            CHECK (color IS NULL OR color ~ '^#[0-9a-f]{6}$');
    END IF;
END $$;

GRANT INSERT (color), UPDATE (color) ON public.applications TO authenticated;

CREATE OR REPLACE FUNCTION public.touch_application()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF (NEW.slug, NEW.title, NEW.organizer, NEW.summary, NEW.description_md, NEW.form_url, NEW.form_id_param,
        NEW.anonymity, NEW.status, NEW.opens_at, NEW.deadline, NEW.acceptance_md, NEW.rejection_md, NEW.color)
       IS DISTINCT FROM (OLD.slug, OLD.title, OLD.organizer, OLD.summary, OLD.description_md, OLD.form_url,
        OLD.form_id_param, OLD.anonymity, OLD.status, OLD.opens_at, OLD.deadline, OLD.acceptance_md, OLD.rejection_md,
        OLD.color) THEN
        NEW.updated_at := clock_timestamp();
    ELSE
        NEW.updated_at := OLD.updated_at;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE VIEW public.applications_public WITH (security_barrier = TRUE) AS
SELECT a.id, a.public_id, a.slug, a.title, a.organizer, a.summary, a.description_md,
    CASE WHEN v.form_visible THEN a.form_url END AS form_url,
    CASE WHEN v.form_visible THEN a.form_id_param END AS form_id_param,
    a.anonymity, a.status, a.opens_at, a.deadline, a.results_released_at,
    a.created_at, a.updated_at, a.color
FROM public.applications AS a
CROSS JOIN LATERAL (SELECT public.is_apply_admin_for(a.id) AS can_manage) AS m
CROSS JOIN LATERAL (SELECT m.can_manage OR (a.status = 'open'
    AND (a.opens_at IS NULL OR a.opens_at <= now()) AND (a.deadline IS NULL OR a.deadline > now())) AS form_visible) AS v
WHERE (a.status <> 'draft' AND (a.status <> 'archived' OR a.results_released_at IS NOT NULL)) OR m.can_manage;

-- ============================================================
-- Account to Anonymity ID links and personal emails
-- ============================================================

-- Links each account to its Anonymity ID per application, server-side only.
-- Organizers and reviewers never see it; people with database access can.
-- It lets Epsilon email students about their own updates and results, and
-- show updates on any device without re-entering the ID. Safe to re-run.


CREATE TABLE IF NOT EXISTS public.application_links (
    user_id        INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    anonymity_id   CHAR(8) NOT NULL CHECK (anonymity_id ~ '^[0-9A-F]{8}$'),
    created_at     TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (user_id, application_id)
);
CREATE INDEX IF NOT EXISTS application_links_lookup ON public.application_links (application_id, anonymity_id);

-- one pending email per account, application and kind; sent rows are kept a week
CREATE TABLE IF NOT EXISTS public.application_notifications (
    id             SERIAL PRIMARY KEY,
    user_id        INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    application_id INT NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
    kind           TEXT NOT NULL CHECK (kind IN ('update', 'result')),
    created_at     TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    sent_at        TIMESTAMPTZ,
    claim_id       UUID,
    claimed_at     TIMESTAMPTZ,
    updated_during_send BOOLEAN NOT NULL DEFAULT FALSE
);
CREATE UNIQUE INDEX IF NOT EXISTS application_notifications_pending
    ON public.application_notifications (user_id, application_id, kind) WHERE sent_at IS NULL;

ALTER TABLE public.application_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.application_notifications ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.application_links, public.application_notifications FROM PUBLIC, anon, authenticated;

-- people who already viewed a result are linked with the ID they used
INSERT INTO public.application_links (user_id, application_id, anonymity_id, created_at)
SELECT DISTINCT ON (r.user_id, r.application_id) r.user_id, r.application_id, r.anonymity_id, r.created_at
FROM public.application_reveals AS r
ORDER BY r.user_id, r.application_id, r.created_at
ON CONFLICT DO NOTHING;

-- Called when the student's browser makes the ID. A new secret means a new ID.
CREATE OR REPLACE FUNCTION public.link_my_application(p_application_id INT, p_anonymity_id TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
    normalized_id TEXT := upper(p_anonymity_id);
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    IF normalized_id IS NULL OR normalized_id !~ '^[0-9A-F]{8}$' THEN
        RAISE EXCEPTION 'invalid anonymity id';
    END IF;
    PERFORM 1 FROM applications WHERE id = p_application_id AND status <> 'draft';
    IF NOT FOUND THEN RAISE EXCEPTION 'application not available'; END IF;
    INSERT INTO application_links (user_id, application_id, anonymity_id)
    VALUES (caller_id, p_application_id, normalized_id)
    ON CONFLICT (user_id, application_id) DO UPDATE SET anonymity_id = EXCLUDED.anonymity_id
    WHERE application_links.anonymity_id <> EXCLUDED.anonymity_id;
END;
$$;

-- Updates for every linked application, newest first. Counts toward the
-- hourly status-check limit like a single check.
CREATE OR REPLACE FUNCTION public.get_my_linked_updates()
RETURNS TABLE(application_id INT, kind application_event_kind, title TEXT, body_md TEXT,
    created_at TIMESTAMPTZ, is_broadcast BOOLEAN)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    caller_id INT := public.current_user_id();
    call_count INT;
BEGIN
    IF caller_id IS NULL THEN RAISE EXCEPTION 'user not found'; END IF;
    INSERT INTO application_status_checks AS c (user_id, window_start, calls)
    VALUES (caller_id, date_trunc('hour', now()), 1)
    ON CONFLICT (user_id) DO UPDATE
    SET calls = CASE WHEN c.window_start = EXCLUDED.window_start THEN c.calls + 1 ELSE 1 END,
        window_start = EXCLUDED.window_start
    RETURNING c.calls INTO call_count;
    IF call_count > 100 THEN RAISE EXCEPTION 'too many status checks, try again later'; END IF;
    RETURN QUERY SELECT e.application_id, e.kind, e.title, e.body_md, e.created_at, e.anonymity_id IS NULL
    FROM application_links AS l
    JOIN applications AS a ON a.id = l.application_id AND a.status <> 'draft'
    JOIN application_events AS e ON e.application_id = l.application_id
        AND (e.anonymity_id = l.anonymity_id OR e.anonymity_id IS NULL)
    WHERE l.user_id = caller_id
    ORDER BY e.created_at DESC, e.id DESC;
END;
$$;

-- This account's linked applications: whether results are out and whether it viewed one.
CREATE OR REPLACE FUNCTION public.get_my_links()
RETURNS TABLE(application_id INT, released BOOLEAN, viewed BOOLEAN)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT l.application_id,
        a.results_released_at IS NOT NULL AND a.status IN ('results_released', 'archived'),
        EXISTS (SELECT 1 FROM application_reveals AS r
            WHERE r.application_id = l.application_id AND r.user_id = l.user_id AND r.purpose = 'result')
    FROM application_links AS l
    JOIN applications AS a ON a.id = l.application_id AND a.status <> 'draft'
    WHERE l.user_id = public.current_user_id();
$$;

CREATE OR REPLACE FUNCTION public.queue_application_notification(p_user_id INT, p_application_id INT, p_kind TEXT)
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    INSERT INTO application_notifications (user_id, application_id, kind)
    VALUES (p_user_id, p_application_id, p_kind)
    ON CONFLICT (user_id, application_id, kind) WHERE sent_at IS NULL
    DO UPDATE SET updated_during_send = TRUE WHERE application_notifications.claim_id IS NOT NULL;
$$;

-- A message to an ID emails whoever is linked to it; a post to everyone emails
-- everyone linked. The release post is left to the result email.
CREATE OR REPLACE FUNCTION public.notify_application_event()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NEW.anonymity_id IS NULL AND NEW.kind = 'review' THEN RETURN NEW; END IF;
    PERFORM public.queue_application_notification(l.user_id, l.application_id, 'update')
    FROM application_links AS l
    WHERE l.application_id = NEW.application_id
      AND (NEW.anonymity_id IS NULL OR l.anonymity_id = NEW.anonymity_id);
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS notify_application_event ON public.application_events;
CREATE TRIGGER notify_application_event AFTER INSERT ON public.application_events
    FOR EACH ROW EXECUTE FUNCTION public.notify_application_event();

CREATE OR REPLACE FUNCTION public.notify_application_release()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    PERFORM public.queue_application_notification(l.user_id, l.application_id, 'result')
    FROM application_links AS l
    JOIN application_results AS r ON r.application_id = l.application_id AND r.anonymity_id = l.anonymity_id
    WHERE l.application_id = NEW.id;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS notify_application_release ON public.applications;
CREATE TRIGGER notify_application_release AFTER UPDATE OF results_released_at ON public.applications
    FOR EACH ROW WHEN (OLD.results_released_at IS NULL AND NEW.results_released_at IS NOT NULL)
    EXECUTE FUNCTION public.notify_application_release();

-- decisions added after release
CREATE OR REPLACE FUNCTION public.notify_late_result()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    PERFORM public.queue_application_notification(l.user_id, l.application_id, 'result')
    FROM application_links AS l
    JOIN applications AS a ON a.id = l.application_id AND a.results_released_at IS NOT NULL
    WHERE l.application_id = NEW.application_id AND l.anonymity_id = NEW.anonymity_id;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS notify_late_result ON public.application_results;
CREATE TRIGGER notify_late_result AFTER INSERT ON public.application_results
    FOR EACH ROW EXECUTE FUNCTION public.notify_late_result();

-- A crashed sender leaves a lease that another worker can take over.
CREATE OR REPLACE FUNCTION public.claim_application_notifications(p_claim UUID, p_limit INT)
RETURNS TABLE(id INT, email TEXT, first_name TEXT, kind TEXT, title TEXT, slug TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF p_claim IS NULL THEN RAISE EXCEPTION 'missing claim'; END IF;
    DELETE FROM application_notifications WHERE sent_at < now() - INTERVAL '7 days';
    RETURN QUERY
    WITH picked AS (
        SELECT n.id FROM application_notifications AS n
        JOIN applications AS a ON a.id = n.application_id
        WHERE n.sent_at IS NULL AND a.status <> 'draft'
          AND (n.claim_id IS NULL OR n.claimed_at < now() - INTERVAL '10 minutes')
        ORDER BY coalesce(n.claimed_at, n.created_at), n.id
        LIMIT least(greatest(p_limit, 1), 500) FOR UPDATE OF n SKIP LOCKED
    ), claimed AS (
        UPDATE application_notifications AS n
        SET claim_id = p_claim, claimed_at = now(), updated_during_send = FALSE
        FROM picked WHERE n.id = picked.id
        RETURNING n.id, n.user_id, n.application_id, n.kind
    )
    SELECT c.id, u.email::TEXT, u.first_name::TEXT, c.kind, a.title, a.slug
    FROM claimed AS c JOIN users AS u ON u.id = c.user_id JOIN applications AS a ON a.id = c.application_id;
END;
$$;

-- New updates that arrived while sending still need an email.
CREATE OR REPLACE FUNCTION public.finish_application_notifications(p_claim UUID, p_sent INT[])
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    UPDATE application_notifications
    SET sent_at = CASE WHEN id = ANY(p_sent) AND NOT updated_during_send THEN now() END,
        claim_id = NULL, updated_during_send = FALSE
    WHERE claim_id = p_claim;
$$;

REVOKE ALL ON FUNCTION public.link_my_application(integer, text), public.get_my_linked_updates(),
    public.get_my_links() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.link_my_application(integer, text), public.get_my_linked_updates(),
    public.get_my_links() TO authenticated;
REVOKE ALL ON FUNCTION public.queue_application_notification(integer, integer, text),
    public.notify_application_event(), public.notify_application_release(), public.notify_late_result(),
    public.claim_application_notifications(uuid, integer), public.finish_application_notifications(uuid, integer[])
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_application_notifications(uuid, integer),
    public.finish_application_notifications(uuid, integer[]) TO service_role;

-- ============================================================
-- Images in club posts and announcements
-- ============================================================

-- Images in club posts and site announcements.
-- They go in the public-files bucket (images only, 5 MB, see 057):
--   post-images/<org id>/<file>   anyone who can post for that club
--   announcement-images/<file>    site staff who manage announcements
-- Names are random, so a link to one is hard to guess.

DROP POLICY IF EXISTS "Allow club leaders to upload post images" ON storage.objects;
CREATE POLICY "Allow club leaders to upload post images"
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'public-files'
    AND (storage.foldername(name))[1] = 'post-images'
    AND array_length(storage.foldername(name), 1) = 2
    AND (storage.foldername(name))[2] ~ '^[0-9]+$'
    AND (storage.foldername(name))[2]::integer IN (
        SELECT public.caller_organizations('{ADMIN,CREATOR,ADVISOR}')
    )
    -- same rule as posting: approved clubs, or a site admin
    AND (
        (SELECT public.caller_is_site_admin())
        OR EXISTS (
            SELECT 1 FROM public.organizations o
            -- objects.name, not the club's name
            WHERE o.id::text = (storage.foldername(objects.name))[2]
              AND o.state IN ('UNLOCKED', 'ADMIN')
        )
    )
);

DROP POLICY IF EXISTS "Allow announcement staff to upload images" ON storage.objects;
CREATE POLICY "Allow announcement staff to upload images"
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'public-files'
    AND (storage.foldername(name))[1] = 'announcement-images'
    AND array_length(storage.foldername(name), 1) = 1
    AND (SELECT public.caller_has_site_perm('CLUBS'))
);

-- ============================================================
-- Club admin: activity log and analytics for CLUBS staff
-- ============================================================

-- Club staff (CLUBS) read the club half of the admin log and the analytics; site admins read everything.

CREATE OR REPLACE FUNCTION public.is_club_action(action TEXT)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
    SELECT action = ANY (ARRAY[
        'approve_charter', 'reject_charter', 'approve_charter_edit', 'reject_charter_edit', 'delete_charter',
        'issue_strike', 'delete_strike',
        'create_room', 'update_room', 'delete_room', 'grant_room', 'remove_room_grant',
        'force_reserve', 'block_rooms', 'unblock_room',
        'post_announcement', 'edit_announcement', 'delete_announcement', 'pin_announcement', 'unpin_announcement'
    ]);
$$;
REVOKE ALL ON FUNCTION public.is_club_action(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_club_action(TEXT) TO authenticated, service_role;

DROP POLICY IF EXISTS "Site admins can read the admin log" ON public.admin_actions;
DROP POLICY IF EXISTS "Admins read the admin log; club staff read club actions" ON public.admin_actions;
CREATE POLICY "Admins read the admin log; club staff read club actions"
    ON public.admin_actions FOR SELECT TO authenticated
    USING (
        (SELECT public.caller_is_site_admin())
        OR ((SELECT public.caller_has_site_perm('CLUBS')) AND public.is_club_action(action))
    );

DROP FUNCTION IF EXISTS public.admin_action_filters();
-- p_area: 'clubs' lists people from the club log, 'site' from the rest
CREATE OR REPLACE FUNCTION public.admin_action_filters(p_area TEXT DEFAULT 'site')
RETURNS JSONB
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = 'public'
AS $$
DECLARE
    clubs BOOLEAN := p_area = 'clubs';
BEGIN
    IF p_area NOT IN ('clubs', 'site') THEN
        RAISE EXCEPTION 'Unknown log' USING ERRCODE = '22023';
    END IF;
    IF NOT (CASE WHEN clubs THEN public.caller_has_site_perm('CLUBS') ELSE public.caller_is_site_admin() END) THEN
        RAISE EXCEPTION 'You can''t see this log' USING ERRCODE = '42501';
    END IF;

    RETURN jsonb_build_object(
        'actors', (
            SELECT coalesce(jsonb_agg(jsonb_build_object(
                'id', u.id, 'name', trim(u.first_name || ' ' || u.last_name)
            ) ORDER BY u.first_name, u.last_name), '[]')
            FROM users u
            WHERE u.id IN (
                SELECT DISTINCT actor_id FROM admin_actions
                WHERE public.is_club_action(action) = clubs
            )
        )
    );
END;
$$;
REVOKE ALL ON FUNCTION public.admin_action_filters(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_action_filters(TEXT) TO authenticated;

-- Analytics moved to Clubs admin: CLUBS staff can read it too. Same body as 057, new check.
CREATE OR REPLACE FUNCTION public.su_analytics(weeks integer DEFAULT 12)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    tz constant text := 'America/New_York';
    today date := (now() AT TIME ZONE tz)::date;
    first_week date;
    window_start timestamptz;
    result jsonb;
BEGIN
    IF NOT public.caller_has_site_perm('CLUBS') THEN
        RAISE EXCEPTION 'Only club staff can see analytics' USING ERRCODE = '42501';
    END IF;

    weeks := least(greatest(coalesce(weeks, 12), 1), 52);
    first_week := date_trunc('week', today)::date - (weeks - 1) * 7;
    window_start := first_week::timestamp AT TIME ZONE tz;

    WITH
    past AS (
        SELECT m.id, m.organization_id, m.room_id,
               (m.start_time AT TIME ZONE tz)::date AS day
        FROM meetings m
        WHERE m.start_time >= window_start AND m.start_time < now()
    ),
    -- weekdays each room is open for booking, minus blocked days
    open_days AS (
        SELECT r.id AS room_id, d::date AS day
        FROM rooms r
        CROSS JOIN generate_series(first_week, today, interval '1 day') d
        WHERE extract(isodow FROM d) <= 5
          AND trim(to_char(d, 'FMDAY')) = ANY (string_to_array(r.available_days, ', '))
          AND NOT EXISTS (
              SELECT 1 FROM room_blocks b WHERE b.room_id = r.id AND b.blocked_on = d::date
          )
    ),
    booked_open AS (
        SELECT DISTINCT o.room_id, o.day
        FROM open_days o
        JOIN past p ON p.room_id = o.room_id AND p.day = o.day
    ),
    taken AS (
        SELECT p.id, p.organization_id, count(a.id) AS attendees
        FROM past p
        JOIN attendance a ON a.meeting_id = p.id
        GROUP BY p.id, p.organization_id
    ),
    roster AS (
        SELECT organization_id, count(*) AS members
        FROM memberships
        WHERE active AND role <> 'ADVISOR'
        GROUP BY organization_id
    )
    SELECT jsonb_build_object(
        'generated_at', now(),
        'weeks', weeks,
        'since', first_week,
        'clubs_by_state', (
            SELECT coalesce(jsonb_agg(jsonb_build_object('state', state, 'count', n) ORDER BY n DESC), '[]')
            FROM (SELECT state::text AS state, count(*) AS n FROM organizations GROUP BY state) s
        ),
        'clubs_meeting', (SELECT count(DISTINCT organization_id) FROM past),
        'meetings_per_week', (
            SELECT jsonb_agg(jsonb_build_object('week', w::date, 'count', coalesce(c.n, 0)) ORDER BY w)
            FROM generate_series(first_week, date_trunc('week', today)::date, interval '7 days') w
            LEFT JOIN (
                SELECT date_trunc('week', m.start_time AT TIME ZONE tz)::date AS wk, count(*) AS n
                FROM meetings m
                WHERE m.start_time >= window_start
                  AND m.start_time < (date_trunc('week', today)::date + 7)::timestamp AT TIME ZONE tz
                GROUP BY 1
            ) c ON c.wk = w::date
        ),
        'busiest_rooms', (
            SELECT coalesce(jsonb_agg(x ORDER BY (x ->> 'meetings')::int DESC, x ->> 'room'), '[]')
            FROM (
                SELECT jsonb_build_object(
                    'room', r.name,
                    'meetings', count(*),
                    'open_days', (SELECT count(*) FROM open_days o WHERE o.room_id = r.id),
                    'booked_days', (SELECT count(*) FROM booked_open b WHERE b.room_id = r.id)
                ) AS x
                FROM past p JOIN rooms r ON r.id = p.room_id
                GROUP BY r.id, r.name
                ORDER BY count(*) DESC, r.name
                LIMIT 10
            ) t
        ),
        'room_days_open', (SELECT count(*) FROM open_days),
        'room_days_booked', (SELECT count(*) FROM booked_open),
        'meetings_held', (SELECT count(*) FROM past),
        'meetings_with_attendance', (SELECT count(*) FROM taken),
        'attendees', (SELECT coalesce(sum(attendees), 0) FROM taken),
        'expected', (
            SELECT coalesce(sum(greatest(coalesce(r.members, 0), t.attendees)), 0)
            FROM taken t LEFT JOIN roster r ON r.organization_id = t.organization_id
        )
    ) INTO result;

    RETURN result;
END;
$$;
REVOKE ALL ON FUNCTION public.su_analytics(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.su_analytics(integer) TO authenticated;

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('067', '067_SU_APPLICATIONS.sql', current_user)
ON CONFLICT (version) DO NOTHING;

NOTIFY pgrst, 'reload schema';

COMMIT;
