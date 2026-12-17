-- Run as the schema owner against a disposable/local database after migration 069.
-- Every fixture and mutation is rolled back; failures abort the transaction.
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

GRANT EXECUTE ON FUNCTION pg_temp.assert_true(BOOLEAN, TEXT), pg_temp.expect_error(TEXT, TEXT), pg_temp.as_user(TEXT) TO authenticated, anon;

INSERT INTO users (first_name, last_name, email) VALUES
    ('Applications', 'Student', 'su-applications-student@example.invalid'),
    ('Applications', 'Admin', 'su-applications-admin@example.invalid'),
    ('Applications', 'Site Admin', 'su-applications-site-admin@example.invalid'),
    ('Applications', 'Other Student', 'su-applications-student2@example.invalid'),
    ('Applications', 'Outsider', 'su-applications-outsider@example.invalid'),
    ('Applications', 'Reviewer', 'su-applications-reviewer@example.invalid');
INSERT INTO permissions (user_id, permission)
SELECT id, 'APPLICATIONS' FROM users WHERE email IN ('su-applications-admin@example.invalid',
    'su-applications-outsider@example.invalid', 'su-applications-reviewer@example.invalid');
INSERT INTO permissions (user_id, permission)
SELECT id, 'ADMIN' FROM users WHERE email = 'su-applications-site-admin@example.invalid';
SELECT set_config('test.admin_id', (SELECT id::TEXT FROM users WHERE email = 'su-applications-admin@example.invalid'), TRUE);
SELECT set_config('test.reviewer_id', (SELECT id::TEXT FROM users WHERE email = 'su-applications-reviewer@example.invalid'), TRUE);
SELECT set_config('test.outsider_id', (SELECT id::TEXT FROM users WHERE email = 'su-applications-outsider@example.invalid'), TRUE);
SELECT set_config('test.student2_id', (SELECT id::TEXT FROM users WHERE email = 'su-applications-student2@example.invalid'), TRUE);
INSERT INTO applications (slug, title, status, acceptance_md, rejection_md) VALUES
    ('su-test-draft', 'Draft test', 'draft', 'secret acceptance', 'secret rejection'),
    ('su-test-draft2', 'Second draft test', 'draft', '', ''),
    ('su-test-open', 'Open test', 'open', 'Welcome!', 'Sorry.');
UPDATE applications SET form_url = 'https://docs.google.com/forms/d/e/test/viewform', form_id_param = 'entry.123456789' WHERE slug = 'su-test-open';
INSERT INTO applications (slug, title, status, anonymity, form_url, opens_at, deadline) VALUES
    ('su-test-future', 'Future test', 'open', 'hybrid', 'https://docs.google.com/forms/d/e/test/viewform', now() + interval '1 day', NULL),
    ('su-test-late', 'Late test', 'open', 'hybrid', 'https://docs.google.com/forms/d/e/test/viewform', NULL, now() + interval '1 day'),
    ('su-test-closed', 'Closed test', 'closed', 'hybrid', 'https://docs.google.com/forms/d/e/test/viewform', NULL, NULL),
    ('su-test-reopen', 'Reopen test', 'closed', 'hybrid', NULL, NULL, now() - interval '1 day'),
    ('su-test-reveal', 'Reveal test', 'open', 'full', NULL, NULL, NULL),
    ('su-test-full', 'Full test', 'open', 'full', NULL, NULL, NULL);
-- Shortening the deadline of an open application is allowed; it then closes.
UPDATE applications SET deadline = now() - interval '1 day' WHERE slug = 'su-test-late';
UPDATE applications SET form_id_param = 'entry.42' WHERE slug = 'su-test-closed';
UPDATE applications SET created_by = current_setting('test.admin_id')::INT WHERE slug LIKE 'su-test-%';
SELECT pg_temp.expect_error('INSERT INTO applications (slug, title, status, deadline) VALUES (''su-test-past'', ''Past'', ''open'', now() - interval ''1 hour'')', 'the deadline has already passed');
SELECT pg_temp.expect_error('INSERT INTO applications (slug, title, opens_at, deadline) VALUES (''su-test-order'', ''Order'', now() + interval ''2 days'', now() + interval ''1 day'')', 'applications_deadline_after_opens');
SELECT pg_temp.expect_error('UPDATE applications SET form_id_param = ''entry.abc'' WHERE slug = ''su-test-open''', 'check constraint');
SELECT pg_temp.expect_error(format('UPDATE applications SET form_id_param = %L WHERE slug = ''su-test-open''', 'entry.' || repeat('1', 100)), 'check constraint');
SELECT pg_temp.expect_error('UPDATE applications SET form_url = ''https://example.invalid/form'' WHERE slug = ''su-test-open''', 'applications_form_url_check');
SELECT pg_temp.expect_error('UPDATE applications SET form_url = ''https://forms.gle/abc'' WHERE slug = ''su-test-open''', 'applications_prefill_needs_full_link');
DO $$
DECLARE
    reserved TEXT;
BEGIN
    FOREACH reserved IN ARRAY ARRAY['admin', 'setup', 'disclosures'] LOOP
        PERFORM pg_temp.expect_error(format('INSERT INTO applications (slug, title) VALUES (%L, ''Reserved'')', reserved), 'check constraint');
    END LOOP;
