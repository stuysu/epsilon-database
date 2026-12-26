# Epsilon Database

SQL queries used to set up the database (e.g. creation of tables, modifications
to the database schema, RLS, and database functions) must be saved here to
ensure that new developers can set up a complete instance of the Epsilon backend
from a fresh Supabase install.

This repository was created after the `CREATE_MEMBERSHIP_TABLE` SQL Query was
deleted because someone thought it was a table.

# Justification

- We can run sql files in Supabase's SQL editor (and self hosted Supabase
  doesn't save them)

- The alternative is to connect to Supabase's postgres database through Prisma
  and use a different notation to manage our database.

- This solution is simpler, for once the queries are recorded, they can be run
  once without any further issues.

- In the future, the database may be managed through javascript ORM

# Create buckets

- public-files (make it public)
- apply (make it public; writes are restricted to ADMIN/APPLICATIONS by migration 067)
- file size limit of 5MB

# Configuring the Database

Run the _**numbered**_ `.sql` files in order, as `supabase_admin` (the Studio
SQL editor runs as `postgres` and can't alter most tables). Some numbers are
skipped on purpose; see [CONTRIBUTING.md](CONTRIBUTING.md).

- Fresh local database: `DB_CONTAINER=<container> scripts/replay-migrations.sh`
  applies every file, then `POPULATE_DATABASE.sql` (fake users and a test club).
- One new file: `scripts/apply-migration.sh [--dry-run] NNN_NAME.sql`. It runs
  the file in a transaction and records it in `public.schema_migrations`.
- Start over locally:
  `psql -U supabase_admin -v drop_everything=yes -f DROP_ALL_TABLES.sql`
  (supabase_admin owns what the migrations create). It drops all of it and
  refuses to run without that flag. Never run it on production.

Production changes go database → functions → site. See CONTRIBUTING.md for
the full process.

# Environment Variables

## Supabase Dashboard Credentials

- DASHBOARD_USERNAME
- DASHBOARD_PASSWORD

## Secrets

Use the tools on the
[Supabase self-hosting guide](https://supabase.com/docs/guides/self-hosting/docker#generate-api-keys)
to generate these

- JWT_SECRET
- ANON_KEY - Used for unauthenticated access to the Epsilon database
- SERVICE_ROLE_KEY

## Google sign ins

Refer to https://github.com/orgs/supabase/discussions/4885.

- set google auth settings to allow sign in with google
- ENABLE_GOOGLE_SIGNUP=true
- GOOGLE_CLIENT_ID=
- GOOGLE_CLIENT_SECRET=
- AUTH_REDIRECT=<domain>/auth/v1/callback (replace
  GOTRUE_EXTERNAL_GOOGLE_REDIRECT_URI with ${AUTH_REDIRECT} in compose file, and
  add any valid redirects to google console)

## Sending Emails (add these to .env file as well as supabase edge function environment in the docker compose file)

- NODEMAILER_EMAIL
- NODEMAILER_FROM
- NODEMAILER_PASSWORD
- NODEMAILER_HOST
- NODEMAILER_PORT
- NODEMAILER_SECURE

## Changing database password

The Postgres password cannot be changed via `.env` after initialization. Use
`./change_password.sh` instead.

## Site permissions (067)

Site admins grant these on the site's Permissions page (`/admin/permissions`).
`ADMIN` passes every check and is the only one that can grant.

| Permission      | Covers                                                          |
| --------------- | --------------------------------------------------------------- |
| `ADMIN`         | everything, plus users, settings and the full admin log         |
| `CLUBS`         | clubs, charters, strikes, club messages, announcements, rooms, the club activity log and analytics |
| `OPPORTUNITIES` | opportunities and bulletin imports                              |
| `APPLICATIONS`  | SU Applications                                                 |
| `VALENTINES`    | Valentines                                                      |

Checks use `caller_has_site_perm('CLUBS')`. Grants and removals go to the admin
log, and the last `ADMIN` can't be removed. Test with
`tests/067_site_permissions_test.sql`.

## SU Applications (067)

`067_SU_APPLICATIONS.sql` holds SU Applications plus the site changes that
ship with it: site permissions, application colors, Anonymity ID links and
personal emails, post and announcement images, and the club admin log and
analytics. Tests are `tests/067_*_test.sql`.

Run the three `ALTER TYPE` statements at the top of `067_SU_APPLICATIONS.sql` on
their own and commit them before executing the rest of the file. The remaining statements
run in one transaction. Create the public `apply` Storage bucket separately.

Run `psql -v ON_ERROR_STOP=1 -f tests/067_applications_test.sql` against a local
or disposable database after applying the migration, as the schema/type owner.
On `localsb`, use this psql command for both migration and test scripts:

```bash
docker exec -i supabase_db_localsb psql -X -U supabase_admin -d postgres -v ON_ERROR_STOP=1 < tests/067_applications_test.sql
```

`site_perms` is owned by `supabase_admin`, so `-U postgres` cannot alter it.
The tests impersonate authenticated users and roll back all fixtures. Never run
these tests against production.

Student queries use `applications_public` and enumerate allowed columns; the
base `applications` table has admin-only RLS. The filtered, security-barrier view
omits decision messages and hides drafts from students. Admins can read/write
messages on the base table; student message reads use the release-gated RPC.
The view returns `form_url` and `form_id_param` (the Google Forms prefill field,
`entry.<digits>`, at most 100 characters) only to that application's admins or
while it is open (status `open`, after `opens_at`, before `deadline`). Slugs
`admin`, `setup` and `disclosures` are reserved.

### Who can manage what

- `is_apply_admin()` is true for ADMIN or APPLICATIONS holders. It allows
  creating applications and writing to the `apply` bucket.
- `is_apply_admin_for(id)` is true for site ADMIN, or for an APPLICATIONS holder
  who created the application (`created_by`, set from the caller on insert) or
  is one of its reviewers. Every per-application policy and RPC uses it, so the
  admin list (`applications` base table) shows only manageable applications.
- `is_apply_owner(id)` is true for site ADMIN or the creator while they hold
  APPLICATIONS. Owners manage reviewers with `list_application_reviewers`,
  `add_application_reviewer(id, email)` and `remove_application_reviewer(id,
  user_id)`, and hand the application over with
  `transfer_application_ownership(id, email)` (the old owner stays on as a
  reviewer). A reviewer or new owner must already hold APPLICATIONS. Migrated
  applications have no creator, so only site ADMIN manages them until reviewers
  are added. Deleting a user clears `created_by` on their applications.
- While an application is open, only the owner can change `form_url` or
  `form_id_param`.
- Recruiting settings (`apply_settings`) and granting or revoking APPLICATIONS
  (the `permissions` table) are site ADMIN only.

Admins write only the listed `applications` columns; `id`, `public_id`,
timestamps, `results_released_at`, `results_saved_at`, `viewers_read_at` and
`created_by` are server-set. `updated_at` changes only when content does, so
editors save with `.eq("updated_at", loaded)` to avoid overwriting each other.
`deadline` must be after `opens_at`. `form_url` must be a Google Forms link
(`docs.google.com/forms/` or `forms.gle/`), and a `forms.gle` link can't be
combined with `form_id_param` because short links drop prefill. Events can be
read, inserted (without `created_at`) and deleted, never updated; one
`submitted` event per ID. Results are written only through
`set_application_results(id, accepted, rejected, expected_saved_at)`, which
refuses with `results were changed by someone else` unless `expected_saved_at`
is the `results_saved_at` the caller loaded.

### Anonymity

- Status checks (`get_my_application_events`) record nothing about the ID or
  the application. A per-account counter in `application_status_checks` (no
  API access) allows 100 calls per clock hour across all applications, then
  raises `too many status checks, try again later`.
  `get_application_broadcasts(id)` and `get_application_broadcasts_many(ids)`
  return the ID-free events of non-draft applications and store nothing.
- Only result reveals are stored. `get_application_people` returns nothing
  until results are released (or archived after release), then each person's
  name and decision, sorted by name. It leaves out the Anonymity ID, the reveal
  time and whether another account used the same ID, since each of these could
  match a name to that person's form answers. `application_reveals` has no API
  access. Organizers can't reveal results for applications they manage (else
  they could reveal a chosen ID and watch who else does).
- Events sent to specific IDs can't contain links (`http`, `mailto:`, `www.` or
  a Markdown link): a link made for one ID could show who opened it. Broadcasts
  can.
