BEGIN;

-- Restore released listings without releasing results a second time.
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
    IF OLD.status = 'archived' AND OLD.results_released_at IS NULL
       AND NEW.status NOT IN ('archived', 'closed') THEN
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
    IF (NEW.status = 'results_released' AND OLD.status <> 'results_released'
        AND NOT (OLD.status = 'archived' AND OLD.results_released_at IS NOT NULL))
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

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('068', '068_UNARCHIVE_APPLICATIONS.sql', current_user)
ON CONFLICT (version) DO NOTHING;

COMMIT;