END;
$$;
SELECT set_config('test.apply_open', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-open'), TRUE);
SELECT set_config('test.apply_draft', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-draft'), TRUE);
SELECT set_config('test.apply_draft2', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-draft2'), TRUE);
SELECT set_config('test.apply_closed', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-closed'), TRUE);
SELECT set_config('test.apply_reopen', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-reopen'), TRUE);
SELECT set_config('test.apply_late', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-late'), TRUE);
SELECT set_config('test.apply_full', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-full'), TRUE);
SELECT set_config('test.apply_reveal', (SELECT id::TEXT FROM applications WHERE slug = 'su-test-reveal'), TRUE);

SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('su-applications-student@example.invalid');
SELECT pg_temp.assert_true(NOT public.is_apply_admin(), 'student is not admin');
SELECT pg_temp.assert_true(NOT public.is_apply_admin_for(current_setting('test.apply_open')::INT), 'student is not admin for an application');
SELECT pg_temp.assert_true((SELECT organizer = 'Student Union' AND anonymity = 'hybrid' FROM applications_public WHERE slug = 'su-test-open'), 'default organizer and hybrid anonymity');
DO $$
DECLARE
    changed_rows INT;
BEGIN
    UPDATE applications SET organizer = 'Student override' WHERE slug = 'su-test-open';
    GET DIAGNOSTICS changed_rows = ROW_COUNT;
    PERFORM pg_temp.assert_true(changed_rows = 0, 'student cannot edit organizer');
    UPDATE apply_settings SET hero_title = 'Student title';
    GET DIAGNOSTICS changed_rows = ROW_COUNT;
    PERFORM pg_temp.assert_true(changed_rows = 0, 'student cannot edit settings');
END;
$$;
SELECT pg_temp.assert_true(NOT EXISTS (SELECT id FROM applications_public WHERE slug = 'su-test-draft'), 'draft is hidden');
SELECT pg_temp.assert_true((SELECT form_url = 'https://docs.google.com/forms/d/e/test/viewform' AND form_id_param = 'entry.123456789' FROM applications_public WHERE slug = 'su-test-open'), 'open form URL and prefill field visible');
SELECT pg_temp.assert_true((SELECT count(*) = 3 FROM applications_public WHERE slug IN ('su-test-future', 'su-test-late', 'su-test-closed') AND form_url IS NULL AND form_id_param IS NULL), 'form URL and prefill field hidden unless open');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT acceptance_md FROM applications), 'student cannot read base messages');
SELECT pg_temp.expect_error('SELECT acceptance_md FROM applications_public', 'does not exist');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT rejection_md FROM applications), 'student cannot read base rejection messages');
DO $$
DECLARE
    t TEXT;
    row_count INT;
BEGIN
    FOREACH t IN ARRAY ARRAY['application_events', 'application_results', 'application_activity'] LOOP
        EXECUTE format('SELECT count(*) FROM %I', t) INTO row_count;
        IF row_count <> 0 THEN RAISE EXCEPTION 'FAIL: student read %', t; END IF;
    END LOOP;
    FOREACH t IN ARRAY ARRAY['application_viewers', 'application_reveals', 'application_reveal_failures', 'application_status_checks',
        'application_reviewers', 'user_anonymity_history'] LOOP
        PERFORM pg_temp.expect_error(format('SELECT count(*) FROM %I', t), 'permission denied');
    END LOOP;
END;
$$;
SELECT pg_temp.expect_error('INSERT INTO applications (slug, title) VALUES (''student-made'', ''Student'')', 'row-level security');
SELECT pg_temp.expect_error(format('INSERT INTO application_events (application_id, kind, title) VALUES (%s, ''review'', ''Fake'')', current_setting('test.apply_open')), 'row-level security');
SELECT pg_temp.expect_error(format('INSERT INTO application_results (application_id, anonymity_id, decision) VALUES (%s, ''AAAAAAAA'', ''accepted'')', current_setting('test.apply_open')), 'permission denied');
SELECT pg_temp.expect_error('SELECT * FROM get_application_submission_counts()', 'application admin required');
-- All admin endpoints must reject, including endpoints that return no rows.
SELECT pg_temp.expect_error(format('SELECT import_application_ids(%s, ARRAY[''AAAAAAAA''], ''submitted'', ''Test'')', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT post_application_broadcast(%s, ''review'', ''Test'', '''')', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT set_application_results(%s, ARRAY[''AAAAAAAA''], ARRAY[]::TEXT[], NULL)', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT add_released_results(%s, ARRAY[''AAAAAAAA''], ARRAY[]::TEXT[])', current_setting('test.apply_open')), 'application owner required');
SELECT pg_temp.expect_error(format('SELECT transfer_application_ownership(%s, ''su-applications-student@example.invalid'')', current_setting('test.apply_open')), 'application owner required');
CREATE FUNCTION pg_temp.release_current(app_id INT) RETURNS VOID LANGUAGE sql AS $$
    SELECT release_application_results(app_id, (SELECT results_saved_at FROM applications WHERE id=app_id),
        (SELECT updated_at FROM applications WHERE id=app_id));
$$;
GRANT EXECUTE ON FUNCTION pg_temp.release_current(INT) TO authenticated;
SELECT pg_temp.expect_error(format('SELECT pg_temp.release_current(%s)', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT * FROM get_application_people(%s)', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT get_application_viewer_emails(%s)', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT claim_application_email(%s, ''Hi'', repeat(''a'', 64), TRUE)', current_setting('test.apply_closed')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT * FROM list_reveal_lockouts(%s)', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT reset_reveal_attempts(%s, 1)', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT * FROM list_application_reviewers(%s)', current_setting('test.apply_open')), 'application owner required');
SELECT pg_temp.expect_error(format('SELECT add_application_reviewer(%s, ''su-applications-student2@example.invalid'')', current_setting('test.apply_open')), 'application owner required');
SELECT pg_temp.expect_error(format('SELECT remove_application_reviewer(%s, 1)', current_setting('test.apply_open')), 'application owner required');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''AAAAAAAA'')', current_setting('test.apply_open')), 'results not released');
SELECT pg_temp.expect_error(format('SELECT * FROM get_my_application_events(%s, NULL)', current_setting('test.apply_open')), 'invalid anonymity id');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''bad'')', current_setting('test.apply_open')), 'invalid anonymity id');
SELECT pg_temp.expect_error(format('SELECT * FROM get_my_application_events(%s, ''AAAAAAAA'')', current_setting('test.apply_draft')), 'application not available');
SELECT pg_temp.expect_error(format('SELECT * FROM get_application_broadcasts(%s)', current_setting('test.apply_draft')), 'application not available');
SELECT pg_temp.assert_true(get_my_reveal_attempts(current_setting('test.apply_open')::INT) = 10, 'ten reveal attempts to start');

SELECT record_application_view(current_setting('test.apply_open')::INT);
SELECT record_application_view(current_setting('test.apply_open')::INT);
SELECT record_application_view(current_setting('test.apply_draft')::INT);
SELECT record_application_view(current_setting('test.apply_full')::INT);
SELECT record_application_view(current_setting('test.apply_closed')::INT);
SELECT record_application_view(current_setting('test.apply_late')::INT);
RESET ROLE;
SELECT pg_temp.assert_true((SELECT array_agg(application_id) = ARRAY[current_setting('test.apply_open')::INT] FROM application_viewers),
    'views are recorded only while the form is open');
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_true((SELECT count(*) = 0 FROM get_application_broadcasts_many(ARRAY[current_setting('test.apply_open')::INT, current_setting('test.apply_draft')::INT])), 'no broadcasts yet');

-- Anonymity file: insert-if-absent, compare-and-swap replace, history and restore.
SELECT pg_temp.expect_error('SELECT set_my_anonymity_file(''bad id'')', 'invalid anonymity file id');
SELECT set_my_anonymity_file('test-drive-file-id');
SELECT pg_temp.assert_true(get_my_anonymity_file() = 'test-drive-file-id', 'own Drive file round trip');
SELECT set_my_anonymity_file('test-drive-file-id');
SELECT pg_temp.expect_error('SELECT set_my_anonymity_file(''other-drive-file-id'')', 'anonymity file already set');
SELECT pg_temp.expect_error('UPDATE user_anonymity SET drive_file_id = ''sneaky''', 'permission denied');
SELECT pg_temp.expect_error('INSERT INTO user_anonymity (user_id, drive_file_id) VALUES (1, ''sneaky'')', 'permission denied');
SELECT pg_temp.expect_error('SELECT replace_my_anonymity_file(''stale-file-id'', ''updated-drive-file-id'')', 'anonymity file changed on another device');
SELECT pg_temp.expect_error('SELECT replace_my_anonymity_file(NULL, ''updated-drive-file-id'')', 'anonymity file changed on another device');
SELECT replace_my_anonymity_file('test-drive-file-id', 'updated-drive-file-id');
SELECT pg_temp.assert_true(get_my_anonymity_file() = 'updated-drive-file-id', 'replace swaps the file');
SELECT pg_temp.assert_true((SELECT array_agg(drive_file_id) = ARRAY['test-drive-file-id'] FROM get_my_anonymity_history()), 'replaced file kept in history');
SELECT pg_temp.expect_error('SELECT restore_my_anonymity_file(''never-mine'')', 'anonymity file not in your history');
SELECT restore_my_anonymity_file('test-drive-file-id');
SELECT pg_temp.assert_true(get_my_anonymity_file() = 'test-drive-file-id', 'restore brings the old file back');
SELECT pg_temp.assert_true((SELECT array_agg(drive_file_id) = ARRAY['updated-drive-file-id'] FROM get_my_anonymity_history()), 'restore swaps the current file into history');
SELECT replace_my_anonymity_file('test-drive-file-id', 'updated-drive-file-id');
SELECT pg_temp.assert_true(get_my_anonymity_file() = 'updated-drive-file-id' AND (SELECT count(*) = 1 FROM get_my_anonymity_history()), 'replacing with a history file moves it out of history');
DO $$
DECLARE
    limited BOOLEAN := FALSE;
BEGIN
    FOR n IN 1..10 LOOP
        BEGIN
            PERFORM replace_my_anonymity_file(get_my_anonymity_file(), 'rotated-' || n);
        EXCEPTION WHEN OTHERS THEN
            IF SQLERRM NOT LIKE '%too many times recently%' THEN RAISE; END IF;
            limited := TRUE;
            EXIT;
        END;
    END LOOP;
    PERFORM pg_temp.assert_true(limited AND (SELECT count(*) = 5 FROM get_my_anonymity_history()), 'replacements are limited');
END;
$$;
SELECT restore_my_anonymity_file('updated-drive-file-id');

-- Status checks are rate limited per account, across applications, and record no ID or application.
DO $$
BEGIN
    FOR n IN 1..100 LOOP
        PERFORM * FROM get_my_application_events(current_setting('test.apply_open')::INT, lpad(to_hex(n), 8, '0'));
    END LOOP;
END;
$$;
SELECT pg_temp.expect_error(format('SELECT * FROM get_my_application_events(%s, ''FFFFFFFF'')', current_setting('test.apply_reveal')), 'too many status checks, try again later');
SELECT pg_temp.expect_error('SELECT id FROM application_reveals', 'permission denied');
RESET ROLE;
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_reveals WHERE application_id IN
    (current_setting('test.apply_open')::INT, current_setting('test.apply_reveal')::INT)), 'status checks record no reveals');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
    AND table_name = 'application_status_checks' AND (column_name LIKE '%anonymity%' OR column_name = 'application_id')), 'status check table holds no IDs or applications');
SELECT pg_temp.assert_true((SELECT calls = 100 FROM application_status_checks AS c JOIN users AS u ON u.id = c.user_id
    WHERE u.email = 'su-applications-student@example.invalid'), 'refused checks are not counted');
UPDATE application_status_checks SET window_start = window_start - interval '1 hour';
SELECT purge_application_records();
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_status_checks), 'old windows are purged');
SET LOCAL ROLE authenticated;
SELECT * FROM get_my_application_events(current_setting('test.apply_reveal')::INT, 'FFFFFFFF');
RESET ROLE;
SELECT pg_temp.assert_true((SELECT bool_and(calls = 1) FROM application_status_checks), 'a new hour resets the count');
SET LOCAL ROLE authenticated;

