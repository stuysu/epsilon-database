-- Error messages say "club" instead of "Activity" or "organization", matching
-- the site. Only message text changes; each function is redefined from its
-- current body. Safe to re-run.

BEGIN;

DO $$
DECLARE
    fn oid;
    def text;
BEGIN
    FOR fn IN
        SELECT p.oid FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname IN (
            'set_organization_late_after', 'reorder_memberships',
            'set_membership_role_name', 'set_organization_joinable',
            'reorder_organization_socials', 'guard_membership_role',
            'force_reserve', 'resubmit_organization',
            'create_organization_invites', 'add_organization_advisor',
            'invite_room_share', 'respond_room_share'
        )
    LOOP
        def := pg_get_functiondef(fn);
        def := replace(def, '''Only organization admins ', '''Only club admins ');
        def := replace(def, 'whether the organization is joinable.', 'whether the club is joinable.');
        def := replace(def, '''Only the Activity''''s creator', '''Only the club''''s creator');
        def := replace(def, '''Organization not found.''', '''Club not found.''');
        def := replace(def, '''This organization isn''''t approved.''', '''This club isn''''t approved.''');
        def := replace(def, '''Only this Activity''''s leaders', '''Only this club''''s leaders');
        def := replace(def, '''This Activity can''''t invite', '''This club can''''t invite');
        def := replace(def, '''Only approved Activities can', '''Only approved clubs can');
        EXECUTE def;
    END LOOP;
END $$;

COMMIT;
