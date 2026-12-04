-- Make every meeting public, including existing meetings.
-- Coerce old clients' visibility choices during the rollout.

BEGIN;

UPDATE public.meetings SET is_public = true WHERE NOT is_public;

CREATE OR REPLACE FUNCTION public.meetings_always_public()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
BEGIN
  NEW.is_public := true;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS meetings_always_public ON public.meetings;
CREATE TRIGGER meetings_always_public
BEFORE INSERT OR UPDATE ON public.meetings
FOR EACH ROW EXECUTE FUNCTION public.meetings_always_public();

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('061', '061_REMOVE_PRIVATE_MEETINGS.sql', current_user)
ON CONFLICT (version) DO NOTHING;

COMMIT;