-- An APPLICATIONS holder sees only applications they created or review.
SELECT pg_temp.as_user('su-applications-outsider@example.invalid');
SELECT pg_temp.assert_true(public.is_apply_admin() AND NOT public.is_apply_admin_for(current_setting('test.apply_open')::INT), 'outsider holds the permission but not this application');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM applications WHERE slug LIKE 'su-test-%'), 'outsider admin list excludes others');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM applications_public WHERE slug IN ('su-test-draft', 'su-test-draft2')), 'outsider cannot see others'' drafts');
SELECT pg_temp.assert_true((SELECT form_url IS NULL FROM applications_public WHERE slug = 'su-test-closed'), 'outsider cannot see closed form URL');
SELECT pg_temp.expect_error(format('SELECT import_application_ids(%s, ARRAY[''AAAAAAAA''], ''submitted'', ''Test'')', current_setting('test.apply_open')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT get_application_viewer_emails(%s)', current_setting('test.apply_closed')), 'application admin required');
SELECT pg_temp.expect_error(format('SELECT * FROM list_application_reviewers(%s)', current_setting('test.apply_open')), 'application owner required');
SELECT pg_temp.expect_error(format('INSERT INTO applications (slug, title, created_by) VALUES (''su-test-forged'', ''Forged'', %s)', current_setting('test.admin_id')), 'permission denied');
SELECT pg_temp.expect_error('INSERT INTO applications (id, slug, title) VALUES (999999, ''su-test-forged'', ''Forged'')', 'permission denied');
SELECT pg_temp.expect_error('INSERT INTO applications (slug, title, public_id) VALUES (''su-test-forged'', ''Forged'', repeat(''0'', 24))', 'permission denied');
SELECT pg_temp.expect_error(format('UPDATE applications SET viewers_read_at = NULL WHERE id = %s', current_setting('test.apply_open')), 'permission denied');
SELECT pg_temp.expect_error('INSERT INTO permissions (user_id, permission) VALUES (1, ''APPLICATIONS'')', 'row-level security');
DO $$
DECLARE
    new_id INT;
    changed_rows INT;
BEGIN
    INSERT INTO applications (slug, title) VALUES ('su-test-outsider', 'Outsider test') RETURNING id INTO new_id;
    PERFORM set_config('test.apply_outsider', new_id::TEXT, TRUE);
    PERFORM pg_temp.assert_true((SELECT created_by = current_setting('test.outsider_id')::INT FROM applications WHERE id = new_id), 'creator recorded from the caller');
    PERFORM pg_temp.assert_true(public.is_apply_admin_for(new_id) AND public.is_apply_owner(new_id), 'creator owns the new application');
    UPDATE apply_settings SET hero_title = 'Applications admin title';
    GET DIAGNOSTICS changed_rows = ROW_COUNT;
    PERFORM pg_temp.assert_true(changed_rows = 0, 'APPLICATIONS holders cannot edit recruiting settings');
END;
$$;
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM application_activity WHERE action = 'created' AND application_id = current_setting('test.apply_outsider')::INT), 'creator reads own activity');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_activity WHERE application_id = current_setting('test.apply_open')::INT OR application_id IS NULL), 'outsider reads no other activity');

SELECT pg_temp.as_user('su-applications-admin@example.invalid');
SELECT pg_temp.assert_true(public.is_apply_admin() AND public.is_apply_admin_for(current_setting('test.apply_open')::INT), 'creator with APPLICATIONS manages the application');
SELECT pg_temp.assert_true(NOT public.is_apply_admin_for(current_setting('test.apply_outsider')::INT), 'creator cannot manage others');
SELECT pg_temp.assert_true((SELECT acceptance_md = 'Welcome!' AND rejection_md = 'Sorry.' FROM applications WHERE slug = 'su-test-open'), 'admin can reload decision messages');
UPDATE applications SET organizer = 'Junior Caucus' WHERE slug = 'su-test-open';
SELECT pg_temp.assert_true((SELECT organizer = 'Junior Caucus' FROM applications_public WHERE slug = 'su-test-open'), 'admin can set caucus organizer');
SELECT pg_temp.expect_error('UPDATE applications SET organizer = NULL WHERE slug = ''su-test-open''', 'not-null constraint');
SELECT pg_temp.expect_error('UPDATE applications SET organizer = repeat(''x'', 81) WHERE slug = ''su-test-open''', 'check constraint');
UPDATE applications SET organizer = repeat('x', 80) WHERE slug = 'su-test-open';
SELECT pg_temp.assert_true((SELECT char_length(organizer) = 80 FROM applications_public WHERE slug = 'su-test-open'), '80-character organizer accepted');
UPDATE applications SET organizer = 'Junior Caucus' WHERE slug = 'su-test-open';
SELECT pg_temp.assert_true((SELECT details #>> '{changes,organizer,from}' = repeat('x', 80) AND details->'fields' = '["organizer"]'
    FROM application_activity WHERE application_id = current_setting('test.apply_open')::INT AND action = 'details_changed'
    ORDER BY id DESC LIMIT 1), 'detail changes logged with old and new values');
UPDATE applications SET description_md = 'Long text' WHERE slug = 'su-test-open';
SELECT pg_temp.assert_true((SELECT details->'changes' = '{}' AND details->'fields' = '["description_md"]'
    FROM application_activity WHERE application_id = current_setting('test.apply_open')::INT AND action = 'details_changed'
    ORDER BY id DESC LIMIT 1), 'long text changes logged by name only');
SELECT pg_temp.expect_error(format('UPDATE applications SET status = ''archived'' WHERE id = %s', current_setting('test.apply_draft2')), 'delete a draft instead of archiving it');
SELECT pg_temp.assert_true(EXISTS (SELECT id FROM applications_public WHERE slug = 'su-test-draft'), 'admin sees draft');
SELECT pg_temp.assert_true((SELECT count(*) = 4 FROM applications_public WHERE slug IN ('su-test-open', 'su-test-future', 'su-test-late', 'su-test-closed') AND form_url IS NOT NULL), 'admin sees every form URL');
SELECT pg_temp.assert_true((SELECT form_id_param = 'entry.42' FROM applications_public WHERE slug = 'su-test-closed'), 'admin sees prefill field');
SELECT pg_temp.expect_error('SELECT count(*) FROM application_viewers', 'permission denied');
SELECT pg_temp.expect_error('DELETE FROM application_viewers', 'permission denied');
SELECT pg_temp.expect_error(format('SELECT get_application_viewer_emails(%s)', current_setting('test.apply_open')), 'after the application closes');
SELECT pg_temp.expect_error(format('SELECT get_application_viewer_emails(%s)', current_setting('test.apply_draft')), 'after the application closes');
SELECT pg_temp.expect_error(format('UPDATE applications SET anonymity = ''hybrid'' WHERE id = %s', current_setting('test.apply_reveal')), 'anonymity cannot change');
SELECT pg_temp.expect_error(format('UPDATE applications SET public_id = repeat(''0'', 24) WHERE id = %s', current_setting('test.apply_open')), 'permission denied');
SELECT pg_temp.expect_error(format('UPDATE applications SET created_by = %s WHERE id = %s', current_setting('test.outsider_id'), current_setting('test.apply_open')), 'permission denied');
SELECT pg_temp.expect_error(format('SELECT get_application_viewer_emails(%s)', current_setting('test.apply_full')), 'hybrid application required');
SELECT pg_temp.assert_true(get_my_anonymity_file() IS NULL, 'admin RPC returns no Drive ID of their own');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM user_anonymity WHERE drive_file_id = 'updated-drive-file-id'), 'admin cannot read another user Drive ID');
-- Anonymity is fixed once an application leaves draft, even with no views.
UPDATE applications SET anonymity = 'full' WHERE id = current_setting('test.apply_draft')::INT;
UPDATE applications SET anonymity = 'hybrid' WHERE id = current_setting('test.apply_draft')::INT;
SELECT pg_temp.expect_error('UPDATE applications SET anonymity = ''full'' WHERE slug = ''su-test-future''', 'anonymity cannot change');
SELECT pg_temp.expect_error('UPDATE applications SET status = ''draft'' WHERE slug = ''su-test-future''', 'cannot return to draft');
-- Only release_application_results may release.
SELECT pg_temp.expect_error('UPDATE applications SET status = ''results_released'' WHERE slug = ''su-test-closed''', 'release_application_results');
SELECT pg_temp.expect_error('INSERT INTO applications (slug, title, status) VALUES (''pre-released'', ''Pre-released'', ''results_released'')', 'release_application_results');
SELECT pg_temp.expect_error(format('UPDATE applications SET anonymity = ''full'' WHERE id = %s', current_setting('test.apply_open')), 'anonymity cannot change');
SELECT pg_temp.expect_error(format('DELETE FROM applications WHERE id = %s', current_setting('test.apply_open')), 'only draft applications');
SELECT pg_temp.expect_error(format('SELECT pg_temp.release_current(%s)', current_setting('test.apply_open')), 'application must be closed');
SELECT pg_temp.expect_error(format('SELECT pg_temp.release_current(%s)', current_setting('test.apply_closed')), 'enter results before releasing');

