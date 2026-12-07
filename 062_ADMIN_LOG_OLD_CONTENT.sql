-- Keep the whole announcement in the admin log, and the text from before an edit.
-- Pinning is logged as pin/unpin, not as an edit.

BEGIN;

ALTER TABLE public.admin_actions ADD COLUMN IF NOT EXISTS old_content text;

CREATE OR REPLACE FUNCTION public.log_admin_table_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    actor integer := public.current_user_id();
    added integer;
BEGIN
    IF actor IS NULL OR NOT public.caller_is_site_admin() THEN
        RETURN NULL;
    END IF;

    IF TG_TABLE_NAME = 'users' THEN
        SELECT count(*) INTO added FROM new_users;
        IF added = 1 THEN
            INSERT INTO admin_actions (actor_id, action, target_type, target_id, details)
            SELECT actor, 'add_user', 'user', n.id,
                   jsonb_build_object('name', trim(n.first_name || ' ' || n.last_name), 'is_faculty', n.is_faculty)
            FROM new_users n;
        ELSIF added > 1 THEN
            INSERT INTO admin_actions (actor_id, action, details)
            VALUES (actor, 'add_users', jsonb_build_object('count', added));
        END IF;
    ELSIF TG_TABLE_NAME = 'strikes' THEN
        IF EXISTS (SELECT 1 FROM organizations WHERE id = OLD.organization_id) THEN
            INSERT INTO admin_actions (actor_id, action, target_type, target_id, details)
            SELECT actor, 'delete_strike', 'organization', OLD.organization_id,
                   jsonb_build_object('organization', o.name, 'reason', OLD.reason)
            FROM organizations o WHERE o.id = OLD.organization_id;
        END IF;
    ELSIF TG_TABLE_NAME = 'room_blocks' THEN
        IF EXISTS (SELECT 1 FROM rooms WHERE id = OLD.room_id) THEN
            INSERT INTO admin_actions (actor_id, action, target_type, target_id, details)
            SELECT actor, 'unblock_room', 'room', OLD.room_id,
                   jsonb_build_object('room', r.name, 'date', OLD.blocked_on)
            FROM rooms r WHERE r.id = OLD.room_id;
        END IF;
    ELSIF TG_TABLE_NAME = 'room_grants' THEN
        IF TG_OP = 'INSERT' THEN
            INSERT INTO admin_actions (actor_id, action, target_type, target_id, details)
            SELECT actor, 'grant_room', 'room', NEW.room_id,
                   jsonb_build_object('room', r.name, 'organization', o.name)
            FROM rooms r, organizations o
            WHERE r.id = NEW.room_id AND o.id = NEW.organization_id;
        ELSE
            INSERT INTO admin_actions (actor_id, action, target_type, target_id, details)
            SELECT actor, 'remove_room_grant', 'room', OLD.room_id,
                   jsonb_build_object('room', r.name, 'organization', o.name)
            FROM rooms r, organizations o
            WHERE r.id = OLD.room_id AND o.id = OLD.organization_id;
        END IF;
    ELSIF TG_TABLE_NAME = 'rooms' THEN
        INSERT INTO admin_actions (actor_id, action, target_type, target_id, details)
        VALUES (actor, 'create_room', 'room', NEW.id, jsonb_build_object('room', NEW.name));
    ELSIF TG_TABLE_NAME = 'announcements' THEN
        IF TG_OP = 'UPDATE' AND OLD.content IS NOT DISTINCT FROM NEW.content
            AND OLD.ends_at IS NOT DISTINCT FROM NEW.ends_at THEN
            -- only the pin changed, so it isn't an edit
            IF OLD.pinned IS DISTINCT FROM NEW.pinned THEN
                INSERT INTO admin_actions (actor_id, action, details)
                VALUES (
                    actor,
                    CASE WHEN NEW.pinned THEN 'pin_announcement' ELSE 'unpin_announcement' END,
                    jsonb_build_object('title', coalesce(NEW.content, ''))
                );
            END IF;
        ELSE
            INSERT INTO admin_actions (actor_id, action, details, old_content)
            VALUES (
                actor,
                CASE TG_OP
                    WHEN 'INSERT' THEN 'post_announcement'
                    WHEN 'UPDATE' THEN 'edit_announcement'
                    ELSE 'delete_announcement'
                END,
                jsonb_build_object('title', coalesce(
                    CASE WHEN TG_OP = 'DELETE' THEN OLD.content ELSE NEW.content END, '')),
                CASE WHEN TG_OP = 'UPDATE' AND OLD.content IS DISTINCT FROM NEW.content
                    THEN OLD.content END
            );
        END IF;
    END IF;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.log_admin_table_change() FROM PUBLIC, anon, authenticated;

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('062', '062_ADMIN_LOG_OLD_CONTENT.sql', current_user)
ON CONFLICT (version) DO NOTHING;

NOTIFY pgrst, 'reload schema';

COMMIT;
