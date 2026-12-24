BEGIN;

-- Queued application emails used to go out only from an organizer's open tab.
-- pg_cron now calls apply-notify whenever some are waiting.
CREATE EXTENSION IF NOT EXISTS pg_net;
REVOKE ALL ON SCHEMA net FROM PUBLIC, anon, authenticated;

-- the function checks this secret, so only the database can drain the queue
CREATE TABLE IF NOT EXISTS private.application_email_worker (
    id     BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),
    url    TEXT NOT NULL DEFAULT 'http://kong:8000/functions/v1/apply-notify',
    secret TEXT NOT NULL DEFAULT replace(gen_random_uuid()::TEXT || gen_random_uuid()::TEXT, '-', '')
);
REVOKE ALL ON private.application_email_worker FROM PUBLIC, anon, authenticated, service_role;
INSERT INTO private.application_email_worker DEFAULT VALUES ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION public.is_application_email_worker(p_secret TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (SELECT 1 FROM private.application_email_worker WHERE secret = p_secret);
$$;

-- Unsent for three days is no longer news; it also keeps a backlog from going
-- out when sending is first turned on. Failed emails wait 30 minutes to retry.
CREATE OR REPLACE FUNCTION public.run_application_email_worker()
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    DELETE FROM application_notifications
    WHERE sent_at < now() - INTERVAL '7 days'
       OR (sent_at IS NULL AND created_at < now() - INTERVAL '3 days'
           AND (claim_id IS NULL OR claimed_at < now() - INTERVAL '30 minutes'));
    IF EXISTS (SELECT 1 FROM application_notifications AS n
        JOIN applications AS a ON a.id = n.application_id AND a.status <> 'draft'
        WHERE n.sent_at IS NULL
          AND (n.claimed_at IS NULL OR n.claimed_at < now() - INTERVAL '30 minutes')) THEN
        PERFORM net.http_post(
            url := w.url,
            body := '{}'::JSONB,
            headers := jsonb_build_object('Content-Type', 'application/json', 'x-apply-worker', w.secret),
            timeout_milliseconds := 55000)
        FROM private.application_email_worker AS w;
    END IF;
END;
$$;

-- new news restarts the clock and the retry wait
CREATE OR REPLACE FUNCTION public.queue_application_notification(p_user_id INT, p_application_id INT, p_kind TEXT)
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    INSERT INTO application_notifications AS n (user_id, application_id, kind)
    VALUES (p_user_id, p_application_id, p_kind)
    ON CONFLICT (user_id, application_id, kind) WHERE sent_at IS NULL
    DO UPDATE SET created_at = now(),
        updated_during_send = n.claim_id IS NOT NULL,
        claimed_at = CASE WHEN n.claim_id IS NOT NULL THEN n.claimed_at END;
$$;

CREATE OR REPLACE FUNCTION public.claim_application_notifications(p_claim UUID, p_limit INT, p_after INT DEFAULT 0)
RETURNS TABLE(id INT, email TEXT, first_name TEXT, kind TEXT, title TEXT, slug TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF p_claim IS NULL THEN RAISE EXCEPTION 'missing claim'; END IF;
    RETURN QUERY
    WITH picked AS (
        SELECT n.id FROM application_notifications AS n
        JOIN applications AS a ON a.id = n.application_id
        WHERE n.id > p_after AND n.sent_at IS NULL AND a.status <> 'draft'
          AND n.created_at > now() - INTERVAL '3 days'
          AND (n.claimed_at IS NULL OR n.claimed_at < now() - INTERVAL '30 minutes')
        ORDER BY n.id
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

CREATE OR REPLACE FUNCTION public.finish_application_notifications(p_claim UUID, p_sent INT[])
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    UPDATE application_notifications
    SET sent_at = CASE WHEN id = ANY(p_sent) AND NOT updated_during_send THEN now() END,
        claimed_at = CASE WHEN NOT updated_during_send THEN claimed_at END,
        claim_id = NULL, updated_during_send = FALSE
    WHERE claim_id = p_claim;
$$;

REVOKE ALL ON FUNCTION public.is_application_email_worker(TEXT), public.run_application_email_worker()
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.is_application_email_worker(TEXT) TO service_role;

SELECT cron.schedule('su-apply-email', '* * * * *', 'SELECT public.run_application_email_worker()');

-- Unarchiving a released application isn't a second release.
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
                CASE WHEN NEW.status = 'results_released' AND OLD.status <> 'archived' THEN 'results_released' ELSE 'status_changed' END,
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

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('071', '071_APPLICATION_EMAIL_WORKER.sql', current_user);

NOTIFY pgrst, 'reload schema';
COMMIT;