-- Opening, reopening and deadlines.
SELECT pg_temp.expect_error(format('UPDATE applications SET deadline = now() - interval ''1 hour'', status = ''open'' WHERE id = %s', current_setting('test.apply_draft2')), 'the deadline has already passed');
SELECT pg_temp.expect_error(format('UPDATE applications SET status = ''open'' WHERE id = %s', current_setting('test.apply_reopen')), 'the deadline has already passed');
UPDATE applications SET status = 'open', deadline = now() + interval '1 day' WHERE id = current_setting('test.apply_reopen')::INT;
UPDATE applications SET deadline = now() + interval '2 days' WHERE id = current_setting('test.apply_reopen')::INT;
UPDATE applications SET status = 'closed' WHERE id = current_setting('test.apply_reopen')::INT;
SELECT pg_temp.expect_error(format('SELECT get_application_viewer_emails(%s)', current_setting('test.apply_reopen')), 'fewer than 5 people viewed this application');
RESET ROLE;
INSERT INTO users (first_name, last_name, email, active)
SELECT 'Viewer', n::TEXT, 'su-applications-viewer' || n || '@example.invalid', n <> 5 FROM generate_series(1, 5) AS n;
INSERT INTO application_viewers (application_id, user_id)
SELECT a.id, u.id FROM applications AS a, users AS u
WHERE a.slug IN ('su-test-reopen', 'su-test-open') AND u.email LIKE 'su-applications-viewer%@example.invalid';
SELECT set_config('test.reopen_updated', (SELECT updated_at::TEXT FROM applications WHERE id = current_setting('test.apply_reopen')::INT), TRUE);
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_true((SELECT cardinality(e) = 4 AND NOT 'su-applications-viewer5@example.invalid' = ANY(e)
    FROM get_application_viewer_emails(current_setting('test.apply_reopen')::INT) AS e), 'viewer emails skip inactive users');
SELECT get_application_viewer_emails(current_setting('test.apply_reopen')::INT);
SELECT pg_temp.assert_true((SELECT viewers_read_at IS NOT NULL AND updated_at::TEXT = current_setting('test.reopen_updated')
    FROM applications WHERE id = current_setting('test.apply_reopen')::INT), 'reading viewers marks viewers_read_at, not updated_at');
SELECT pg_temp.expect_error(format('UPDATE applications SET status = ''open'' WHERE id = %s', current_setting('test.apply_reopen')), 'this application can’t reopen because viewer emails were read');
-- A draft has no readable viewer list, so it can open, close and reopen.
UPDATE applications SET status = 'open', deadline = now() + interval '1 day' WHERE id = current_setting('test.apply_draft')::INT;
UPDATE applications SET status = 'closed' WHERE id = current_setting('test.apply_draft')::INT;
UPDATE applications SET status = 'open' WHERE id = current_setting('test.apply_draft')::INT;
UPDATE applications SET status = 'closed' WHERE id = current_setting('test.apply_draft')::INT;
SELECT pg_temp.assert_true((SELECT count(*) = 2 FROM application_activity WHERE application_id = current_setting('test.apply_reopen')::INT AND action = 'dates_changed'), 'each date change logged');
SELECT pg_temp.assert_true((SELECT count(*) = 2 FROM application_activity WHERE application_id = current_setting('test.apply_reopen')::INT AND action = 'status_changed'
    AND actor_id = current_setting('test.admin_id')::INT), 'status changes logged with the actor');
SELECT pg_temp.assert_true((SELECT count(*) = 1 AND min((details->>'count')::INT) = 4 FROM application_activity WHERE application_id = current_setting('test.apply_reopen')::INT AND action = 'viewer_emails_read'), 'the first viewer read is logged as a count');

-- Reviewers are per application and managed by the owner.
SELECT pg_temp.assert_true((SELECT count(*) = 1 AND bool_and(is_owner) FROM list_application_reviewers(current_setting('test.apply_open')::INT)), 'owner listed first');
SELECT pg_temp.expect_error(format('SELECT add_application_reviewer(%s, ''nobody@example.invalid'')', current_setting('test.apply_open')), 'no user with that email');
SELECT pg_temp.expect_error(format('SELECT add_application_reviewer(%s, ''su-applications-student@example.invalid'')', current_setting('test.apply_open')), 'that user needs the Applications permission first');
SELECT add_application_reviewer(current_setting('test.apply_open')::INT, ' SU-Applications-Reviewer@Example.invalid ');
SELECT add_application_reviewer(current_setting('test.apply_open')::INT, 'su-applications-reviewer@example.invalid');
SELECT add_application_reviewer(current_setting('test.apply_closed')::INT, 'su-applications-reviewer@example.invalid');
SELECT pg_temp.assert_true((SELECT count(*) = 2 AND count(*) FILTER (WHERE NOT is_owner AND email = 'su-applications-reviewer@example.invalid') = 1
    FROM list_application_reviewers(current_setting('test.apply_open')::INT)), 'reviewer listed');
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM application_activity WHERE application_id = current_setting('test.apply_open')::INT AND action = 'reviewer_added'), 'reviewer added once and logged');
SELECT pg_temp.as_user('su-applications-reviewer@example.invalid');
SELECT pg_temp.assert_true(public.is_apply_admin_for(current_setting('test.apply_open')::INT) AND NOT public.is_apply_owner(current_setting('test.apply_open')::INT), 'reviewer manages but does not own');
SELECT pg_temp.assert_true((SELECT array_agg(slug ORDER BY slug) = ARRAY['su-test-closed', 'su-test-open'] FROM applications WHERE slug LIKE 'su-test-%'), 'reviewer sees only reviewed applications');
SELECT pg_temp.expect_error('UPDATE applications SET form_url = ''https://docs.google.com/forms/d/e/other/viewform'' WHERE slug = ''su-test-open''', 'only the owner can change the form link');
UPDATE applications SET form_url = 'https://docs.google.com/forms/d/e/other/viewform' WHERE slug = 'su-test-closed';
SELECT pg_temp.assert_true((SELECT details #>> '{changes,form_url,to}' LIKE '%other%' FROM application_activity
    WHERE application_id = current_setting('test.apply_closed')::INT AND action = 'details_changed' ORDER BY id DESC LIMIT 1), 'form link changes logged');
