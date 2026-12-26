-- Run as the schema owner against a disposable/local database after migration 071.
-- Everything is rolled back; failures abort the transaction.
BEGIN;

CREATE FUNCTION pg_temp.assert_true(condition BOOLEAN, message TEXT)
RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF condition IS DISTINCT FROM TRUE THEN RAISE EXCEPTION 'FAIL: %', message; END IF;
END;
$$;

SELECT pg_temp.assert_true(NOT has_function_privilege(r, 'public.is_application_email_worker(text)', 'EXECUTE')
    AND NOT has_function_privilege(r, 'public.run_application_email_worker()', 'EXECUTE')
    AND NOT has_schema_privilege(r, 'net', 'USAGE'), r || ' has no access') FROM unnest(ARRAY['anon', 'authenticated']) AS r;
SELECT pg_temp.assert_true(public.is_application_email_worker(secret) AND NOT public.is_application_email_worker('x')
    AND public.is_application_email_worker(NULL) IS FALSE, 'only the secret works') FROM private.application_email_worker;

DELETE FROM application_notifications;
DELETE FROM net.http_request_queue;
INSERT INTO users (first_name, last_name, email) VALUES ('Email', 'Test', 'email-worker@example.invalid');
INSERT INTO applications (title, slug, organizer, status) VALUES ('Worker Test', 'worker-test', 'SU', 'closed');
SELECT set_config('test.user', (SELECT id::TEXT FROM users WHERE email = 'email-worker@example.invalid'), TRUE),
    set_config('test.app', (SELECT id::TEXT FROM applications WHERE slug = 'worker-test'), TRUE);

SELECT run_application_email_worker();
SELECT pg_temp.assert_true((SELECT count(*) FROM net.http_request_queue) = 0, 'an empty queue calls nothing');
SELECT queue_application_notification(current_setting('test.user')::INT, current_setting('test.app')::INT, 'update');
SELECT run_application_email_worker();
SELECT pg_temp.assert_true((SELECT count(*) FROM net.http_request_queue) = 1, 'a waiting email calls the function');

-- a failed email waits before its retry
SELECT count(*) FROM claim_application_notifications('00000000-0000-0000-0000-000000000001', 10);
SELECT finish_application_notifications('00000000-0000-0000-0000-000000000001', '{}');
SELECT run_application_email_worker();
SELECT pg_temp.assert_true((SELECT count(*) FROM net.http_request_queue) = 1, 'no retry straight away');
UPDATE application_notifications SET claimed_at = now() - INTERVAL '31 minutes';
SELECT pg_temp.assert_true((SELECT count(*) FROM claim_application_notifications('00000000-0000-0000-0000-000000000002', 10)) = 1, 'retried later');

-- news during a send stays queued and goes out right after
SELECT queue_application_notification(current_setting('test.user')::INT, current_setting('test.app')::INT, 'update');
SELECT finish_application_notifications('00000000-0000-0000-0000-000000000002', ARRAY(SELECT id FROM application_notifications));
SELECT pg_temp.assert_true((SELECT count(*) FROM claim_application_notifications('00000000-0000-0000-0000-000000000003', 10)) = 1, 'second email waits');
SELECT finish_application_notifications('00000000-0000-0000-0000-000000000003', '{}');

-- old news is dropped, unless something new came in
UPDATE application_notifications SET created_at = now() - INTERVAL '4 days', claimed_at = NULL;
SELECT pg_temp.assert_true((SELECT count(*) FROM claim_application_notifications('00000000-0000-0000-0000-000000000004', 10)) = 0, 'stale email never sends');
SELECT queue_application_notification(current_setting('test.user')::INT, current_setting('test.app')::INT, 'update');
SELECT run_application_email_worker();
SELECT pg_temp.assert_true((SELECT count(*) FROM application_notifications) = 1, 'new news keeps it');
UPDATE application_notifications SET created_at = now() - INTERVAL '4 days';
SELECT run_application_email_worker();
SELECT pg_temp.assert_true((SELECT count(*) FROM application_notifications) = 0, 'stale email is dropped');

-- unarchiving isn't logged as a release
UPDATE applications SET status = 'results_released', results_released_at = now() WHERE slug = 'worker-test';
UPDATE applications SET status = 'archived' WHERE slug = 'worker-test';
UPDATE applications SET status = 'results_released' WHERE slug = 'worker-test';
SELECT pg_temp.assert_true((SELECT count(*) FROM application_activity
    WHERE application_id = current_setting('test.app')::INT AND action = 'results_released') = 1, 'one release logged');

ROLLBACK;
