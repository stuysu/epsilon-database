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
    pg_temp.as_user(TEXT) TO authenticated;

INSERT INTO users (first_name, last_name, email) VALUES
    ('Perm', 'Admin', 'perm-admin@example.invalid'),
    ('Perm', 'Clubs', 'perm-clubs@example.invalid'),
    ('Perm', 'Opps', 'perm-opps@example.invalid'),
    ('Perm', 'Student', 'perm-student@example.invalid');
INSERT INTO permissions (user_id, permission)
SELECT id, p::site_perms FROM users, (VALUES
    ('perm-admin@example.invalid', 'ADMIN'),
    ('perm-clubs@example.invalid', 'CLUBS'),
    ('perm-opps@example.invalid', 'OPPORTUNITIES')) v(e, p)
WHERE email = v.e;
SELECT set_config('test.student_id', (SELECT id::TEXT FROM users WHERE email = 'perm-student@example.invalid'), TRUE);

SET ROLE authenticated;

-- CLUBS: rooms and clubs, not opportunities, users or permissions
SELECT pg_temp.as_user('perm-clubs@example.invalid');
SELECT pg_temp.assert_true(caller_has_site_perm('CLUBS'), 'CLUBS passes the CLUBS check');
SELECT pg_temp.assert_true(NOT caller_has_site_perm('OPPORTUNITIES'), 'CLUBS fails the OPPORTUNITIES check');
INSERT INTO rooms (name) VALUES ('Perm test room');
SELECT pg_temp.expect_error($$INSERT INTO opportunity_categories (name) VALUES ('nope')$$, 'row-level security');
SELECT pg_temp.expect_error(
    format('INSERT INTO permissions (user_id, permission) VALUES (%s, ''CLUBS'')', current_setting('test.student_id')),
    'row-level security');
-- club staff read only the club half of the log
SELECT pg_temp.assert_true(NOT EXISTS (SELECT 1 FROM admin_actions WHERE NOT public.is_club_action(action)), 'CLUBS cannot read site entries in the admin log');

-- OPPORTUNITIES: opportunities only
SELECT pg_temp.as_user('perm-opps@example.invalid');
INSERT INTO opportunity_categories (name) VALUES ('Perm test category');
SELECT pg_temp.expect_error($$INSERT INTO rooms (name) VALUES ('nope')$$, 'row-level security');

-- no permission: neither
SELECT pg_temp.as_user('perm-student@example.invalid');
SELECT pg_temp.assert_true(NOT caller_has_site_perm('CLUBS'), 'a student fails the CLUBS check');
SELECT pg_temp.expect_error($$INSERT INTO rooms (name) VALUES ('nope')$$, 'row-level security');
SELECT pg_temp.expect_error($$INSERT INTO opportunity_categories (name) VALUES ('nope')$$, 'row-level security');

-- ADMIN: passes every check and manages permissions, which are logged
SELECT pg_temp.as_user('perm-admin@example.invalid');
SELECT pg_temp.assert_true(caller_has_site_perm('CLUBS') AND caller_has_site_perm('OPPORTUNITIES'),
    'ADMIN passes every check');
INSERT INTO permissions (user_id, permission) VALUES (current_setting('test.student_id')::INT, 'CLUBS');
DELETE FROM permissions WHERE user_id = current_setting('test.student_id')::INT;
SELECT pg_temp.assert_true(
    (SELECT array_agg(action ORDER BY id) FROM admin_actions
     WHERE target_id = current_setting('test.student_id')::INT)
    = ARRAY['grant_permission', 'remove_permission'],
    'granting and removing are logged');

RESET ROLE;

-- the last admin can't be removed
DELETE FROM permissions WHERE permission = 'ADMIN'
    AND user_id <> (SELECT id FROM users WHERE email = 'perm-admin@example.invalid');
SELECT pg_temp.expect_error($$DELETE FROM permissions WHERE permission = 'ADMIN'$$, 'at least one admin');

ROLLBACK;