SELECT pg_temp.expect_error(format('SELECT add_application_reviewer(%s, ''su-applications-outsider@example.invalid'')', current_setting('test.apply_open')), 'application owner required');
SELECT pg_temp.expect_error(format('SELECT * FROM list_application_reviewers(%s)', current_setting('test.apply_open')), 'application owner required');
SELECT pg_temp.as_user('su-applications-admin@example.invalid');
SELECT remove_application_reviewer(current_setting('test.apply_closed')::INT, current_setting('test.reviewer_id')::INT);
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM application_activity WHERE application_id = current_setting('test.apply_closed')::INT AND action = 'reviewer_removed'), 'reviewer removal logged');
SELECT pg_temp.as_user('su-applications-reviewer@example.invalid');
SELECT pg_temp.assert_true(NOT public.is_apply_admin_for(current_setting('test.apply_closed')::INT), 'removed reviewer loses access');
SELECT pg_temp.as_user('su-applications-admin@example.invalid');
SELECT pg_temp.expect_error(format('SELECT transfer_application_ownership(%s, ''su-applications-student@example.invalid'')', current_setting('test.apply_closed')), 'that user needs the Applications permission first');
SELECT pg_temp.expect_error(format('SELECT transfer_application_ownership(%s, ''su-applications-admin@example.invalid'')', current_setting('test.apply_closed')), 'they already own this application');
SELECT transfer_application_ownership(current_setting('test.apply_closed')::INT, 'su-applications-reviewer@example.invalid');
SELECT pg_temp.assert_true(public.is_apply_admin_for(current_setting('test.apply_closed')::INT) AND NOT public.is_apply_owner(current_setting('test.apply_closed')::INT), 'old owner stays on as a reviewer');
SELECT pg_temp.as_user('su-applications-reviewer@example.invalid');
SELECT pg_temp.assert_true(public.is_apply_owner(current_setting('test.apply_closed')::INT), 'new owner owns it');
SELECT transfer_application_ownership(current_setting('test.apply_closed')::INT, 'su-applications-admin@example.invalid');
SELECT pg_temp.assert_true((SELECT count(*) = 2 FROM application_activity WHERE application_id = current_setting('test.apply_closed')::INT AND action = 'ownership_transferred'), 'transfers logged');
SELECT pg_temp.as_user('su-applications-admin@example.invalid');
SELECT remove_application_reviewer(current_setting('test.apply_closed')::INT, current_setting('test.reviewer_id')::INT);

-- Events: SELECT, INSERT and DELETE only; created_at is server-set.
SELECT pg_temp.expect_error(format('INSERT INTO application_events (application_id, kind, title, created_at) VALUES (%s, ''review'', ''Backdated'', now() - interval ''1 year'')', current_setting('test.apply_closed')), 'permission denied');
INSERT INTO application_events (application_id, kind, title) VALUES (current_setting('test.apply_closed')::INT, 'review', 'Direct');
SELECT pg_temp.expect_error(format('UPDATE application_events SET created_at = now() - interval ''1 year'' WHERE application_id = %s', current_setting('test.apply_closed')), 'permission denied');
DELETE FROM application_events WHERE application_id = current_setting('test.apply_closed')::INT;
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM application_activity WHERE application_id = current_setting('test.apply_closed')::INT AND action = 'events_deleted' AND (details->>'count')::INT = 1), 'event deletion logged as a count');
SELECT pg_temp.expect_error(format('SELECT import_application_ids(%s, ARRAY[''AAAAAAAA''], ''action_needed'', ''Book a slot'', ''Pick one at https://example.invalid'')', current_setting('test.apply_closed')), 'can’t include links');
SELECT pg_temp.expect_error(format('INSERT INTO application_events (application_id, anonymity_id, kind, title, body_md) VALUES (%s, ''AAAAAAAA'', ''status_update'', ''Hi'', ''[here](mailto:x@example.invalid)'')', current_setting('test.apply_closed')), 'can’t include links');
SELECT post_application_broadcast(current_setting('test.apply_closed')::INT, 'status_update', 'Info', 'Slides: https://example.invalid');
DELETE FROM application_events WHERE application_id = current_setting('test.apply_closed')::INT;

DO $$
DECLARE
    report JSONB;
BEGIN
    report := import_application_ids(current_setting('test.apply_open')::INT,
        ARRAY[' aaaaaaaa ', 'AAAAAAAA', 'bbbbbbbb', 'bad', NULL], 'submitted', 'Application Submitted');
    PERFORM pg_temp.assert_true(report->>'inserted' = '2', 'import inserts only two valid unique IDs');
    PERFORM pg_temp.assert_true(report->>'duplicates_in_input' = '1', 'import duplicate count');
    PERFORM pg_temp.assert_true(report->'invalid' = '["BAD", null]'::JSONB, 'import invalid IDs');
    PERFORM pg_temp.assert_true(report->>'already_imported' = '0', 'nothing previously imported');
    PERFORM pg_temp.assert_true((SELECT count(*) = 2 FROM application_events WHERE application_id = current_setting('test.apply_open')::INT), 'import persisted two events');
    report := import_application_ids(current_setting('test.apply_open')::INT,
        ARRAY['aaaaaaaa', 'BBBBBBBB', 'eeeeeeee'], 'submitted', 'Application Submitted');
    PERFORM pg_temp.assert_true(report->>'inserted' = '1' AND report->>'already_imported' = '2', 're-import skips existing submissions');
    PERFORM pg_temp.assert_true((SELECT anonymity_id = 'EEEEEEEE' FROM application_events
        WHERE id = (report->'event_ids'->>0)::INT) AND jsonb_array_length(report->'event_ids') = 1, 'import returns only the new event ids');
    PERFORM pg_temp.assert_true((SELECT count(*) = 3 FROM application_events WHERE application_id = current_setting('test.apply_open')::INT AND kind = 'submitted'), 're-import does not duplicate');
    PERFORM pg_temp.expect_error(format('INSERT INTO application_events (application_id, anonymity_id, kind, title) VALUES (%s, ''AAAAAAAA'', ''submitted'', ''Again'')', current_setting('test.apply_open')), 'application_events_one_submission');
    PERFORM import_application_ids(current_setting('test.apply_open')::INT, ARRAY['EEEEEEEE'], 'action_needed', 'First');
    report := import_application_ids(current_setting('test.apply_open')::INT, ARRAY['EEEEEEEE'], 'action_needed', 'Second');
    PERFORM pg_temp.assert_true(report->>'inserted' = '1', 'other event kinds may repeat');
    PERFORM pg_temp.assert_true((SELECT submitted = 3 FROM get_application_submission_counts() WHERE application_id = current_setting('test.apply_open')::INT), 'submission count per application');
    PERFORM pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM get_application_submission_counts() WHERE application_id = current_setting('test.apply_full')::INT), 'no submissions, no row');
    PERFORM pg_temp.assert_true((SELECT sum((details->>'count')::INT) = 5 FROM application_activity
        WHERE application_id = current_setting('test.apply_open')::INT AND action = 'events_posted'), 'imports logged as counts');
END;
$$;
SELECT post_application_broadcast(current_setting('test.apply_open')::INT, 'status_update', 'Broadcast', 'For everyone');
SELECT pg_temp.expect_error(format('UPDATE applications SET anonymity = ''full'' WHERE id = %s', current_setting('test.apply_open')), 'anonymity cannot change');
-- An event also locks anonymity when there are no viewer rows.
SELECT post_application_broadcast(current_setting('test.apply_full')::INT, 'review', 'Test', '');
SELECT pg_temp.expect_error(format('UPDATE applications SET anonymity = ''hybrid'' WHERE id = %s', current_setting('test.apply_full')), 'anonymity cannot change');
SELECT pg_temp.assert_true(set_application_results(current_setting('test.apply_open')::INT, ARRAY['CCCCCCCC'], ARRAY['DDDDDDDD'], NULL) - 'saved_at' = '{"accepted":1,"rejected":1}'::JSONB, 'initial result counts');
SELECT pg_temp.expect_error(format('SELECT set_application_results(%s, ARRAY[''CCCCCCCC''], ARRAY[]::TEXT[], NULL)', current_setting('test.apply_open')), 'results were changed by someone else');
CREATE FUNCTION pg_temp.saved_at(p_id INT) RETURNS TIMESTAMPTZ LANGUAGE sql AS $$ SELECT results_saved_at FROM applications WHERE id = p_id $$;
GRANT EXECUTE ON FUNCTION pg_temp.saved_at(INT) TO authenticated;
SELECT pg_temp.assert_true(set_application_results(current_setting('test.apply_open')::INT, ARRAY[' aaaaaaaa ', 'AAAAAAAA'], ARRAY['bbbbbbbb'], pg_temp.saved_at(current_setting('test.apply_open')::INT)) - 'saved_at' = '{"accepted":1,"rejected":1}'::JSONB, 'replacement result counts');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_results WHERE anonymity_id IN ('CCCCCCCC', 'DDDDDDDD')), 'stale results removed');
SELECT pg_temp.expect_error(format('SELECT set_application_results(%s, ARRAY[''aaaaaaaa''], ARRAY['' AAAAAAAA ''], %L)', current_setting('test.apply_open'), pg_temp.saved_at(current_setting('test.apply_open')::INT)), 'overlap');
SELECT pg_temp.expect_error(format('SELECT set_application_results(%s, ARRAY[''bad''], ARRAY[]::TEXT[], %L)', current_setting('test.apply_open'), pg_temp.saved_at(current_setting('test.apply_open')::INT)), 'invalid anonymity id');
SELECT pg_temp.assert_true((SELECT count(*) = 2 FROM application_results WHERE application_id = current_setting('test.apply_open')::INT), 'failed replacement preserves previous results');
SELECT pg_temp.expect_error(format('INSERT INTO application_results (application_id, anonymity_id, decision) VALUES (%s, ''CCCCCCCC'', ''accepted'')', current_setting('test.apply_open')), 'permission denied');
SELECT pg_temp.assert_true((SELECT count(*) = 2 AND bool_and(details ?& ARRAY['accepted', 'rejected']) FROM application_activity
    WHERE application_id = current_setting('test.apply_open')::INT AND action = 'results_saved'), 'result saves logged');
