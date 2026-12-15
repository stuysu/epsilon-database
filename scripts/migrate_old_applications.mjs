import { readFile, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

// Turns a mongoexport of the old app into SQL. Never connects to any database.
const OBJECT_ID = /^[0-9a-f]{24}$/;
const ANONYMITY_ID = /^[0-9A-F]{8}$/;
const RESERVED = new Set(['admin', 'setup', 'disclosures']);

// psql cuts a line at NUL, which can shift quotes, so control characters never reach the output
const CONTROL = /[\x00-\x08\x0b-\x1f\x7f]/g;
const clean = (value) => String(value).replace(CONTROL, '');
const sql = (value) => (value === null || value === undefined ? 'NULL' : `'${clean(value).replaceAll("'", "''")}'`);

function objectId(value) {
    const raw = value && typeof value === 'object' ? value.$oid : value;
    return typeof raw === 'string' && OBJECT_ID.test(raw.toLowerCase()) ? raw.toLowerCase() : null;
}

// mongoexport writes dates as {$date: iso | {$numberLong}} depending on its mode
function date(value) {
    let raw = value && typeof value === 'object' && '$date' in value ? value.$date : value;
    if (raw && typeof raw === 'object' && '$numberLong' in raw) raw = Number(raw.$numberLong);
    if (typeof raw !== 'string' && typeof raw !== 'number') return null;
    const parsed = new Date(raw);
    return Number.isNaN(parsed.getTime()) ? null : parsed.toISOString();
}

function anonymityId(value) {
    const id = typeof value === 'string' ? value.trim().toUpperCase() : '';
    return ANONYMITY_ID.test(id) ? id : null;
}

function email(value) {
    const trimmed = typeof value === 'string' ? value.trim().toLowerCase() : '';
    return /^[^\s@'\x00-\x1f\x7f]+@[^\s@'\x00-\x1f\x7f]+$/.test(trimmed) ? trimmed : null;
}

const text = (value) => (typeof value === 'string' ? clean(value) : '');

export function plainSummary(html, limit = 280) {
    const plain = text(html)
        .replace(/<(script|style|iframe|video|audio|object|noscript)\b[\s\S]*?<\/\1\s*>/gi, ' ')
        .replace(/<(br|\/p|\/div|\/li|\/h\d)[^>]*>/gi, ' ')
        .replace(/<[^>]*>/g, '')
        .replace(/&nbsp;/g, ' ')
        .replace(/&amp;/g, '&')
        .replace(/&lt;/g, '<')
        .replace(/&gt;/g, '>')
        .replace(/&quot;/g, '"')
        .replace(/&#39;/g, "'")
        .replace(/\s+/g, ' ')
        .trim();
    if (plain.length <= limit) return plain;
    const cut = plain.slice(0, limit - 1);
    return `${cut.slice(0, cut.lastIndexOf(' ') > limit / 2 ? cut.lastIndexOf(' ') : cut.length)}…`;
}

export function slugify(url, id) {
    const base = text(url).toLowerCase().replace(/[^a-z0-9-]+/g, '-').replace(/-+/g, '-').replace(/^-|-$/g, '').slice(0, 57).replace(/-$/, '');
    return base && !RESERVED.has(base) ? base : `application-${id.slice(-6)}`;
}

const YEAR_MS = 365 * 24 * 60 * 60 * 1000;

const ENTITIES = { nbsp: ' ', amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", '#39': "'" };
function decode(value) {
    return value.replace(/&(#x[0-9a-f]+|#[0-9]+|[a-z0-9]+);/gi, (whole, name) => {
        if (/^#x/i.test(name)) return String.fromCodePoint(Number.parseInt(name.slice(2), 16) || 32);
        if (name.startsWith('#') && name !== '#39') return String.fromCodePoint(Number(name.slice(1)) || 32);
        return ENTITIES[name.toLowerCase()] ?? whole;
    });
}
const escapeMarkdown = (value) => value.replace(/[\\`*_[\]<]/g, '\\$&');
const DROPPED = { img: 'images', iframe: 'embeds', video: 'embeds', audio: 'embeds', embed: 'embeds', object: 'embeds' };
const SKIPPED = new Set(['script', 'style', 'iframe', 'video', 'audio', 'object', 'noscript']);
const BLOCKS = new Set(['p', 'div', 'section', 'article', 'table', 'tr', 'ul', 'ol', 'blockquote', 'pre', 'hr']);

// Old TinyMCE HTML to Markdown. Small on purpose: anything it can't express is
// dropped and counted so the caller can warn.
export function htmlToMarkdown(html) {
    const dropped = { images: 0, embeds: 0 };
    const out = [''];
    const lists = [];
    const links = [];
    let skipping = null;
    let pre = 0;
    const push = (value) => { out[out.length - 1] += value; };
    const block = () => { push('\n\n'); };
    for (const [token, closing, rawName, attrs] of text(html).matchAll(/<(\/?)([a-z][a-z0-9]*)\b([^>]*)>|<!--[\s\S]*?-->|[^<]+|</gi)) {
        if (token.startsWith('<!--')) continue;
        const name = rawName?.toLowerCase();
        if (skipping) {
            if (closing && name === skipping) skipping = null;
            continue;
        }
        if (!name) {
            const value = decode(token);
            push(pre ? value : escapeMarkdown(value.replace(/\s+/g, ' ')));
            continue;
        }
        if (DROPPED[name] && !closing) dropped[DROPPED[name]] += 1;
        if (SKIPPED.has(name) && !closing && !/\/\s*$/.test(attrs)) {
            skipping = name;
            continue;
        }
        if (/^h[1-6]$/.test(name)) {
            block();
            if (!closing) push(`${'#'.repeat(Number(name[1]))} `);
        } else if (name === 'br') {
            push('  \n');
        } else if (name === 'strong' || name === 'b') {
            push('**');
        } else if (name === 'em' || name === 'i') {
            push('_');
        } else if (name === 'code' && !pre) {
            push('`');
        } else if (name === 'a') {
            if (!closing) {
                const href = /\bhref\s*=\s*("([^"]*)"|'([^']*)'|([^\s>]+))/i.exec(attrs);
                const url = decode(href?.[2] ?? href?.[3] ?? href?.[4] ?? '').trim();
                links.push(/^(https?:|mailto:)/i.test(url) ? url : null);
                out.push('');
            } else if (links.length) {
                const url = links.pop();
                const label = out.pop().trim();
                push(url ? `[${label || escapeMarkdown(url)}](${url.replace(/[()\s]/g, encodeURIComponent)})` : label);
            }
        } else if (name === 'ul' || name === 'ol') {
            if (closing) lists.pop();
            else lists.push(name);
            block();
        } else if (name === 'li' && !closing) {
            push(`\n${'  '.repeat(Math.max(0, lists.length - 1))}${lists.at(-1) === 'ol' ? '1.' : '-'} `);
        } else if (name === 'blockquote') {
            if (!closing) out.push('');
            else if (out.length > 1) {
                const quoted = out.pop().trim().split('\n').map((line) => `> ${line}`.trimEnd()).join('\n');
                block();
                push(quoted);
            }
            block();
        } else if (name === 'pre') {
            pre += closing ? -1 : 1;
            block();
            push('```');
            if (!closing) push('\n');
            block();
        } else if (name === 'hr') {
            block();
            push('---');
            block();
        } else if (BLOCKS.has(name) || name === 'td' || name === 'th') {
            if (name === 'td' || name === 'th') push(' ');
            else block();
        }
    }
    while (out.length > 1) {
        const inner = out.pop();
        push(inner);
    }
    const markdown = out[0]
        .split('\n').map((line) => line.replace(/[ \t]+$/, (trailing) => (trailing === '  ' ? trailing : ''))).join('\n')
        .replace(/^[ \t]+(?=\S)(?![-0-9])/gm, '')
        .replace(/\n{3,}/g, '\n\n')
        .replace(/  \n(\n|$)/g, '\n$1')
        .trim();
    return { markdown, dropped };
}

// the old site's picker gave #rrggbb; anything else is left out
export const color = (value) => {
    const hex = text(value).trim().toLowerCase();
    return /^#[0-9a-f]{6}$/.test(hex) ? hex : null;
};

// "[Some Caucus] Role" becomes organizer "Some Caucus" and title "Role".
export function splitOrganizer(title) {
    const match = /^\s*\[([^[\]]{1,80})\]\s*(\S.*)$/s.exec(title);
    if (!match || !match[1].trim()) return { organizer: null, title };
    return { organizer: match[1].replace(/\s+/g, ' ').trim(), title: match[2].trim() };
}

function status(app, hasResults, now, warn) {
    const changed = date(app.updatedAt) ?? date(app.createdAt);
    const older = (iso) => Boolean(iso) && Date.parse(iso) < now - YEAR_MS;
    if (app.active !== false && !app.archived) {
        warn('is still live, so it comes over as closed until cutover');
        return { status: 'closed', released: null };
    }
    if (app.active === false && hasResults) {
        const released = changed ?? new Date(now).toISOString();
        return { status: app.archived || older(released) ? 'archived' : 'results_released', released };
    }
    if (app.archived) return { status: 'archived', released: null };
    warn('ended without results, so its results are not released');
    return { status: older(changed) ? 'archived' : 'closed', released: null };
}

export function generateMigrationSql(applications, users, { now = Date.now() } = {}) {
    if (!Array.isArray(applications) || !Array.isArray(users)) throw new Error('Both inputs must be JSON arrays.');
    const warnings = [];
    const emailByUser = new Map();
    for (const user of users) {
        const id = objectId(user?._id);
        const address = email(user?.email);
        if (id && address) emailByUser.set(id, address);
    }

    const slugs = new Set();
    const counts = { applications: 0, results: 0, reveals: 0, viewers: 0 };
    const blocks = [];
    const redirects = [];
    const ids = [];
    const organizers = [];

    applications.forEach((app, index) => {
        const id = objectId(app?._id);
        if (!id) {
            warnings.push(`Row ${index + 1} has no valid _id and was skipped.`);
            return;
        }
        const warn = (message) => warnings.push(`Application ${id} ${message}.`);

        let slug = slugify(app.url, id);
        if (slugs.has(slug)) slug = `${slug.slice(0, 57)}-${id.slice(-6)}`;
        slugs.add(slug);
        // the SQL also swaps in this fallback if Epsilon already uses the slug
        const fallback = `${slug.slice(0, 57)}-${id.slice(-6)}`;
        if (typeof app.url === 'string' && app.url) redirects.push(`-- /application/${app.url.replace(/[\x00-\x1f\x7f]/g, '')} -> /apply/${slug}`);

        const split = splitOrganizer(text(app.title).trim());
        let title = split.title || 'Untitled application';
        const organizer = split.organizer;
        if (organizer) organizers.push(`-- ${id}: "${organizer}" from "${text(app.title).replace(/[\x00-\x1f\x7f]/g, '').trim()}"`);
        if (title.length > 128) {
            warn('has a title over 128 characters, so it was shortened');
            title = `${title.slice(0, 127)}…`;
        }
        let formUrl = text(app.link).trim() || null;
        if (formUrl?.startsWith('http://')) formUrl = `https://${formUrl.slice(7)}`;
        // 067 accepts Google Forms links only
        if (formUrl && !/^https:\/\/(docs\.google\.com\/forms\/|forms\.gle\/)/.test(formUrl)) {
            warn('has a form link that is not a Google Form, so it was dropped');
            formUrl = null;
        }
        const anonymity = app.type === 'hybrid' ? 'hybrid' : 'full';
        const updatedAt = date(app.updatedAt);
        const results = app.results ?? {};

        // Results come from the two ID lists. The old results.map kept stale entries, so it is ignored.
        const decisions = new Map();
        const conflicts = new Set();
        for (const [list, decision] of [[results.acceptedIds, 'accepted'], [results.rejectedIds, 'rejected']]) {
            for (const raw of Array.isArray(list) ? list : []) {
                const aid = anonymityId(raw);
                if (!aid) continue;
                if (decisions.has(aid) && decisions.get(aid) !== decision) conflicts.add(aid);
                decisions.set(aid, decision);
            }
        }
        conflicts.forEach((aid) => decisions.delete(aid));
        if (conflicts.size) warn(`had ${conflicts.size} ID(s) both accepted and rejected; they were left out`);
        const { status: appStatus, released } = status(app, decisions.size > 0, now, warn);

        const dropped = { images: 0, embeds: 0 };
        const markdown = (html) => {
            const converted = htmlToMarkdown(html);
            dropped.images += converted.dropped.images;
            dropped.embeds += converted.dropped.embeds;
            return converted.markdown;
        };
        const description = markdown(app.more);
        const acceptance = markdown(results.acceptanceMessage);
        const rejection = markdown(results.rejectionMessage);
        if (dropped.images || dropped.embeds) {
            warn(`had ${dropped.images} image(s) and ${dropped.embeds} embed(s) that Markdown can't keep; they were dropped`);
        }

        blocks.push(`-- ${id}
WITH inserted AS (
INSERT INTO public.applications (public_id, slug, title, organizer, summary, description_md, form_url, anonymity, status, deadline, acceptance_md, rejection_md, results_released_at, color, created_at, updated_at)
VALUES (${sql(id)},
    CASE WHEN EXISTS (SELECT 1 FROM public.applications WHERE slug = ${sql(slug)} AND public_id <> ${sql(id)}) THEN ${sql(fallback)} ELSE ${sql(slug)} END,
    ${sql(title)}, ${sql(organizer ?? 'Student Union')}, ${sql(plainSummary(app.more))}, ${sql(description)}, ${sql(formUrl)}, '${anonymity}', '${appStatus}',
    ${sql(date(app.deadline))}, ${sql(acceptance)}, ${sql(rejection)}, ${sql(released)}, ${sql(color(app.color))},
    COALESCE(${sql(date(app.createdAt) ?? updatedAt)}::timestamptz, CURRENT_TIMESTAMP), COALESCE(${sql(updatedAt ?? date(app.createdAt))}::timestamptz, CURRENT_TIMESTAMP))
ON CONFLICT (public_id) DO NOTHING
RETURNING public_id)
INSERT INTO migrated_new SELECT public_id FROM inserted;`);
        counts.applications += 1;
        ids.push(id);

        if (decisions.size) {
            blocks.push(`INSERT INTO public.application_results (application_id, anonymity_id, decision)
SELECT a.id, v.anonymity_id, v.decision::public.application_decision
FROM public.applications AS a, (VALUES
    ${[...decisions].map(([aid, decision]) => `('${aid}', '${decision}')`).join(',\n    ')}
) AS v (anonymity_id, decision)
WHERE a.public_id = ${sql(id)} AND a.public_id IN (SELECT public_id FROM migrated_new)
ON CONFLICT DO NOTHING;`);
            counts.results += decisions.size;
        }

        // Keep each student's first reveal, as the new app allows one ID per student.
        const reveals = new Map();
        let unmatched = 0;
        const applicants = [...(Array.isArray(app.applicants) ? app.applicants : [])]
            .sort((a, b) => (Date.parse(date(a?.createdAt) ?? '') || 0) - (Date.parse(date(b?.createdAt) ?? '') || 0));
        for (const applicant of applicants) {
            const address = emailByUser.get(objectId(applicant?.userId));
            const aid = anonymityId(applicant?.anonymityId);
            if (!address || !aid) {
                unmatched += 1;
                continue;
            }
            if (!reveals.has(address)) reveals.set(address, [aid, date(applicant.createdAt)]);
        }
        if (unmatched) warn(`had ${unmatched} reveal(s) with an unknown user or bad ID; they were left out`);
        if (reveals.size) {
            blocks.push(`INSERT INTO public.application_reveals (application_id, user_id, anonymity_id, purpose, created_at)
SELECT a.id, u.id, v.anonymity_id, 'result', COALESCE(v.created_at::timestamptz, CURRENT_TIMESTAMP)
FROM public.applications AS a
CROSS JOIN (VALUES
    ${[...reveals].map(([address, [aid, at]]) => `(${sql(address)}, '${aid}', ${sql(at)})`).join(',\n    ')}
) AS v (email, anonymity_id, created_at)
JOIN public.users AS u ON lower(u.email) = v.email
WHERE a.public_id = ${sql(id)} AND a.public_id IN (SELECT public_id FROM migrated_new)
  AND NOT EXISTS (SELECT 1 FROM public.application_reveals AS r WHERE r.application_id = a.id AND r.user_id = u.id AND r.purpose = 'result')
ON CONFLICT DO NOTHING;`);
            counts.reveals += reveals.size;
        }

        // Viewer emails only matter for hybrid applications, which is all the new table holds.
        const viewers = [...new Set((Array.isArray(app.applicantEmails) ? app.applicantEmails : []).map(email).filter(Boolean))];
        if (anonymity === 'hybrid' && viewers.length) {
            blocks.push(`INSERT INTO public.application_viewers (application_id, user_id)
SELECT a.id, u.id
FROM public.applications AS a
CROSS JOIN (VALUES
    ${viewers.map((address) => `(${sql(address)})`).join(',\n    ')}
) AS v (email)
JOIN public.users AS u ON lower(u.email) = v.email
WHERE a.public_id = ${sql(id)} AND a.public_id IN (SELECT public_id FROM migrated_new)
ON CONFLICT DO NOTHING;`);
            counts.viewers += viewers.length;
        }
    });

    const output = [
        '-- Offline-generated migration of old applications.stuysu.org data. Review before running as database owner.',
        '-- Applications keep their old ObjectId as public_id, so old Anonymity IDs still match.',
        '-- Students and viewers missing from Epsilon users are skipped. Safe to rerun: applications',
        '-- already in the database are left alone, including their results, viewers and reveals.',
        '-- Old URL -> planned path, for the cutover redirect. The final query shows the real slugs.',
        ...redirects,
        '-- Organizers taken from bracketed title prefixes. Review before running.',
        ...organizers,
        'SET standard_conforming_strings = on;',
        'BEGIN;',
        'CREATE TEMP TABLE migrated_new (public_id TEXT PRIMARY KEY) ON COMMIT DROP;',
        ...blocks,
        'COMMIT;',
        `SELECT public_id, slug FROM public.applications WHERE public_id IN (${ids.map(sql).join(', ') || 'NULL'}) ORDER BY slug;`,
        '',
    ].join('\n\n');
    return { sql: output, counts, warnings, organizers };
}

async function readJson(path, label) {
    let raw;
    try { raw = await readFile(path, 'utf8'); } catch { throw new Error(`Unable to read the ${label} file.`); }
    try { return JSON.parse(raw); } catch { throw new Error(`The ${label} file must be valid JSON (use mongoexport --jsonArray).`); }
}

export async function main(args) {
    const [applicationsPath, usersPath, output, ...extra] = args;
    if (!applicationsPath || !usersPath || !output || extra.length) {
        throw new Error('Usage: node scripts/migrate_old_applications.mjs APPLICATIONS.json USERS.json OUTPUT.sql');
    }
    if ([applicationsPath, usersPath].some((path) => resolve(path) === resolve(output))) throw new Error('Input and output paths must differ.');
    const { sql: text, counts, warnings, organizers } = generateMigrationSql(
        await readJson(applicationsPath, 'applications'),
        await readJson(usersPath, 'users'),
    );
    try { await writeFile(output, text, { flag: 'wx', mode: 0o600 }); }
    catch { throw new Error('Unable to create output. Choose a new output path; existing files are never overwritten.'); }
    process.stdout.write(
        `Wrote ${counts.applications} applications, ${counts.results} results, ${counts.reveals} reveals and ${counts.viewers} viewer emails. No database connection was made.\n`
        + warnings.map((warning) => `Warning: ${warning}\n`).join('')
        + (organizers.length ? `Organizer review (from bracketed titles):\n${organizers.map((line) => `  ${line.slice(3)}\n`).join('')}` : ''),
    );
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    main(process.argv.slice(2)).catch((error) => {
        process.stderr.write(error instanceof Error ? error.message + '\n' : 'Migration generation failed.\n');
        process.exitCode = 1;
    });
}
