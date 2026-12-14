-- Run on a database with POPULATE_DATABASE.sql loaded. Rolls back.
BEGIN;
\o /dev/null
SELECT set_config('request.jwt.claims', '{"email":"creator@example.com","role":"authenticated"}', true);
\o

DO $$
DECLARE
    org int := (SELECT id FROM organizations WHERE url = 'test-club');
    partner int;
    room int := (SELECT id FROM rooms WHERE name = '303');
    day timestamptz := date_trunc('day', now()) + interval '7 days 19 hours';
    host int;
    i int;
BEGIN
    INSERT INTO organizations (name, url, state) VALUES ('Share Test', 'share-test-066', 'UNLOCKED')
    RETURNING id INTO partner;

    BEGIN
        INSERT INTO meetings (organization_id, room_id, outside_school, title, description, start_time, end_time)
        VALUES (org, room, true, 'Both', '', day, day + interval '1 hour');
        RAISE EXCEPTION 'an outside meeting kept a room';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    -- no room, so no clash or cap, any day
    FOR i IN 1..7 LOOP
        INSERT INTO meetings (organization_id, outside_school, title, description, start_time, end_time)
        VALUES (org, true, 'Trip ' || i, '', day + make_interval(days => i), day + make_interval(days => i, hours => 1));
    END LOOP;

    -- co-hosts copy it, and follow the host when it changes
    INSERT INTO meetings (organization_id, room_id, title, description, start_time, end_time)
    VALUES (org, room, 'Hosted', '', day + interval '30 days', day + interval '30 days 1 hour')
    RETURNING id INTO host;
    INSERT INTO private.room_share_invites (host_meeting_id, organization_id) VALUES (host, partner);
    PERFORM set_config('epsilon.room_share_accept', 'on', true);
    INSERT INTO meetings (organization_id, host_meeting_id, title, description, start_time, end_time)
    VALUES (partner, host, 'Hosted', '', now(), now() + interval '1 hour');
    UPDATE meetings SET room_id = NULL, outside_school = true WHERE id = host;
    IF NOT (SELECT outside_school AND room_id IS NULL FROM meetings WHERE host_meeting_id = host) THEN
        RAISE EXCEPTION 'co-host did not follow the host outside';
    END IF;
    IF NOT (get_room_share_invites(partner) -> 'incoming' -> 0 ? 'outside_school'
        OR get_room_share_invites(org) -> 'outgoing' -> 0 ? 'outside_school') THEN
        RAISE EXCEPTION 'invites are missing outside_school';
    END IF;
    RAISE NOTICE '066 test passed';
END $$;
ROLLBACK;