-- Names stay hidden before release, even if a reveal row exists.
RESET ROLE;
INSERT INTO application_reveals (application_id, user_id, anonymity_id, purpose)
SELECT current_setting('test.apply_closed')::INT, id, 'ABABABAB', 'result' FROM users WHERE email = 'su-applications-student@example.invalid';
SELECT pg_temp.expect_error(format('INSERT INTO application_reveals (application_id, user_id, anonymity_id, purpose) VALUES (%s, 1, ''ABABABAB'', ''status'')', current_setting('test.apply_closed')), 'check constraint');
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM get_application_people(current_setting('test.apply_closed')::INT)), 'no people before release');
SELECT pg_temp.expect_error('SELECT 1 FROM application_reveals', 'permission denied');
SELECT pg_temp.expect_error(format('SELECT * FROM list_reveal_lockouts(%s)', current_setting('test.apply_closed')), 'results not released');
SELECT pg_temp.expect_error(format('SELECT reset_reveal_attempts(%s, 1)', current_setting('test.apply_closed')), 'results not released');
UPDATE applications SET status = 'closed' WHERE id = current_setting('test.apply_open')::INT;
SELECT pg_temp.assert_true((SELECT cardinality(e) = 5 AND 'su-applications-student@example.invalid' = ANY(e)
    FROM get_application_viewer_emails(current_setting('test.apply_open')::INT) AS e), 'hybrid viewer is deduplicated');
SELECT pg_temp.expect_error(format('SELECT claim_application_email(%s, ''Hi'', ''not-a-hash'', TRUE)', current_setting('test.apply_open')), 'invalid email');
SELECT pg_temp.assert_true(cardinality(claim_application_email(current_setting('test.apply_open')::INT, ' Hi ', repeat('a', 64), TRUE)) = 5, 'dry run returns recipients');
SELECT claim_application_email(current_setting('test.apply_open')::INT, 'Hi', repeat('a', 64), FALSE);
SELECT pg_temp.assert_true((SELECT array_agg(details ORDER BY id) = ARRAY[
        jsonb_build_object('recipients', 5, 'dry_run', TRUE, 'subject', 'Hi', 'body_sha256', repeat('a', 64)),
        jsonb_build_object('recipients', 5, 'dry_run', FALSE, 'subject', 'Hi', 'body_sha256', repeat('a', 64))]
    FROM application_activity WHERE application_id = current_setting('test.apply_open')::INT AND action = 'viewer_emails_sent'), 'sends logged with a real count, subject and hash');
SELECT pg_temp.expect_error(format('SELECT claim_application_email(%s, ''Hi'', repeat(''a'', 64), FALSE)', current_setting('test.apply_open')), 'this exact email was already sent');
SELECT pg_temp.expect_error(format('SELECT claim_application_email(%s, ''Hi'', repeat(''b'', 64), FALSE)', current_setting('test.apply_open')), 'less than 10 minutes ago');
SELECT pg_temp.expect_error(format('SELECT pg_temp.release_current(%s)', current_setting('test.apply_open')), '1 submitted IDs have no decision');
SELECT set_application_results(current_setting('test.apply_open')::INT, ARRAY['AAAAAAAA'], ARRAY['BBBBBBBB', 'EEEEEEEE'], pg_temp.saved_at(current_setting('test.apply_open')::INT));
UPDATE applications SET acceptance_md = ' ' WHERE id = current_setting('test.apply_open')::INT;
SELECT pg_temp.expect_error(format('SELECT pg_temp.release_current(%s)', current_setting('test.apply_open')), 'write the acceptance message first');
UPDATE applications SET acceptance_md = 'Welcome!' WHERE id = current_setting('test.apply_open')::INT;
SELECT pg_temp.release_current(current_setting('test.apply_open')::INT);
SELECT pg_temp.expect_error(format('SELECT set_application_results(%s, ARRAY[''CCCCCCCC''], ARRAY[]::TEXT[], %L)', current_setting('test.apply_open'), pg_temp.saved_at(current_setting('test.apply_open')::INT)), 'results cannot change after release');
SELECT pg_temp.assert_true(add_released_results(current_setting('test.apply_open')::INT, ARRAY['AAAAAAAA', 'ABCDEF12'], ARRAY[]::TEXT[]) = '{"added": 1, "already_decided": 1}'::JSONB, 'decisions can be added after release, never changed');
SELECT pg_temp.assert_true((SELECT decision = 'accepted' FROM application_results WHERE application_id = current_setting('test.apply_open')::INT AND anonymity_id = 'AAAAAAAA'), 'existing decision kept');
SELECT pg_temp.expect_error(format('UPDATE applications SET acceptance_md = ''Changed'' WHERE id = %s', current_setting('test.apply_open')), 'decision messages cannot change');
SELECT pg_temp.assert_true((SELECT count(*) = 4 FROM application_results WHERE application_id = current_setting('test.apply_open')::INT), 'released results unchanged');
SELECT pg_temp.assert_true(EXISTS (SELECT id FROM application_events WHERE application_id = current_setting('test.apply_open')::INT AND anonymity_id IS NULL AND kind = 'review' AND title = 'Results are out'), 'release broadcast');
SELECT pg_temp.assert_true(EXISTS (SELECT id FROM applications_public WHERE id = current_setting('test.apply_open')::INT AND results_released_at IS NOT NULL), 'release timestamp');
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM application_activity WHERE application_id = current_setting('test.apply_open')::INT AND action = 'results_released'), 'release logged');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_activity WHERE details::TEXT ~ '(AAAAAAAA|BBBBBBBB|CCCCCCCC|DDDDDDDD|EEEEEEEE|ABCDEF12)'), 'activity never holds anonymity IDs');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''AAAAAAAA'')', current_setting('test.apply_open')), 'organizers can’t view results');

SELECT pg_temp.as_user('su-applications-student@example.invalid');
SELECT pg_temp.assert_true((SELECT organizer = 'Junior Caucus' FROM applications_public WHERE slug = 'su-test-open'), 'student can read custom organizer');
SELECT pg_temp.assert_true((SELECT count(*) = 2 AND bool_and(kind IN ('status_update', 'review')) FROM get_application_broadcasts(current_setting('test.apply_open')::INT)), 'broadcasts without an ID');
SELECT pg_temp.assert_true((SELECT array_agg(title) = ARRAY['Results are out', 'Broadcast'] FROM get_application_broadcasts(current_setting('test.apply_open')::INT)), 'newest broadcast first');
SELECT pg_temp.assert_true((SELECT array_agg(title) = ARRAY['Results are out', 'Test', 'Broadcast'] FROM get_application_broadcasts_many(
    ARRAY[current_setting('test.apply_open')::INT, current_setting('test.apply_full')::INT])), 'broadcasts for several applications');