- `reveal_application_result` returns `unknown` for an ID with no result without
  recording a reveal. Distinct unknown IDs are stored in
  `application_reveal_failures` (no API access, purged 30 days after release);
  retrying one costs nothing. After 10, new IDs fail with `too many unknown
  anonymity ids`.
  `get_my_reveal_attempts(id)` returns what is left. After release, admins see
  locked-out users with `list_reveal_lockouts(id)` and clear them with
  `reset_reveal_attempts(id, user_id)`.
- `application_viewers` has no grants or policies, so nobody can read it
  through the API in insertion order (anyone with database access still can).
  Views are recorded only while the form is open. `get_application_viewer_emails`
  (active users, sorted by email) refuses drafts, open applications and lists
  under 5 viewers, and sets `viewers_read_at`. Only the first read is logged.
- Archived applications whose results were never released are hidden from
  students.

### Status and deadlines

- Opening (from draft or closed) needs a deadline that is empty or in
  the future, else `the deadline has already passed`. Extending or shortening
  the deadline while open is allowed.
- Reopening a closed application also needs `viewers_read_at` to be empty,
  else `this application can’t reopen because viewer emails were read`, since a
  second window would show which viewers are new.
- pg_cron runs `su-apply-close` every 5 minutes (`close_expired_applications()`
  closes open applications past their deadline) and `su-apply-purge` hourly
  (`purge_application_records()` drops old counters and unknown-ID tries 30
  days after release). Both functions are internal. 067 creates its types and
  tables, so it can't be rerun; `scripts/apply-migration.sh` records it.
