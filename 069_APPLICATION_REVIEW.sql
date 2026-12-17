BEGIN;

CREATE OR REPLACE FUNCTION public.guard_last_site_admin()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
    IF OLD.permission = 'ADMIN'
        AND (TG_OP = 'DELETE' OR NEW.permission <> 'ADMIN' OR NEW.user_id <> OLD.user_id) THEN
        -- Serialize competing removals before counting the remaining admins.
        PERFORM pg_advisory_xact_lock(69001, 1);
        IF NOT EXISTS (SELECT 1 FROM permissions WHERE permission = 'ADMIN' AND id <> OLD.id) THEN
            RAISE EXCEPTION 'The site needs at least one admin.';
        END IF;
    END IF;
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

DROP FUNCTION public.record_application_view(integer);
CREATE OR REPLACE FUNCTION public.record_application_view(p_application_id INT)
RETURNS BOOLEAN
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
        RETURN TRUE;
    END IF;
    RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.record_application_view(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_application_view(integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_my_links()
RETURNS TABLE(application_id INT, released BOOLEAN, viewed BOOLEAN)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT l.application_id,
        a.results_released_at IS NOT NULL AND a.status IN ('results_released', 'archived')
            AND EXISTS (SELECT 1 FROM application_results AS d
                WHERE d.application_id = l.application_id AND d.anonymity_id = l.anonymity_id),
        EXISTS (SELECT 1 FROM application_reveals AS r
            WHERE r.application_id = l.application_id AND r.user_id = l.user_id AND r.purpose = 'result')
    FROM application_links AS l
    JOIN applications AS a ON a.id = l.application_id AND a.status <> 'draft'
    WHERE l.user_id = public.current_user_id();
$$;

DROP FUNCTION public.release_application_results(integer);
CREATE OR REPLACE FUNCTION public.release_application_results(p_application_id INT,
    p_expected_saved_at TIMESTAMPTZ, p_expected_updated_at TIMESTAMPTZ)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    app RECORD;
    undecided INT;
BEGIN
    IF NOT public.is_apply_admin_for(p_application_id) THEN RAISE EXCEPTION 'application admin required'; END IF;
    SELECT a.acceptance_md, a.rejection_md, a.results_saved_at, a.updated_at INTO app
    FROM applications AS a WHERE a.id = p_application_id AND a.status = 'closed' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'application must be closed'; END IF;
    IF app.results_saved_at IS DISTINCT FROM p_expected_saved_at OR app.updated_at IS DISTINCT FROM p_expected_updated_at THEN
        RAISE EXCEPTION 'results changed before release';
    END IF;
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

REVOKE ALL ON FUNCTION public.release_application_results(integer, timestamptz, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.release_application_results(integer, timestamptz, timestamptz) TO authenticated;

CREATE OR REPLACE FUNCTION public.add_released_results(
    p_application_id INT, p_accepted TEXT[], p_rejected TEXT[])
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    accepted_ids TEXT[];
    rejected_ids TEXT[];
    app RECORD;
    added_accepted INT;
    added_rejected INT;
BEGIN
    IF NOT public.is_apply_owner(p_application_id) THEN RAISE EXCEPTION 'application owner required'; END IF;
    SELECT acceptance_md, rejection_md INTO app FROM applications WHERE id = p_application_id AND results_released_at IS NOT NULL FOR UPDATE;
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
    IF added_accepted > 0 AND coalesce(app.acceptance_md, '') !~ '[^[:space:]]' THEN
        RAISE EXCEPTION 'missing accepted decision message';
    END IF;
    INSERT INTO application_results (application_id, anonymity_id, decision)
    SELECT p_application_id, item, 'rejected' FROM unnest(rejected_ids) AS item ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS added_rejected = ROW_COUNT;
    IF added_rejected > 0 AND coalesce(app.rejection_md, '') !~ '[^[:space:]]' THEN
        RAISE EXCEPTION 'missing rejected decision message';
    END IF;
    IF added_accepted + added_rejected > 0 THEN
        PERFORM public.log_application_activity(p_application_id, 'results_added_after_release',
            jsonb_build_object('accepted', added_accepted, 'rejected', added_rejected));
    END IF;
    RETURN jsonb_build_object('added', added_accepted + added_rejected,
        'already_decided', cardinality(accepted_ids) + cardinality(rejected_ids) - added_accepted - added_rejected);
END;
$$;

DROP FUNCTION public.claim_application_notifications(uuid, integer);
CREATE OR REPLACE FUNCTION public.claim_application_notifications(p_claim UUID, p_limit INT, p_after INT DEFAULT 0)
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
        WHERE n.id > p_after AND n.sent_at IS NULL AND a.status <> 'draft'
          AND (n.claim_id IS NULL OR n.claimed_at < now() - INTERVAL '10 minutes')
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

REVOKE ALL ON FUNCTION public.claim_application_notifications(uuid, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_application_notifications(uuid, integer, integer) TO service_role;

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('069', '069_APPLICATION_REVIEW.sql', current_user);

NOTIFY pgrst, 'reload schema';
COMMIT;
