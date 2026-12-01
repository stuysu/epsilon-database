-- Room sharing: a club that booked a meeting (the host) can invite up to 3
-- other clubs to share it. A club that accepts gets its own meeting in the
-- same room at the same time (meetings.host_meeting_id points at the host's
-- meeting) with its own title, description and visibility. Only the host
-- invites or removes clubs and changes the room or time; co-host meetings
-- follow. A co-host can always delete its own meeting to leave.
-- Safe to re-run.

BEGIN;

ALTER TABLE public.meetings
  ADD COLUMN IF NOT EXISTS host_meeting_id INT REFERENCES public.meetings (id) ON DELETE CASCADE;

CREATE INDEX IF NOT EXISTS meetings_host_meeting_id_idx
  ON public.meetings (host_meeting_id) WHERE host_meeting_id IS NOT NULL;

-- one meeting per club per share
CREATE UNIQUE INDEX IF NOT EXISTS meetings_one_per_club_per_share
  ON public.meetings (host_meeting_id, organization_id) WHERE host_meeting_id IS NOT NULL;

-- Outside public so the API doesn't see it: a table linking organizations
-- and meetings would make every organizations->meetings embed ambiguous.
-- If a private schema already exists, its grants are left alone; the table
-- below has its own revokes either way.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'private') THEN
    CREATE SCHEMA private;
    REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS private.room_share_invites (
  host_meeting_id INT NOT NULL REFERENCES public.meetings (id) ON DELETE CASCADE,
  organization_id INT NOT NULL REFERENCES public.organizations (id) ON DELETE CASCADE,
  invited_by INT REFERENCES public.users (id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (host_meeting_id, organization_id)
);

CREATE INDEX IF NOT EXISTS room_share_invites_org_idx
  ON private.room_share_invites (organization_id);

-- read through the functions below; nothing is written directly
ALTER TABLE private.room_share_invites ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.room_share_invites FROM PUBLIC, anon, authenticated;

-- leaders and advisors, as in the meeting functions
CREATE OR REPLACE FUNCTION public.caller_leads_org(org_id INT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.caller_is_site_admin() OR EXISTS (
    SELECT 1
    FROM memberships m
    JOIN users u ON u.id = m.user_id
    WHERE u.email = auth.jwt() ->> 'email'
      AND m.organization_id = org_id
      AND m.active
      AND m.role IN ('ADMIN', 'CREATOR', 'ADVISOR')
  );
$$;

REVOKE ALL ON FUNCTION public.caller_leads_org(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.caller_leads_org(INT) TO authenticated;

-- A co-host meeting always has its host's room, time and advisor, and only
-- respond_room_share creates one. Named to run before the other BEFORE
-- triggers, so the room and block checks see the host's values.
CREATE OR REPLACE FUNCTION public.a_room_share_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  host meetings%ROWTYPE;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.host_meeting_id IS DISTINCT FROM OLD.host_meeting_id THEN
    IF current_setting('epsilon.room_share_release', true) = 'on' THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'A meeting can''t be moved into or out of a room share.'
      USING ERRCODE = 'RS400';
  END IF;

  IF NEW.host_meeting_id IS NULL THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT'
     AND auth.jwt() IS NOT NULL
     AND coalesce(current_setting('epsilon.room_share_accept', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Room shares are joined by accepting an invite.'
      USING ERRCODE = 'RS403';
  END IF;

  SELECT * INTO host FROM meetings WHERE id = NEW.host_meeting_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That meeting no longer exists.' USING ERRCODE = 'RS404';
  END IF;
  IF host.host_meeting_id IS NOT NULL THEN
    RAISE EXCEPTION 'Only the host''s meeting can be shared.' USING ERRCODE = 'RS400';
  END IF;
  IF host.organization_id = NEW.organization_id THEN
    RAISE EXCEPTION 'A club can''t share a room with itself.' USING ERRCODE = 'RS400';
  END IF;

  NEW.room_id := host.room_id;
  NEW.start_time := host.start_time;
  NEW.end_time := host.end_time;
  NEW.advisor := host.advisor;
  RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.a_room_share_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS a_room_share_guard ON public.meetings;
CREATE TRIGGER a_room_share_guard
BEFORE INSERT OR UPDATE ON public.meetings
FOR EACH ROW EXECUTE FUNCTION public.a_room_share_guard();

-- co-host meetings follow their host's room, time and advisor
CREATE OR REPLACE FUNCTION public.sync_room_share()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.host_meeting_id IS NULL AND (
       NEW.room_id IS DISTINCT FROM OLD.room_id
    OR NEW.start_time IS DISTINCT FROM OLD.start_time
    OR NEW.end_time IS DISTINCT FROM OLD.end_time
    OR NEW.advisor IS DISTINCT FROM OLD.advisor
  ) THEN
    UPDATE meetings
    SET room_id = NEW.room_id,
        start_time = NEW.start_time,
        end_time = NEW.end_time,
        advisor = NEW.advisor
    WHERE host_meeting_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.sync_room_share() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS sync_room_share ON public.meetings;
CREATE TRIGGER sync_room_share
AFTER UPDATE OF room_id, start_time, end_time, advisor ON public.meetings
FOR EACH ROW EXECUTE FUNCTION public.sync_room_share();

-- Deletes a host meeting for delete-meeting. Its co-hosts' meetings are
-- cancelled with it, unless check-in has opened: then the oldest co-host takes
-- over as host and every club keeps its meeting and attendance. Returns
-- whether the co-hosts were kept, or NULL if nothing was deleted.
CREATE OR REPLACE FUNCTION public.release_room_share_host(host_meeting INT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  heir INT;
  removed INT;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('room-share'), host_meeting);
  SELECT min(c.id) INTO heir FROM meetings c JOIN meetings h ON h.id = c.host_meeting_id
  WHERE h.id = host_meeting AND h.start_time - public.attendance_checkin_opens_before() <= now();
  IF heir IS NOT NULL THEN
    PERFORM set_config('epsilon.room_share_release', 'on', true);
    UPDATE meetings SET host_meeting_id = NULL WHERE id = heir;
    UPDATE meetings SET host_meeting_id = heir WHERE host_meeting_id = host_meeting;
    UPDATE private.room_share_invites SET host_meeting_id = heir
    WHERE host_meeting_id = host_meeting
      AND organization_id <> (SELECT organization_id FROM meetings WHERE id = heir);
    PERFORM set_config('epsilon.room_share_release', 'off', true);
  END IF;
  DELETE FROM meetings WHERE id = host_meeting AND host_meeting_id IS NULL RETURNING id INTO removed;
  RETURN CASE WHEN removed IS NULL THEN NULL ELSE heir IS NOT NULL END;
END;
$$;

REVOKE ALL ON FUNCTION public.release_room_share_host(INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.release_room_share_host(INT) TO service_role;

-- Same as 054, except co-host meetings skip it.
CREATE OR REPLACE FUNCTION public.check_room_block()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- co-hosts follow a host that already holds the room
  IF NEW.room_id IS NULL OR NEW.host_meeting_id IS NOT NULL OR public.caller_is_site_admin() THEN
    RETURN NEW;
  END IF;

  -- a meeting already in the room keeps it while it stays on the same days
  -- (Force Reserve bookings, or meetings that started before the block)
  IF TG_OP = 'UPDATE'
    AND NEW.room_id IS NOT DISTINCT FROM OLD.room_id
    AND (NEW.start_time AT TIME ZONE 'America/New_York')::date
        >= (OLD.start_time AT TIME ZONE 'America/New_York')::date
    AND ((NEW.end_time - interval '1 microsecond') AT TIME ZONE 'America/New_York')::date
        <= ((OLD.end_time - interval '1 microsecond') AT TIME ZONE 'America/New_York')::date THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('room-booking'), NEW.room_id);

  IF EXISTS (
    SELECT 1 FROM room_blocks b
    WHERE b.room_id = NEW.room_id
      AND b.blocked_on BETWEEN (NEW.start_time AT TIME ZONE 'America/New_York')::date
                           AND ((NEW.end_time - interval '1 microsecond') AT TIME ZONE 'America/New_York')::date
  ) THEN
    RAISE EXCEPTION 'This room is blocked on that day.'
      USING ERRCODE = 'RB001';
  END IF;

  RETURN NEW;
END;
$$;


-- Same as 057, except a share is kept or cancelled as one: the host's
-- grant, club and Force Reserve decide for its co-hosts.
CREATE OR REPLACE FUNCTION public.update_room(
  target_room INT,
  room_name TEXT,
  room_floor INT,
  room_approval_required BOOLEAN,
  room_comments TEXT,
  room_available_days TEXT[],
  room_ais_days TEXT[]
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  week CONSTANT TEXT[] := ARRAY['MONDAY', 'TUESDAY', 'WEDNESDAY', 'THURSDAY', 'FRIDAY'];
  label TEXT := regexp_replace(coalesce(room_name, ''), '^\s+|\s+$', '', 'g');
  old_days TEXT[];
  old_ais TEXT[];
  removed_days TEXT[];
  added_ais TEXT[];
  cancelled JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.caller_is_site_admin() THEN
    RAISE EXCEPTION 'Only site admins can edit rooms.' USING ERRCODE = 'EP403';
  END IF;
  IF label = '' THEN
    RAISE EXCEPTION 'Room name is required.' USING ERRCODE = 'EP400';
  END IF;
  IF length(label) > 255 THEN
    RAISE EXCEPTION 'Room name must be at most 255 characters.' USING ERRCODE = 'EP400';
  END IF;
  IF room_floor IS NULL THEN
    RAISE EXCEPTION 'Room floor is required.' USING ERRCODE = 'EP400';
  END IF;
  IF room_available_days IS NULL OR NOT room_available_days <@ week THEN
    RAISE EXCEPTION 'Available days must be Monday to Friday.' USING ERRCODE = 'EP400';
  END IF;
  IF room_ais_days IS NOT NULL AND NOT room_ais_days <@ week THEN
    RAISE EXCEPTION 'AIS days must be Monday to Friday.' USING ERRCODE = 'EP400';
  END IF;
  -- once each, Monday first
  room_available_days := array(SELECT d FROM unnest(week) AS d WHERE d = ANY (room_available_days));
  IF room_ais_days IS NOT NULL THEN
    room_ais_days := array(SELECT d FROM unnest(week) AS d WHERE d = ANY (room_ais_days));
  END IF;

  -- NO KEY so bookings (which key-share the room) aren't blocked
  SELECT array(
    SELECT btrim(d) FROM unnest(string_to_array(r.available_days, ',')) AS d
  ), coalesce(r.ais_days, '{}') INTO old_days, old_ais
  FROM rooms r WHERE r.id = target_room
  FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Room not found.' USING ERRCODE = 'EP404';
  END IF;

  removed_days := array(
    SELECT d FROM unnest(old_days) AS d WHERE d <> ALL (room_available_days)
  );
  added_ais := array(
    SELECT d FROM unnest(coalesce(room_ais_days, '{}')) AS d WHERE d <> ALL (old_ais)
  );

  IF cardinality(removed_days) > 0 OR cardinality(added_ais) > 0 THEN
    PERFORM 1 FROM meetings m
    WHERE m.room_id = target_room AND m.start_time >= now()
    ORDER BY m.id
    FOR UPDATE;

    PERFORM pg_advisory_xact_lock(hashtext('room-booking'), target_room);

    WITH removed AS (
      DELETE FROM meetings m
      USING meetings h
      WHERE h.id = coalesce(m.host_meeting_id, m.id)
        AND m.room_id = target_room
        AND m.start_time >= now()
        AND NOT h.reserved_by_admin
        AND (
          to_char(m.start_time AT TIME ZONE 'America/New_York', 'FMDAY') = ANY (added_ais)
          OR (
            to_char(m.start_time AT TIME ZONE 'America/New_York', 'FMDAY') = ANY (removed_days)
            AND NOT EXISTS (
              SELECT 1 FROM room_grants g
              WHERE g.room_id = target_room AND g.organization_id = h.organization_id
            )
            AND NOT EXISTS (
              SELECT 1 FROM organizations o
              WHERE o.id = h.organization_id AND o.state = 'ADMIN'
            )
          )
        )
      RETURNING m.id, m.title, m.start_time, m.organization_id
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', removed.id,
      'title', removed.title,
      'start_time', removed.start_time,
      'room_name', label,
      'organization_id', removed.organization_id
    ) ORDER BY removed.start_time), '[]'::jsonb) INTO cancelled
    FROM removed;
  END IF;

  UPDATE rooms SET
    name = label,
    floor = room_floor,
    approval_required = room_approval_required,
    comments = room_comments,
    available_days = array_to_string(room_available_days, ', '),
    ais_days = room_ais_days
  WHERE id = target_room
  RETURNING name INTO label;

  RETURN jsonb_build_object('cancelled', cancelled, 'room_name', label);
END;
$$;

REVOKE ALL ON FUNCTION public.update_room(INT, TEXT, INT, BOOLEAN, TEXT, TEXT[], TEXT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_room(INT, TEXT, INT, BOOLEAN, TEXT, TEXT[], TEXT[]) TO authenticated;

-- Same as 051, except a host and its co-hosts may share the room.
CREATE OR REPLACE FUNCTION public.prevent_room_double_booking()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.room_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE'
     AND NEW.room_id IS NOT DISTINCT FROM OLD.room_id
     AND NEW.start_time = OLD.start_time
     AND NEW.end_time = OLD.end_time THEN
    RETURN NEW;
  END IF;

  -- waits for any other booking of this room to commit first
  PERFORM pg_advisory_xact_lock(hashtext('room-booking'), NEW.room_id);

  IF EXISTS (
    SELECT 1
    FROM meetings m
    WHERE m.room_id = NEW.room_id
      AND m.id <> NEW.id
      AND m.start_time <= NEW.end_time
      AND m.end_time >= NEW.start_time
      AND coalesce(m.host_meeting_id, m.id) <> coalesce(NEW.host_meeting_id, NEW.id)
  ) THEN
    RAISE EXCEPTION 'This room is already booked at that time.'
      USING ERRCODE = '23P01';
  END IF;
  RETURN NEW;
END;
$$;

-- Same as 057, except co-host meetings don't count: they use no extra room.
CREATE OR REPLACE FUNCTION public.room_meeting_cap()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  today_start TIMESTAMPTZ :=
    date_trunc('day', now() AT TIME ZONE 'America/New_York') AT TIME ZONE 'America/New_York';
BEGIN
  IF NEW.room_id IS NULL OR NEW.start_time < today_start OR NEW.host_meeting_id IS NOT NULL THEN
    RETURN NEW;
  END IF;
  -- already counted
  IF TG_OP = 'UPDATE' AND OLD.room_id IS NOT NULL AND OLD.start_time >= today_start THEN
    RETURN NEW;
  END IF;
  IF auth.jwt() IS NULL OR public.caller_is_site_admin() THEN
    RETURN NEW;
  END IF;
  IF EXISTS (
    SELECT 1 FROM organizations o
    WHERE o.id = NEW.organization_id AND o.state = 'ADMIN'
  ) THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('room-meeting-cap'), NEW.organization_id);

  IF (
    SELECT count(*) FROM meetings m
    WHERE m.organization_id = NEW.organization_id
      AND m.room_id IS NOT NULL
      AND m.host_meeting_id IS NULL
      AND m.id <> NEW.id
      AND m.start_time >= today_start
  ) >= 5 THEN
    RAISE EXCEPTION 'Due to high demand, only 5 future in-person meetings can be booked per club.'
      USING ERRCODE = 'EP429';
  END IF;

  RETURN NEW;
END;
$$;

-- Same as 048, except co-host meetings are left out: their host's meeting
-- already holds the room, and a host moving its share shouldn't clash with it.
CREATE OR REPLACE FUNCTION public.get_booked_rooms(meeting_start timestamptz, meeting_end timestamptz)
RETURNS TABLE (room_id INT, meeting_id INT)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
  SELECT r.id, m.id
  FROM rooms AS r
  INNER JOIN meetings AS m ON (m.room_id = r.id)
  WHERE m.host_meeting_id IS NULL
    AND m.start_time <= meeting_end
    AND m.end_time >= meeting_start
$$;

-- Invites clubs to share a meeting. Returns the ids actually invited (clubs
-- already invited or sharing are skipped). Max 3 clubs per meeting, invited
-- or sharing, and 10 open invites sent per club.
CREATE OR REPLACE FUNCTION public.invite_room_share(host_meeting INT, org_ids INT[])
RETURNS INT[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  host meetings%ROWTYPE;
  wanted INT[];
  bad TEXT;
  added INT[];
  inviter INT := (SELECT id FROM users WHERE email = auth.jwt() ->> 'email');
BEGIN
  SELECT * INTO host FROM meetings WHERE id = host_meeting;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Meeting not found.' USING ERRCODE = 'RS404';
  END IF;
  IF NOT public.caller_leads_org(host.organization_id) THEN
    RAISE EXCEPTION 'Only the hosting club''s leaders can invite clubs.' USING ERRCODE = 'RS403';
  END IF;
  IF host.host_meeting_id IS NOT NULL THEN
    RAISE EXCEPTION 'Only the hosting club can invite other clubs.' USING ERRCODE = 'RS403';
  END IF;
  IF host.start_time <= now() THEN
    RAISE EXCEPTION 'This meeting has already started.' USING ERRCODE = 'RS400';
  END IF;
  IF NOT public.caller_is_site_admin() AND NOT EXISTS (
    SELECT 1 FROM organizations WHERE id = host.organization_id AND state IN ('UNLOCKED', 'ADMIN')
  ) THEN
    RAISE EXCEPTION 'Only approved Activities can schedule meetings.' USING ERRCODE = 'RS403';
  END IF;

  wanted := ARRAY(
    SELECT DISTINCT w FROM unnest(coalesce(org_ids, '{}')) w
    WHERE w IS NOT NULL AND w <> host.organization_id
  );
  IF cardinality(wanted) = 0 THEN
    RETURN '{}';
  END IF;

  SELECT string_agg(coalesce(o.name, w::text), ', ') INTO bad
  FROM unnest(wanted) w
  LEFT JOIN organizations o ON o.id = w
  WHERE o.id IS NULL OR o.state NOT IN ('UNLOCKED', 'ADMIN');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'These clubs can''t be invited: %', bad USING ERRCODE = 'RS400';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('room-share'), host_meeting);
  PERFORM pg_advisory_xact_lock(hashtext('room-share-org'), host.organization_id);

  -- skip clubs already invited or sharing
  wanted := ARRAY(
    SELECT w FROM unnest(wanted) w
    WHERE NOT EXISTS (SELECT 1 FROM private.room_share_invites i WHERE i.host_meeting_id = host_meeting AND i.organization_id = w)
      AND NOT EXISTS (SELECT 1 FROM meetings m WHERE m.host_meeting_id = host_meeting AND m.organization_id = w)
  );
  IF cardinality(wanted) = 0 THEN
    RETURN '{}';
  END IF;

  IF (SELECT count(*) FROM private.room_share_invites WHERE host_meeting_id = host_meeting)
     + (SELECT count(*) FROM meetings WHERE host_meeting_id = host_meeting)
     + cardinality(wanted) > 3 THEN
    RAISE EXCEPTION 'A meeting can be shared with at most 3 clubs.' USING ERRCODE = 'RS429';
  END IF;

  IF (
    SELECT count(*) FROM private.room_share_invites i
    JOIN meetings m ON m.id = i.host_meeting_id
    WHERE m.organization_id = host.organization_id AND m.start_time > now()
  ) + cardinality(wanted) > 10 THEN
    RAISE EXCEPTION 'Your club has too many open room share invites. Wait for some to be answered.'
      USING ERRCODE = 'RS429';
  END IF;

  INSERT INTO private.room_share_invites (host_meeting_id, organization_id, invited_by)
  SELECT host_meeting, w, inviter FROM unnest(wanted) w;

  added := wanted;
  RETURN added;
END;
$$;

REVOKE ALL ON FUNCTION public.invite_room_share(INT, INT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.invite_room_share(INT, INT[]) TO authenticated;

-- The invited club accepts (creating its own meeting) or declines. Returns
-- the new meeting's id, or NULL for a decline.
CREATE OR REPLACE FUNCTION public.respond_room_share(
  host_meeting INT,
  org_id INT,
  accept BOOLEAN,
  meeting_title TEXT DEFAULT NULL,
  meeting_description TEXT DEFAULT NULL,
  public_meeting BOOLEAN DEFAULT true
)
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  host meetings%ROWTYPE;
  label TEXT := left(btrim(coalesce(meeting_title, '')), 500);
  new_id INT;
BEGIN
  IF NOT public.caller_leads_org(org_id) THEN
    RAISE EXCEPTION 'Only this club''s leaders can answer its invites.' USING ERRCODE = 'RS403';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('room-share'), host_meeting);

  IF NOT EXISTS (
    SELECT 1 FROM private.room_share_invites WHERE host_meeting_id = host_meeting AND organization_id = org_id
  ) THEN
    RAISE EXCEPTION 'This invite was withdrawn or already answered.' USING ERRCODE = 'RS404';
  END IF;

  DELETE FROM private.room_share_invites WHERE host_meeting_id = host_meeting AND organization_id = org_id;

  IF accept IS NOT TRUE THEN
    RETURN NULL;
  END IF;

  -- waits out a host edit in flight, so the copy below is current
  SELECT * INTO host FROM meetings WHERE id = host_meeting FOR SHARE;
  IF host.start_time <= now() THEN
    RAISE EXCEPTION 'This meeting has already started.' USING ERRCODE = 'RS400';
  END IF;
  IF label = '' THEN
    RAISE EXCEPTION 'Give your meeting a title.' USING ERRCODE = 'RS400';
  END IF;
  IF length(coalesce(meeting_description, '')) > 5000 THEN
    RAISE EXCEPTION 'Meeting description must be at most 5000 characters.' USING ERRCODE = 'RS400';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM organizations WHERE id = org_id AND state IN ('UNLOCKED', 'ADMIN')) THEN
    RAISE EXCEPTION 'Only approved Activities can schedule meetings.' USING ERRCODE = 'RS403';
  END IF;

  PERFORM set_config('epsilon.room_share_accept', 'on', true);
  INSERT INTO meetings (organization_id, host_meeting_id, title, description, is_public, room_id, start_time, end_time)
  VALUES (org_id, host_meeting, label, coalesce(meeting_description, ''), coalesce(public_meeting, true),
          host.room_id, host.start_time, host.end_time)
  RETURNING id INTO new_id;
  PERFORM set_config('epsilon.room_share_accept', 'off', true);

  RETURN new_id;
END;
$$;

REVOKE ALL ON FUNCTION public.respond_room_share(INT, INT, BOOLEAN, TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.respond_room_share(INT, INT, BOOLEAN, TEXT, TEXT, BOOLEAN) TO authenticated;

-- The host withdraws an invite or removes a club (deleting that club's
-- meeting). Returns 'invite' or 'meeting' plus the removed meeting's id.
CREATE OR REPLACE FUNCTION public.remove_room_share(host_meeting INT, org_id INT)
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

REVOKE ALL ON FUNCTION public.remove_room_share(INT, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.remove_room_share(INT, INT) TO authenticated;

-- A club's open invites, for its leaders. Incoming invites include the host
-- meeting's details even when it's private: the host chose to share them.
CREATE OR REPLACE FUNCTION public.get_room_share_invites(org_id INT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.caller_leads_org(org_id) THEN
    RAISE EXCEPTION 'Only this club''s leaders can see its invites.' USING ERRCODE = 'RS403';
  END IF;

  RETURN jsonb_build_object(
    'incoming', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'host_meeting_id', m.id,
        'title', m.title,
        'description', m.description,
        'start_time', m.start_time,
        'end_time', m.end_time,
        'advisor', m.advisor,
        'room', CASE WHEN r.id IS NULL THEN NULL ELSE jsonb_build_object('id', r.id, 'name', r.name) END,
        'host', jsonb_build_object('id', o.id, 'name', o.name, 'url', o.url, 'picture', o.picture),
        'invited_at', i.created_at
      ) ORDER BY m.start_time)
      FROM private.room_share_invites i
      JOIN meetings m ON m.id = i.host_meeting_id
      JOIN organizations o ON o.id = m.organization_id
      LEFT JOIN rooms r ON r.id = m.room_id
      WHERE i.organization_id = org_id AND m.start_time > now()
    ), '[]'::jsonb),
    'outgoing', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'host_meeting_id', m.id,
        'title', m.title,
        'start_time', m.start_time,
        'end_time', m.end_time,
        'room', CASE WHEN r.id IS NULL THEN NULL ELSE jsonb_build_object('id', r.id, 'name', r.name) END,
        'club', jsonb_build_object('id', o.id, 'name', o.name, 'url', o.url, 'picture', o.picture),
        'invited_at', i.created_at
      ) ORDER BY m.start_time, o.name)
      FROM private.room_share_invites i
      JOIN meetings m ON m.id = i.host_meeting_id
      JOIN organizations o ON o.id = i.organization_id
      LEFT JOIN rooms r ON r.id = m.room_id
      WHERE m.organization_id = org_id AND m.start_time > now()
    ), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_room_share_invites(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_room_share_invites(INT) TO authenticated;

-- Open incoming invites per club the caller leads, for badges.
CREATE OR REPLACE FUNCTION public.my_room_share_invite_counts()
RETURNS TABLE (organization_id INT, invites INT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT i.organization_id, count(*)::int
  FROM private.room_share_invites i
  JOIN meetings m ON m.id = i.host_meeting_id
  JOIN memberships ms ON ms.organization_id = i.organization_id
  JOIN users u ON u.id = ms.user_id
  WHERE u.email = auth.jwt() ->> 'email'
    AND ms.active
    AND ms.role IN ('ADMIN', 'CREATOR', 'ADVISOR')
    AND m.start_time > now()
  GROUP BY i.organization_id;
$$;

REVOKE ALL ON FUNCTION public.my_room_share_invite_counts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_room_share_invite_counts() TO authenticated;

-- The other clubs in each meeting's share, for "Shared with" labels. Only for
-- meetings the caller can see. A private partner is listed only to members of
-- a club in the share.
CREATE OR REPLACE FUNCTION public.get_room_share_partners(meeting_ids INT[])
RETURNS TABLE (meeting_id INT, organization_id INT, name TEXT, url TEXT, picture TEXT, is_host BOOLEAN)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH mine AS (
    SELECT ms.organization_id FROM memberships ms JOIN users u ON u.id = ms.user_id
    WHERE u.email = auth.jwt() ->> 'email' AND ms.active
  ),
  visible AS (
    SELECT m.id, m.organization_id, coalesce(m.host_meeting_id, m.id) AS grp
    FROM meetings m
    WHERE m.id = ANY (meeting_ids)
      AND (
        (m.is_public AND public.caller_is_verified())
        OR public.caller_is_site_admin()
        OR m.organization_id IN (SELECT organization_id FROM mine)
      )
  )
  SELECT v.id, o.id, o.name::text, o.url::text, o.picture::text, p.host_meeting_id IS NULL
  FROM visible v
  JOIN meetings p ON (p.id = v.grp OR p.host_meeting_id = v.grp) AND p.id <> v.id
  JOIN organizations o ON o.id = p.organization_id
  WHERE p.is_public
     OR public.caller_is_site_admin()
     OR EXISTS (
       SELECT 1 FROM meetings g
       WHERE (g.id = v.grp OR g.host_meeting_id = v.grp)
         AND g.organization_id IN (SELECT organization_id FROM mine)
     )
  ORDER BY v.id, p.host_meeting_id IS NOT NULL, o.name;
$$;

REVOKE ALL ON FUNCTION public.get_room_share_partners(INT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_room_share_partners(INT[]) TO authenticated;

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('059', '059_ROOM_SHARES.sql', current_user)
ON CONFLICT (version) DO NOTHING;

NOTIFY pgrst, 'reload schema';

COMMIT;