- Apply `069_APPLICATION_REVIEW.sql` before the updated functions and site.
  It changes the release RPC to require the displayed `results_saved_at` and
  `updated_at`, and returns a boolean from `record_application_view`.
- `071_APPLICATION_EMAIL_WORKER.sql` needs pg_net. Every minute pg_cron runs
  `su-apply-email`, which calls `apply-notify` if emails are waiting, using the
  URL and secret in `private.application_email_worker` (change `url` there if the
  gateway isn't `http://kong:8000`). Failed emails retry after 30 minutes;
  anything unsent for 3 days is dropped. Replies are in `net._http_response`.
- `release_application_results` needs a closed application with results, a
  decision for every submitted ID and a message for each decision used, else
  `application must be closed`, `enter results before releasing`, `N submitted
  IDs have no decision`, or `write the acceptance/rejection message first`.
  After release, owners can only add decisions for IDs that have none, with
  `add_released_results(id, accepted, rejected)`.
- Archiving hides a listing from the student homepage and search. Direct links
  to released results still work. Drafts cannot be archived.
- Apply `068_UNARCHIVE_APPLICATIONS.sql` after 067 before deploying the updated
  admin controls. Unarchiving restores `results_released` if results were
  published or `closed` otherwise. It never reopens submissions.
- Guard triggers also block `public_id` changes, returning to `draft`, anonymity
  changes after draft (or once viewers, events or reveals exist), clearing
  `results_released_at`, and moving published applications outside
  `results_released` and `archived`. For API roles, only `release_application_results` can release,
  and decision messages cannot change after release. Owner-run migrations are
  not restricted by the release guard.

### Anonymity file

`set_my_anonymity_file(file_id)` only inserts; a different stored file raises
`anonymity file already set`. `replace_my_anonymity_file(old, new)` swaps only
if the stored file is still `old` (else `anonymity file changed on another
device`) and keeps `old` in `user_anonymity_history`. Each new file is a new set
of IDs, so at most 5 replacements are allowed in 30 days.
`get_my_anonymity_history()` lists replaced files and
`restore_my_anonymity_file(file_id)` swaps one back in, moving the current file
to history; it accepts only the caller's own history (else `anonymity file not
in your history`). File IDs must match `^[A-Za-z0-9_-]{1,200}$`. Users cannot
write either table directly.

### Activity log

`application_activity` records creation, status and date changes, other detail
changes (`details_changed`: old and new values for short fields such as the
form link, field names only for long text), result saves (counts), releases,
decisions added after release, reviewer and owner changes, events posted or
deleted (counts per kind), reveal resets, the first viewer email read (count),
viewer emails sent, and APPLICATIONS grants and revokes (with no application).
`apply-email-viewers` sends only after `claim_application_email(id, subject,
body_sha256, dry_run)` logs the send with a count it computes itself; it refuses
a real send within 10 minutes of the last one or with the same subject and body. It never stores anonymity IDs. Rows are readable
by `is_apply_admin_for(application_id)`, or by site ADMIN when the application
is empty; nobody writes it directly. `actor_id` is empty for pg_cron.

### Other RPCs

`import_application_ids` returns `{inserted, event_ids, invalid,
duplicates_in_input, already_imported}`. `event_ids` are the new rows, so an undo
deletes exactly those. Re-importing `submitted` IDs is idempotent: IDs that already
have a `submitted` event for the application are skipped and counted in
`already_imported`. Other event kinds are inserted every time.

In the `apply` bucket, `heroes/` (the recruiting banner) is site ADMIN only, and
APPLICATIONS holders can replace or delete only files they uploaded.
`get_application_submission_counts()` returns `(application_id, submitted)`
for the applications the caller manages.

### Apply storage setup

Create the public bucket separately. Migration 067 contains the four `apply`
policies (public SELECT; application-admin INSERT, UPDATE and DELETE).
This bucket statement is provided for a human-run production setup; automated
verification creates it on `localsb` only:

```sql
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('apply', 'apply', TRUE, 5242880, ARRAY['image/png', 'image/jpeg', 'image/webp'])
ON CONFLICT (id) DO NOTHING;
```

Migration 067 installs the policy block below. After the helper function exists,
this idempotent block can also be run by the database owner to ensure the four
policies exist. Automated work runs it on `localsb` only, never production.

```sql
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'Enable public read access to application files') THEN
        CREATE POLICY "Enable public read access to application files"
        ON storage.objects FOR SELECT TO anon, authenticated USING (bucket_id = 'apply');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'Allow application admins to upload files') THEN
        CREATE POLICY "Allow application admins to upload files"
        ON storage.objects FOR INSERT TO authenticated
        WITH CHECK (bucket_id = 'apply' AND public.is_apply_admin());
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'Allow application admins to update files') THEN
        CREATE POLICY "Allow application admins to update files"
        ON storage.objects FOR UPDATE TO authenticated
        USING (bucket_id = 'apply' AND public.is_apply_admin())
        WITH CHECK (bucket_id = 'apply' AND public.is_apply_admin());
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'Allow application admins to delete files') THEN
        CREATE POLICY "Allow application admins to delete files"
        ON storage.objects FOR DELETE TO authenticated
        USING (bucket_id = 'apply' AND public.is_apply_admin());
    END IF;