SELECT pg_temp.assert_true((SELECT decision = 'accepted' AND message_md = 'Welcome!' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'aaaaaaaa')), 'accepted decision and message');
SELECT pg_temp.assert_true((SELECT decision = 'accepted' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'AAAAAAAA')), 'repeat same result allowed');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''BBBBBBBB'')', current_setting('test.apply_open')), 'result already revealed with another id');
DO $$
DECLARE
    t TEXT;
    row_count INT;
BEGIN
    FOREACH t IN ARRAY ARRAY['application_events', 'application_results', 'application_activity'] LOOP
        EXECUTE format('SELECT count(*) FROM %I', t) INTO row_count;
        IF row_count <> 0 THEN RAISE EXCEPTION 'FAIL: student read populated %', t; END IF;
    END LOOP;
END;
$$;
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM get_my_application_events(current_setting('test.apply_full')::INT, 'AAAAAAAA') WHERE is_broadcast), 'event RPC returns broadcast');

SELECT pg_temp.as_user('su-applications-site-admin@example.invalid');
SELECT pg_temp.assert_true(public.is_apply_admin() AND public.is_apply_admin_for(current_setting('test.apply_outsider')::INT), 'site ADMIN manages every application');
SELECT pg_temp.assert_true((SELECT count(*) = 3 FROM get_my_application_events(current_setting('test.apply_open')::INT, 'AAAAAAAA')), 'event RPC returns own event plus broadcasts only');
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM get_my_application_events(current_setting('test.apply_open')::INT, 'AAAAAAAA') WHERE NOT is_broadcast AND kind = 'submitted'), 'event RPC flags targeted events');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''BBBBBBBB'')', current_setting('test.apply_open')), 'organizers can’t view results');
SELECT pg_temp.assert_true(EXISTS (SELECT 1 FROM get_application_people(current_setting('test.apply_open')::INT) WHERE email = 'su-applications-student@example.invalid' AND purpose = 'result' AND decision = 'accepted'), 'people joins users and results');
SELECT pg_temp.assert_true((SELECT count(*) = 2 FROM list_application_reviewers(current_setting('test.apply_open')::INT)), 'site ADMIN lists reviewers');
DO $$
DECLARE
    changed_rows INT;
BEGIN
    UPDATE apply_settings SET hero_title = 'Site admin title';
    GET DIAGNOSTICS changed_rows = ROW_COUNT;
    PERFORM pg_temp.assert_true(changed_rows = 1, 'site ADMIN edits recruiting settings');
END;
$$;
INSERT INTO permissions (user_id, permission) VALUES (current_setting('test.student2_id')::INT, 'APPLICATIONS');
DELETE FROM permissions WHERE user_id = current_setting('test.student2_id')::INT AND permission = 'APPLICATIONS';
SELECT pg_temp.assert_true((SELECT array_agg(action ORDER BY id) = ARRAY['permission_granted', 'permission_revoked'] FROM application_activity
    WHERE application_id IS NULL AND details->>'user_id' = current_setting('test.student2_id')), 'permission changes logged for site admins');
SELECT pg_temp.as_user('su-applications-student2@example.invalid');
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM get_my_application_events(current_setting('test.apply_open')::INT, 'BBBBBBBB') WHERE NOT is_broadcast), 'another user ID shows its events');
SELECT pg_temp.assert_true((SELECT decision = 'rejected' AND message_md = 'Sorry.' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'BBBBBBBB')), 'rejected decision and message');
SELECT pg_temp.as_user('su-applications-site-admin@example.invalid');
SELECT pg_temp.expect_error('SELECT 1 FROM application_reveals', 'permission denied');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'get_application_people'
    AND proargnames && ARRAY['anonymity_id', 'created_at', 'shared_id']), 'people never returns IDs, times or shared flags');
SELECT pg_temp.assert_true((SELECT array_agg(email) = ARRAY['su-applications-student2@example.invalid', 'su-applications-student@example.invalid']
    FROM get_application_people(current_setting('test.apply_open')::INT)), 'people sorted by name');
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM get_application_people(current_setting('test.apply_open')::INT) WHERE email = 'su-applications-student2@example.invalid'), 'only the result reveal is recorded');
SELECT pg_temp.assert_true((SELECT bool_and(purpose = 'result') FROM get_application_people(current_setting('test.apply_open')::INT)), 'people lists result reveals only');
-- An unknown ID records nothing and does not consume the one-ID allowance.
SELECT pg_temp.as_user('su-applications-outsider@example.invalid');
SELECT pg_temp.assert_true((SELECT decision = 'unknown' AND message_md = '' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'FFFFFFFF')), 'unknown decision');
RESET ROLE;
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_reveals WHERE anonymity_id = 'FFFFFFFF' AND purpose = 'result'), 'unknown reveal not recorded');
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_true((SELECT decision = 'accepted' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'AAAAAAAA')), 'correct ID after unknown');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''FFFFFFFF'')', current_setting('test.apply_open')), 'result already revealed with another id');
-- Unknown-ID guessing is capped per user and application, counting distinct IDs.
RESET ROLE;
INSERT INTO users (first_name, last_name, email) VALUES ('Applications', 'Guesser', 'su-applications-guesser@example.invalid');
SELECT set_config('test.guesser_id', (SELECT id::TEXT FROM users WHERE email = 'su-applications-guesser@example.invalid'), TRUE);
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('su-applications-guesser@example.invalid');
SELECT reveal_application_result(current_setting('test.apply_open')::INT, '00000001');
SELECT reveal_application_result(current_setting('test.apply_open')::INT, '00000001');
SELECT pg_temp.assert_true(get_my_reveal_attempts(current_setting('test.apply_open')::INT) = 9, 'retrying the same unknown ID counts once');
DO $$
BEGIN
    FOR n IN 2..10 LOOP
        PERFORM pg_temp.assert_true((SELECT decision = 'unknown' FROM reveal_application_result(current_setting('test.apply_open')::INT, lpad(to_hex(n), 8, '0'))), 'unknown under cap');
    END LOOP;
END;
$$;
SELECT pg_temp.assert_true(get_my_reveal_attempts(current_setting('test.apply_open')::INT) = 0, 'no attempts left');
SELECT pg_temp.assert_true((SELECT decision = 'unknown' FROM reveal_application_result(current_setting('test.apply_open')::INT, '00000003')), 'a counted ID can still be retried at the cap');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''12345678'')', current_setting('test.apply_open')), 'too many unknown anonymity ids');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''AAAAAAAA'')', current_setting('test.apply_open')), 'too many unknown anonymity ids');
SELECT pg_temp.as_user('su-applications-outsider@example.invalid');
SELECT pg_temp.assert_true((SELECT decision = 'accepted' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'AAAAAAAA')), 'own revealed ID unaffected by cap');
SELECT pg_temp.as_user('su-applications-admin@example.invalid');
SELECT pg_temp.assert_true((SELECT count(*) = 1 AND bool_and(attempts = 10 AND email = 'su-applications-guesser@example.invalid') FROM list_reveal_lockouts(current_setting('test.apply_open')::INT)), 'lockouts list the capped user');
SELECT reset_reveal_attempts(current_setting('test.apply_open')::INT, current_setting('test.guesser_id')::INT);
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM list_reveal_lockouts(current_setting('test.apply_open')::INT)), 'reset clears the lockout');
SELECT pg_temp.assert_true((SELECT details->>'user_id' = current_setting('test.guesser_id') FROM application_activity
    WHERE application_id = current_setting('test.apply_open')::INT AND action = 'reveal_attempts_reset'), 'reset logged');
