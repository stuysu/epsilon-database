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

CREATE FUNCTION pg_temp.upload(path TEXT)
RETURNS VOID LANGUAGE sql AS $$
    INSERT INTO storage.objects (bucket_id, name) VALUES ('public-files', path);
$$;
GRANT EXECUTE ON FUNCTION pg_temp.expect_error(TEXT, TEXT), pg_temp.as_user(TEXT),
    pg_temp.upload(TEXT) TO authenticated;

INSERT INTO users (first_name, last_name, email) VALUES
    ('Img', 'Leader', 'img-leader@example.invalid'),
    ('Img', 'Member', 'img-member@example.invalid'),
    ('Img', 'Staff', 'img-staff@example.invalid');
INSERT INTO organizations (name, url, state) VALUES
    ('Image Test Club', 'image-test-club', 'UNLOCKED'),
    ('Image Pending Club', 'image-pending-club', 'PENDING');
INSERT INTO memberships (organization_id, user_id, role, active)
SELECT o.id, u.id, r::org_role, TRUE
FROM (VALUES ('image-test-club', 'img-leader@example.invalid', 'ADMIN'),
             ('image-pending-club', 'img-leader@example.invalid', 'ADMIN'),
             ('image-test-club', 'img-member@example.invalid', 'MEMBER')) AS v(club, email, r)
JOIN organizations o ON o.url = v.club
JOIN users u ON u.email = v.email;
INSERT INTO permissions (user_id, permission)
SELECT id, 'CLUBS' FROM users WHERE email = 'img-staff@example.invalid';
SELECT set_config('test.club', (SELECT id::TEXT FROM organizations WHERE url = 'image-test-club'), TRUE);
SELECT set_config('test.pending', (SELECT id::TEXT FROM organizations WHERE url = 'image-pending-club'), TRUE);

SET ROLE authenticated;

-- a club leader uploads into their own club's folder only
SELECT pg_temp.as_user('img-leader@example.invalid');
SELECT pg_temp.upload(format('post-images/%s/a.png', current_setting('test.club')));
SELECT pg_temp.expect_error(format('SELECT pg_temp.upload(''post-images/%s/b.png'')',
    current_setting('test.pending')), 'row-level security');
SELECT pg_temp.expect_error('SELECT pg_temp.upload(''post-images/999999/c.png'')', 'row-level security');
SELECT pg_temp.expect_error(format('SELECT pg_temp.upload(''post-images/%s/deep/d.png'')',
    current_setting('test.club')), 'row-level security');
SELECT pg_temp.expect_error('SELECT pg_temp.upload(''announcement-images/e.png'')', 'row-level security');

-- members who can't post can't upload
SELECT pg_temp.as_user('img-member@example.invalid');
SELECT pg_temp.expect_error(format('SELECT pg_temp.upload(''post-images/%s/f.png'')',
    current_setting('test.club')), 'row-level security');

-- announcement staff
SELECT pg_temp.as_user('img-staff@example.invalid');
SELECT pg_temp.upload('announcement-images/g.png');
SELECT pg_temp.expect_error('SELECT pg_temp.upload(''announcement-images/x/h.png'')', 'row-level security');

RESET ROLE;
ROLLBACK;