END;
$$;
```

### Old-app compatibility

Organizer captions and the admin organizer field/filter are implemented.
`APPLICATIONS` is scoped per application (creator and reviewers). The offline
Drive file-ID import is documented below.

The old app and its live application stay untouched; cutover is out of scope.

## Offline Drive file-ID import

The owner supplies a local JSON export containing only records in this shape:

```json
[{ "email": "student@example.invalid", "googleDriveAnonymityFileId": "drive_file_id" }]
```

Generate a private SQL artifact outside every repository:

```bash
node scripts/import_anonymity_file_ids.mjs /private/path/drive-file-ids.json /private/path/drive-file-ids-import.sql
node --test scripts/import_anonymity_file_ids.test.mjs
```

The generator imports only Node filesystem/path/URL modules. It has no database
client, network call, subprocess or credential argument. It reads only `email`
and `googleDriveAnonymityFileId`; secrets and unrelated old-app fields are never
copied. It validates rows without echoing their values, requires Drive file IDs
to match `^[A-Za-z0-9_-]{1,200}$`, rejects emails with control characters, sets
`standard_conforming_strings` and quotes SQL literals with doubled single quotes, refuses to overwrite either the input or an existing output, and writes
mode 0600. Keep real exports and generated SQL out of git and chat logs.

Each statement uses `INSERT ... SELECT` from `users` with
`lower(u.email) = lower(exported_email)` and `ON CONFLICT (user_id) DO NOTHING`.
Unknown users are skipped; existing mappings are never replaced. Duplicate
emails therefore preserve the first mapping inserted. When a user already set
up a different file on Epsilon, the old file ID goes to
`user_anonymity_history` first, so they can restore it from the Apply setup. The output has one
transaction and can be rerun safely. It neither creates users nor touches
application history, events, results or permissions. File IDs retain their exact
case/content; opaque old secrets stay on Google Drive and are not part of this
import.

The checked-in three-row fixture uses a mixed-case email, an existing mapping,
and a missing Epsilon user. Offline tests verify generated SQL and safe output;
a separate disposable local Postgres check ran the generated file twice and
confirmed one new case-insensitive match, preservation of the existing mapping,
and no user or mapping for the missing email. The generator itself never
connected to that database.

## Production setup order (owner-run; not executed by this task)

Do not rerun the repository's old CREATE migrations against an existing database.
Review all three feature branches and backups first. Keep the old applications
site running; moving its traffic or active applications is a separate cutover.

1. **Prepare and rotate credentials.** Back up the live database and relevant
   storage. Rotate the previously exposed private credential through its owning
   provider, update its server configuration and verify access. No secret value
   belongs in frontend env, generated import SQL, commits or this README. Verify
   there is still no organization using URL `apply` before routing the new UI.
2. **Apply migration 067.** Use the schema/type owner's SQL connection.
   Run only the three `ALTER TYPE site_perms ADD VALUE IF NOT EXISTS ...;`
   statements at the top first and commit them. Then run the remainder of
   `067_SU_APPLICATIONS.sql`, from `BEGIN` through `COMMIT`. It creates the
   tables, admin-only base-table RLS, safe `applications_public` view, RPCs,
   triggers and storage policies. Do not wrap the enum addition and its first use
   in one transaction. Do not drop/reapply 067 after real data exists.
3. **Create the public `apply` bucket.** Run the bucket SQL under “Apply storage
   setup” above and verify the four documented policies. Public reads are
   intentional; writes require ADMIN/APPLICATIONS. Never temporarily open writes
   to all authenticated users. This task created the bucket on localsb only.
4. **Grant APPLICATIONS to approved organizers.** Existing ADMIN users already
   qualify. For each owner-approved existing Epsilon user, run the SQL below with
   the real approved email substituted. Check `RETURNING`; no matching user means
   nothing is granted. APPLICATIONS holders manage only applications they
   create or review; migrated ones need site ADMIN or added reviewers. Old
   MongoDB admin privileges are not automatically migrated.
5. **Deploy the function in dry-run mode.** Deploy `apply-email-viewers/` through
   the verified existing epsilon-functions pipeline, alongside its unchanged
   `_shared/` and `main/`. It needs `SUPABASE_URL` and `SUPABASE_ANON_KEY` and
   calls the database with the caller's JWT, so no service role key is used.
   Set `APPLY_EMAIL_MODE=dry-run` or leave it unset. Preserve the existing main
   runtime's JWT/JWKS configuration. See the functions README for the SMTP
   variable list. Verify an admin hybrid request returns `sent: 0`; non-admin
   and full-anonymity requests must fail. Any request reads the viewer list, so
   it sets `viewers_read_at`. Do not enable real delivery as part of this
   initial rollout.
6. **Generate, review and run the import SQL.** Obtain the local export from the
   owner without connecting this tool to the old server. Generate a new output
   path using the command above, review the SQL privately, then run it once as
   database owner against the intended live Epsilon database. Reconcile missing
   users privately; do not create them or overwrite current mappings just to
   increase the import count. A repeated run must insert zero additional rows
   after all valid matches have been imported.
7. **Configure OAuth and release the frontend.** The Google Cloud project owner
   adds `http://127.0.0.1:3000` and `https://epsilon.stuysu.org` as authorized
   JavaScript origins on the existing old-app client. Set
   `REACT_APP_GOOGLE_DRIVE_CLIENT_ID` to that existing public ID, alongside the
   intended Supabase/public URL frontend settings. Build/deploy the reviewed
   frontend only after steps 2–6. Manually verify actual Drive restoration for a
   returning user, a new-user setup, both anonymity modes, storage access and
   result consent using the QA checklist. The old-site cutover remains separate.
   Run the migration script again before release: its SQL now drops form links
   that aren't Google Forms, which 067 refuses.
