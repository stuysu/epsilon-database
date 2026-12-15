-- Run as the schema owner against a disposable/local database after migration 067 (067_SU_APPLICATIONS.sql).
-- Everything is rolled back; failures abort the transaction.
BEGIN;

CREATE FUNCTION pg_temp.assert_true(condition BOOLEAN, message TEXT)
RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF condition IS DISTINCT FROM TRUE THEN RAISE EXCEPTION 'FAIL: %', message; END IF;
END;
$$;

CREATE FUNCTION pg_temp.expect_error(statement TEXT, expected TEXT)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
    did_fail BOOLEAN := FALSE;
BEGIN
    BEGIN
        EXECUTE statement;
    EXCEPTION WHEN OTHERS THEN
        IF position(expected IN SQLERRM) = 0 THEN
            RAISE EXCEPTION 'FAIL: expected %, got %', expected, SQLERRM;
        END IF;
        did_fail := TRUE;
    END;
    IF NOT did_fail THEN RAISE EXCEPTION 'FAIL: statement succeeded: %', statement; END IF;
END;
$$;

CREATE FUNCTION pg_temp.as_user(email TEXT)
RETURNS VOID LANGUAGE sql AS $$
    SELECT set_config('request.jwt.claims', json_build_object('email', email, 'role', 'authenticated')::TEXT, TRUE);
$$;
GRANT EXECUTE ON FUNCTION pg_temp.assert_true(BOOLEAN, TEXT), pg_temp.expect_error(TEXT, TEXT),
    pg_temp.as_user(TEXT) TO authenticated, service_role;

INSERT INTO users (first_name, last_name, email) VALUES
    ('Link', 'One', 'link-one@example.invalid'),
    ('Link', 'Two', 'link-two@example.invalid');
INSERT INTO applications (slug, title, organizer, anonymity, status)
VALUES ('link-test', 'Link test', 'Test', 'full', 'closed');
SELECT set_config('test.app', (SELECT id::TEXT FROM applications WHERE slug = 'link-test'), TRUE);

SET ROLE authenticated;
SELECT pg_temp.as_user('link-one@example.invalid');
SELECT link_my_application(current_setting('test.app')::INT, 'abcdef12');
SELECT pg_temp.expect_error(format('SELECT link_my_application(%s, ''nothex!!'')', current_setting('test.app')), 'invalid anonymity id');
SELECT pg_temp.expect_error('SELECT count(*) FROM application_links', 'permission denied');
SELECT pg_temp.expect_error('SELECT count(*) FROM application_notifications', 'permission denied');
SELECT pg_temp.expect_error('SELECT * FROM claim_application_notifications(gen_random_uuid(), 10)', 'permission denied');
SELECT pg_temp.as_user('link-two@example.invalid');
SELECT link_my_application(current_setting('test.app')::INT, '0000AAAA');
RESET ROLE;

SELECT pg_temp.assert_true((SELECT anonymity_id FROM application_links AS l JOIN users AS u ON u.id = l.user_id
    WHERE u.email = 'link-one@example.invalid') = 'ABCDEF12', 'IDs are stored uppercase');

-- a message to one ID queues only that account; a second message doesn't double it
INSERT INTO application_events (application_id, anonymity_id, kind, title)
VALUES (current_setting('test.app')::INT, 'ABCDEF12', 'action_needed', 'Reply'),
       (current_setting('test.app')::INT, 'ABCDEF12', 'status_update', 'Again');
SELECT pg_temp.assert_true((SELECT count(*) FROM application_notifications
    WHERE application_id = current_setting('test.app')::INT) = 1, 'one pending email per account');
-- a post to everyone queues everyone linked
INSERT INTO application_events (application_id, kind, title)
VALUES (current_setting('test.app')::INT, 'status_update', 'Interviews soon');
SELECT pg_temp.assert_true((SELECT count(*) FROM application_notifications
    WHERE application_id = current_setting('test.app')::INT AND sent_at IS NULL) = 2, 'broadcast queues everyone');

-- updates come back for the linked ID only
SET ROLE authenticated;
SELECT pg_temp.as_user('link-two@example.invalid');
SELECT pg_temp.assert_true((SELECT count(*) FROM get_my_linked_updates()) = 1, 'only broadcasts for the other ID');
RESET ROLE;

-- release queues a result email only for linked IDs with a decision
INSERT INTO application_results (application_id, anonymity_id, decision)
VALUES (current_setting('test.app')::INT, 'ABCDEF12', 'accepted');
UPDATE applications SET status = 'results_released', results_released_at = now(), acceptance_md = 'Yes'
WHERE id = current_setting('test.app')::INT;
SELECT pg_temp.assert_true((SELECT count(*) FROM application_notifications
    WHERE application_id = current_setting('test.app')::INT AND kind = 'result') = 1, 'one result email');

SELECT set_config('test.claim', gen_random_uuid()::text, TRUE);
SET ROLE service_role;
SELECT pg_temp.assert_true((SELECT count(*) FROM claim_application_notifications(current_setting('test.claim')::uuid, 500)
    WHERE slug = 'link-test') = 3, 'claims every pending email');
RESET ROLE;
SELECT pg_temp.assert_true((SELECT count(*) FROM application_notifications
    WHERE claim_id = current_setting('test.claim')::uuid AND sent_at IS NULL) = 3, 'claims wait for delivery');
SELECT finish_application_notifications(current_setting('test.claim')::uuid, ARRAY[]::integer[]);
SELECT pg_temp.assert_true((SELECT count(*) FROM application_notifications
    WHERE application_id = current_setting('test.app')::INT AND sent_at IS NULL AND claim_id IS NULL) = 3, 'failed emails are pending again');

ROLLBACK;
