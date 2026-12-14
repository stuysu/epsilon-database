-- Meetings can be held outside of school. Like a virtual meeting it has no
-- room, so room clashes, room days and the in-person cap don't apply.
-- Room shares copy it from the host. Safe to re-run.

BEGIN;

ALTER TABLE public.meetings
    ADD COLUMN IF NOT EXISTS outside_school boolean NOT NULL DEFAULT false;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'meetings_outside_school_no_room') THEN
        ALTER TABLE public.meetings ADD CONSTRAINT meetings_outside_school_no_room
            CHECK (NOT outside_school OR room_id IS NULL);
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.sync_room_share()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NEW.host_meeting_id IS NULL AND (
       NEW.room_id IS DISTINCT FROM OLD.room_id
    OR NEW.outside_school IS DISTINCT FROM OLD.outside_school
    OR NEW.start_time IS DISTINCT FROM OLD.start_time
    OR NEW.end_time IS DISTINCT FROM OLD.end_time
    OR NEW.advisor IS DISTINCT FROM OLD.advisor
  ) THEN
    UPDATE meetings
    SET room_id = NEW.room_id,
        outside_school = NEW.outside_school,
        start_time = NEW.start_time,
        end_time = NEW.end_time,
        advisor = NEW.advisor
    WHERE host_meeting_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS sync_room_share ON public.meetings;
CREATE TRIGGER sync_room_share
AFTER UPDATE OF room_id, outside_school, start_time, end_time, advisor ON public.meetings
FOR EACH ROW EXECUTE FUNCTION public.sync_room_share();

-- co-hosts take the host's outside_school along with its room and time
DO $$
DECLARE
    def text := pg_get_functiondef('public.a_room_share_guard()'::regprocedure);
BEGIN
    IF position('outside_school' IN def) > 0 THEN
        RETURN;
    END IF;
    IF position(E'  NEW.room_id := host.room_id;\n' IN def) = 0 THEN
        RAISE EXCEPTION 'a_room_share_guard has changed; update 066 to match.';
    END IF;
    EXECUTE replace(def, E'  NEW.room_id := host.room_id;\n',
        E'  NEW.room_id := host.room_id;\n  NEW.outside_school := host.outside_school;\n');
END $$;

-- share invites say when the host's meeting is outside of school
DO $$
DECLARE
    def text := pg_get_functiondef('public.get_room_share_invites(integer)'::regprocedure);
    anchor text := E'        ''room'', CASE';
BEGIN
    IF position('outside_school' IN def) > 0 THEN
        RETURN;
    END IF;
    IF (length(def) - length(replace(def, anchor, ''))) / length(anchor) <> 2 THEN
        RAISE EXCEPTION 'get_room_share_invites has changed; update 066 to match.';
    END IF;
    EXECUTE replace(def, anchor, E'        ''outside_school'', m.outside_school,\n' || anchor);
END $$;

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('066', '066_OUTSIDE_OF_SCHOOL.sql', current_user)
ON CONFLICT (version) DO NOTHING;

NOTIFY pgrst, 'reload schema';

COMMIT;