8. **At cutover, tighten OAuth.** Remove `https://applications.stuysu.org`
   from the client's authorized origins: Drive file properties are tied to the
   Cloud project, not the site, so a page left on the old origin could read
   students' anonymity files. Use a separate OAuth client for localhost
   development instead of the production one.

Permission-grant template (replace the placeholder first):

```sql
INSERT INTO public.permissions (user_id, permission)
SELECT u.id, 'APPLICATIONS'::site_perms
FROM public.users AS u
WHERE lower(u.email) = lower('REPLACE_WITH_APPROVED_ADMIN@stuy.edu')
ON CONFLICT (user_id, permission) DO NOTHING
RETURNING user_id, permission;
```

**Email rollout boundary:** `mode.ts` sends only when the server sets
`APPLY_EMAIL_MODE=send`; any other value or none is a dry run, and a request
body with `dry_run: true` is always a dry run. Never set `send` on a local
stack. Actual sending needs a separate approved change and SMTP delivery
testing. If delivery fails after some batches, the response reports confirmed
counts and the failed batch. The same email can't be claimed twice, so send the
rest by hand from the copied list.

## Offline migration of old applications

Export the old Mongo data as JSON arrays (`mongoexport --jsonArray`), one file for
`applications` and one for `users` (only `_id` and `email` are read). Then:

