-- Run as the schema owner against a disposable/local database after migration 067 (067_SU_APPLICATIONS.sql).
-- Everything is rolled back; failures abort the transaction.
BEGIN;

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

CREATE FUNCTION pg_temp.check(ok BOOLEAN, what TEXT)
RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF NOT ok THEN RAISE EXCEPTION 'FAIL: %', what; END IF;
END;
$$;
GRANT EXECUTE ON FUNCTION pg_temp.expect_error(TEXT, TEXT), pg_temp.as_user(TEXT),
    pg_temp.check(BOOLEAN, TEXT) TO authenticated;

INSERT INTO users (first_name, last_name, email) VALUES
    ('Log', 'Staff', 'log-staff@example.invalid'),
    ('Log', 'Admin', 'log-admin@example.invalid'),
    ('Log', 'Student', 'log-student@example.invalid');
INSERT INTO permissions (user_id, permission)
SELECT id, p::site_perms FROM users
JOIN (VALUES ('log-staff@example.invalid', 'CLUBS'), ('log-admin@example.invalid', 'ADMIN')) AS v(email, p)
USING (email);
INSERT INTO admin_actions (actor_id, action)
SELECT id, a FROM users, unnest(ARRAY['issue_strike', 'add_user']) AS a
WHERE email = 'log-admin@example.invalid';

SET ROLE authenticated;

-- club staff see club actions only, and only the club filters
SELECT pg_temp.as_user('log-staff@example.invalid');
SELECT pg_temp.check((SELECT count(*) FROM admin_actions WHERE action = 'issue_strike') > 0, 'staff see strikes');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM admin_actions WHERE NOT public.is_club_action(action)), 'staff see only club actions');
SELECT pg_temp.check(admin_action_filters('clubs') ? 'actors', 'staff get club filters');
SELECT pg_temp.expect_error('SELECT admin_action_filters()', 'can''t see this log');
SELECT pg_temp.check(public.su_analytics(4) IS NOT NULL, 'staff see analytics');

-- site admins see everything
SELECT pg_temp.as_user('log-admin@example.invalid');
SELECT pg_temp.check(EXISTS (SELECT 1 FROM admin_actions WHERE action = 'add_user'), 'admins see site actions');
SELECT pg_temp.check(EXISTS (SELECT 1 FROM admin_actions WHERE action = 'issue_strike'), 'admins see club actions');
SELECT pg_temp.check(admin_action_filters('site') ? 'actors', 'admins get site filters');
SELECT pg_temp.expect_error('SELECT admin_action_filters(''other'')', 'Unknown log');

-- everyone else sees nothing
SELECT pg_temp.as_user('log-student@example.invalid');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM admin_actions), 'students see nothing');
SELECT pg_temp.expect_error('SELECT admin_action_filters(''clubs'')', 'can''t see this log');
SELECT pg_temp.expect_error('SELECT public.su_analytics()', 'Only club staff');

RESET ROLE;
ROLLBACK;
