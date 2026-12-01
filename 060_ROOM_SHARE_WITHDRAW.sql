-- Withdrawing an invite never removes a club that already accepted it: with
-- invite_only, remove_room_share fails once the invite is answered, so a stale
-- Withdraw can't cancel that club's meeting. Removing a club stays its own
-- request. Calls without invite_only behave as in 059. Safe to re-run.

BEGIN;

DROP FUNCTION IF EXISTS public.remove_room_share(INT, INT);

CREATE OR REPLACE FUNCTION public.remove_room_share(host_meeting INT, org_id INT, invite_only BOOLEAN DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  host_org INT := (SELECT organization_id FROM meetings WHERE id = host_meeting AND host_meeting_id IS NULL);
  removed INT;
BEGIN
  IF host_org IS NULL THEN
    RAISE EXCEPTION 'Meeting not found.' USING ERRCODE = 'RS404';
  END IF;
  IF NOT public.caller_leads_org(host_org) THEN
    RAISE EXCEPTION 'Only the hosting club''s leaders can remove clubs.' USING ERRCODE = 'RS403';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('room-share'), host_meeting);

  DELETE FROM private.room_share_invites WHERE host_meeting_id = host_meeting AND organization_id = org_id;
  IF FOUND THEN
    RETURN jsonb_build_object('removed', 'invite');
  END IF;
  IF invite_only IS TRUE THEN
    RAISE EXCEPTION 'This club already answered the invite.' USING ERRCODE = 'RS404';
  END IF;

  IF (SELECT start_time FROM meetings WHERE id = host_meeting)
     - public.attendance_checkin_opens_before() <= now() THEN
    RAISE EXCEPTION 'Check-in has opened, so clubs can''t be removed from this meeting.' USING ERRCODE = 'RS400';
  END IF;

  DELETE FROM meetings WHERE host_meeting_id = host_meeting AND organization_id = org_id
  RETURNING id INTO removed;
  IF removed IS NULL THEN
    RAISE EXCEPTION 'That club isn''t part of this meeting.' USING ERRCODE = 'RS404';
  END IF;
  RETURN jsonb_build_object('removed', 'meeting', 'meeting_id', removed);
END;
$$;

REVOKE ALL ON FUNCTION public.remove_room_share(INT, INT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.remove_room_share(INT, INT, BOOLEAN) TO authenticated;

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('060', '060_ROOM_SHARE_WITHDRAW.sql', current_user)
ON CONFLICT (version) DO NOTHING;

NOTIFY pgrst, 'reload schema';

COMMIT;