```bash
node scripts/migrate_old_applications.mjs /private/path/applications.json /private/path/users.json /private/path/old-applications.sql --images https://base.stuysu.org
node --test scripts/migrate_old_applications.test.mjs scripts/upload_migrated_images.test.mjs
```

With `--images`, old images are pointed at `apply/migrated/` in that site's
bucket and listed in `old-applications.sql.images.json`. Copy them over before
running the SQL (safe to rerun; PNG, JPEG and WebP up to 5 MB, the rest are
listed so they can be fixed by hand in the editor):

```bash
SUPABASE_URL=https://base.stuysu.org SUPABASE_SERVICE_ROLE_KEY=... node scripts/upload_migrated_images.mjs /private/path/old-applications.sql.images.json
```

Without `--images`, images are dropped with a warning.

Like the Drive import, it never connects to a database, never overwrites files
and writes mode 0600. Emails with control characters are skipped, and control
characters other than newline and tab are stripped from every emitted string. Run the Drive file-ID import first, then this file. It is
safe to rerun. How old data maps:

- The Mongo `_id` becomes `public_id`, so old Anonymity IDs still match.
- `url` becomes the slug (cleaned, reserved words avoided, `-xxxxxx` suffix on a
  clash). The header lists old URL to planned path for the redirect, and the
  final query prints the real slugs.
- `type` anonymous/hybrid becomes full/hybrid. `more` and the decision messages
  (old TinyMCE HTML) become the Markdown the new editor writes, keeping bold,
  italics, underline, strikethrough, text and highlight colors, alignment,
  headings, lists, quotes, tables, links and images. YouTube and Vimeo embeds
  become links that play on the page. Other embeds are dropped with a
  per-application warning; scripts and styles are removed. The summary is the
  plain text.
- A bracketed title prefix such as `[Some Caucus] Role` becomes the organizer
  (`Some Caucus`) and the title (`Role`). These are listed in the SQL header and
  printed as a review list; other titles get `Student Union`.
- Status: released results (`active: false` with results) become
  `results_released`, or `archived` (still viewable) when released more than 12
  months ago or already archived. Ended applications without results become
  `closed`, or `archived` when older than 12 months, and are never marked
  released. Still-live ones come over as `closed` with a warning until cutover.
- Results come from `acceptedIds`/`rejectedIds` only; the stale `results.map`
  is ignored, and IDs in both lists are left out with a warning.
- Each student's first result reveal is kept, matched to Epsilon users by email.
  Status checks are never migrated.
  `applicantEmails` become viewers for hybrid applications only.
- `color` carries over as `#rrggbb` (from hex or `rgb()`). `embed` and FAQs are
  not carried over. Rows that can't be matched are
  skipped and reported as warnings, without personal data.
