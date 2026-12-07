-- Club posts are archived instead of deleted, since clubs must keep them.
-- Archived posts are hidden from members; club leaders and site admins still
-- see them. Only site admins can delete a post. Safe to re-run.

BEGIN;

ALTER TABLE public.posts ADD COLUMN IF NOT EXISTS archived_at TIMESTAMPTZ;

-- archiving isn't an edit, so it doesn't mark the post "Edited"
DROP TRIGGER IF EXISTS handle_updated_at ON public.posts;
CREATE TRIGGER handle_updated_at
BEFORE UPDATE ON public.posts
FOR EACH ROW
WHEN (
    OLD.title IS DISTINCT FROM NEW.title
    OR OLD.description IS DISTINCT FROM NEW.description
)
EXECUTE PROCEDURE extensions.moddatetime(updated_at);

DROP POLICY IF EXISTS "Enable read access to club members" ON public.posts;
CREATE POLICY "Enable read access to club members"
ON public.posts
FOR SELECT
TO authenticated
USING (
    (archived_at IS NULL AND organization_id IN (SELECT public.caller_organizations()))
    OR organization_id IN (SELECT public.caller_organizations('{ADMIN,CREATOR,ADVISOR}'))
    OR (SELECT public.caller_is_site_admin())
);

DROP POLICY IF EXISTS "Enable delete access to organization admins" ON public.posts;
DROP POLICY IF EXISTS "Enable delete access to site admins" ON public.posts;
CREATE POLICY "Enable delete access to site admins"
ON public.posts
FOR DELETE
TO authenticated
USING ((SELECT public.caller_is_site_admin()));

INSERT INTO public.schema_migrations (version, name, applied_by)
VALUES ('063', '063_ARCHIVE_POSTS.sql', current_user)
ON CONFLICT (version) DO NOTHING;

NOTIFY pgrst, 'reload schema';

COMMIT;