SELECT pg_temp.as_user('su-applications-guesser@example.invalid');
SELECT pg_temp.assert_true((SELECT decision = 'rejected' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'BBBBBBBB')), 'reset user can reveal again');
SELECT pg_temp.as_user('su-applications-admin@example.invalid');
SELECT pg_temp.expect_error(format('UPDATE applications SET status = ''closed'' WHERE id = %s', current_setting('test.apply_open')), 'released results can only be archived');
UPDATE applications SET status = 'archived' WHERE id = current_setting('test.apply_open')::INT;
SELECT pg_temp.assert_true(EXISTS (SELECT 1 FROM get_application_people(current_setting('test.apply_open')::INT)), 'archived released people stay visible');
SELECT pg_temp.expect_error(format('UPDATE applications SET status = ''open'' WHERE id = %s', current_setting('test.apply_open')), 'released results can only be archived');
UPDATE applications SET status = 'archived' WHERE id = current_setting('test.apply_late')::INT;
SELECT pg_temp.expect_error(format('UPDATE applications SET status = ''open'' WHERE id = %s', current_setting('test.apply_late')), 'can only be unarchived to closed');
SELECT pg_temp.assert_true(EXISTS (SELECT 1 FROM applications_public WHERE id = current_setting('test.apply_late')::INT), 'organizers still see an archived unreleased application');
SELECT pg_temp.as_user('su-applications-outsider@example.invalid');
SELECT pg_temp.assert_true((SELECT decision = 'accepted' FROM reveal_application_result(current_setting('test.apply_open')::INT, 'AAAAAAAA')), 'archived results stay viewable');
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM applications_public WHERE id = current_setting('test.apply_late')::INT), 'archived unreleased application is hidden from students');
SELECT pg_temp.expect_error(format('SELECT * FROM reveal_application_result(%s, ''AAAAAAAA'')', current_setting('test.apply_late')), 'results not released');
SELECT pg_temp.as_user('su-applications-admin@example.invalid');
UPDATE applications SET status = 'closed' WHERE id = current_setting('test.apply_late')::INT;
DELETE FROM applications WHERE id = current_setting('test.apply_draft2')::INT;
SELECT pg_temp.assert_true(NOT EXISTS (SELECT id FROM applications_public WHERE id = current_setting('test.apply_draft2')::INT), 'draft deletion allowed');

RESET ROLE;
SELECT purge_application_records();
SELECT pg_temp.assert_true(EXISTS (SELECT 1 FROM application_reveal_failures WHERE application_id = current_setting('test.apply_open')::INT), 'recent unknown-ID tries kept');
UPDATE applications SET results_released_at = now() - interval '31 days' WHERE id = current_setting('test.apply_open')::INT;
SELECT purge_application_records();
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_reveal_failures WHERE application_id = current_setting('test.apply_open')::INT), 'unknown-ID tries purged 30 days after release');
-- Deleting a creator keeps their applications.
DELETE FROM users WHERE id = current_setting('test.outsider_id')::INT;
SELECT pg_temp.assert_true((SELECT created_by IS NULL FROM applications WHERE id = current_setting('test.apply_outsider')::INT), 'deleting a creator clears created_by');

-- Open applications close automatically at the deadline; cron runs without a JWT.
SELECT set_config('request.jwt.claims', '', TRUE);
UPDATE applications SET status = 'open', deadline = now() + interval '1 hour' WHERE id = current_setting('test.apply_late')::INT;
UPDATE applications SET deadline = now() - interval '1 minute' WHERE id = current_setting('test.apply_late')::INT;
SELECT pg_temp.assert_true(close_expired_applications() >= 1, 'expired applications closed');
SELECT pg_temp.assert_true((SELECT status = 'closed' FROM applications WHERE id = current_setting('test.apply_late')::INT), 'late application closed');
SELECT pg_temp.assert_true((SELECT status = 'open' FROM applications WHERE slug = 'su-test-future'), 'application without a passed deadline stays open');
SELECT pg_temp.assert_true(EXISTS (SELECT 1 FROM application_activity WHERE application_id = current_setting('test.apply_late')::INT
    AND action = 'status_changed' AND actor_id IS NULL AND details->>'to' = 'closed'), 'automatic close logged without an actor');
SELECT pg_temp.assert_true(EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'su-apply-close' AND schedule = '*/5 * * * *'
    AND command LIKE '%close_expired_applications%'), 'close job scheduled');
SELECT pg_temp.assert_true(EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'su-apply-purge' AND command LIKE '%purge_application_records%'), 'purge job scheduled');

SET LOCAL ROLE anon;
SELECT pg_temp.assert_true((SELECT count(*) = 1 FROM apply_settings), 'anonymous settings access');
SELECT pg_temp.expect_error('SELECT get_my_anonymity_file()', 'permission denied');
SELECT pg_temp.expect_error('SELECT id FROM applications', 'permission denied');
SELECT pg_temp.expect_error('SELECT id FROM applications_public', 'permission denied');
SELECT pg_temp.expect_error('SELECT id FROM application_activity', 'permission denied');
RESET ROLE;
DO $$
DECLARE
    f RECORD;
    t TEXT;
BEGIN
    FOR f IN SELECT oid, proname FROM pg_proc WHERE pronamespace = 'public'::regnamespace
        AND proname IN ('current_user_id', 'is_apply_admin', 'is_apply_admin_for', 'is_apply_owner', 'record_application_view',
            'get_my_application_events', 'get_application_broadcasts', 'get_application_broadcasts_many', 'reveal_application_result',
            'get_my_reveal_attempts', 'list_reveal_lockouts', 'reset_reveal_attempts', 'get_my_anonymity_file',
            'set_my_anonymity_file', 'replace_my_anonymity_file', 'get_my_anonymity_history', 'restore_my_anonymity_file',
            'import_application_ids', 'post_application_broadcast',
            'set_application_results', 'add_released_results', 'release_application_results', 'get_application_people',
            'get_application_viewer_emails', 'claim_application_email', 'get_application_submission_counts',
            'list_application_reviewers', 'add_application_reviewer', 'transfer_application_ownership', 'remove_application_reviewer') LOOP
        PERFORM pg_temp.assert_true(NOT has_function_privilege('anon', f.oid, 'EXECUTE'), 'anonymous RPC denied: ' || f.proname);
        PERFORM pg_temp.assert_true(has_function_privilege('authenticated', f.oid, 'EXECUTE'), 'authenticated RPC grant: ' || f.proname);
    END LOOP;
    FOR f IN SELECT oid, proname FROM pg_proc WHERE pronamespace = 'public'::regnamespace
        AND proname IN ('close_expired_applications', 'purge_application_records', 'log_application_activity',
            'log_application_changes', 'log_application_events', 'log_application_permission', 'set_application_creator',
            'read_application_viewers', 'guard_application_event_links', 'touch_application') LOOP
        PERFORM pg_temp.assert_true(NOT has_function_privilege('authenticated', f.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', f.oid, 'EXECUTE'), 'internal function not callable: ' || f.proname);
    END LOOP;
    FOREACH t IN ARRAY ARRAY['application_viewers', 'application_reveal_failures', 'application_status_checks',
        'application_reviewers', 'user_anonymity_history'] LOOP
        PERFORM pg_temp.assert_true(NOT has_table_privilege('authenticated', 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE')
            AND NOT has_table_privilege('anon', 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE'), 'no direct access: ' || t);
        PERFORM pg_temp.assert_true((SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass), 'RLS on: ' || t);
    END LOOP;
    PERFORM pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'application_viewers'), 'no viewer policies');
    PERFORM pg_temp.assert_true(NOT has_table_privilege('authenticated', 'public.application_activity', 'INSERT, UPDATE, DELETE'), 'no direct activity writes');
    PERFORM pg_temp.assert_true(NOT has_table_privilege('authenticated', 'public.application_events', 'UPDATE'), 'no event updates');
    PERFORM pg_temp.assert_true(NOT has_table_privilege('authenticated', 'public.application_results', 'INSERT, UPDATE, DELETE'), 'no direct result writes');
    PERFORM pg_temp.assert_true(NOT has_table_privilege('authenticated', 'public.user_anonymity', 'INSERT, UPDATE, DELETE'), 'anonymity file only through RPCs');
    PERFORM pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'log_application_email'), 'forgeable email log removed');
    FOREACH t IN ARRAY ARRAY['id', 'public_id', 'created_at', 'updated_at', 'results_released_at', 'results_saved_at', 'created_by', 'viewers_read_at'] LOOP
        PERFORM pg_temp.assert_true(NOT has_column_privilege('authenticated', 'public.applications', t, 'INSERT')
            AND NOT has_column_privilege('authenticated', 'public.applications', t, 'UPDATE'), 'server-set column: ' || t);
    END LOOP;
    PERFORM pg_temp.assert_true(has_column_privilege('authenticated', 'public.applications', 'form_id_param', 'INSERT, UPDATE'), 'prefill field writable');
    PERFORM pg_temp.assert_true(NOT has_column_privilege('authenticated', 'public.application_events', 'created_at', 'INSERT'), 'event time is server-set');
    PERFORM pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_viewers WHERE application_id = current_setting('test.apply_full')::INT), 'full application records no viewers');
    PERFORM pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM application_reveals WHERE purpose <> 'result'), 'only result reveals exist');
END;
$$;
ROLLBACK;
