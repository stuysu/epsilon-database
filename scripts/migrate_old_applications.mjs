import { createHash } from 'node:crypto';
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
const escapeMarkdown = (value) => value.replace(/[\\`*_[\]<~]/g, '\\$&');
const VOID = new Set(['br', 'img', 'hr', 'input', 'meta', 'link', 'wbr', 'col', 'source', 'param', 'area', 'embed']);
const EMBEDS = new Set(['iframe', 'video', 'audio', 'object', 'embed']);
const SKIPPED = new Set(['script', 'style', 'noscript', 'iframe', 'video', 'audio', 'object', 'template']);
const BLOCKS = new Set(['p', 'div', 'section', 'article', 'header', 'footer', 'figure', 'figcaption', 'center']);
const ALIGNS = new Set(['center', 'right', 'justify']);

function attr(attrs, name) {
    const match = new RegExp(`\\b${name}\\s*=\\s*("([^"]*)"|'([^']*)'|([^\\s>]+))`, 'i').exec(attrs ?? '');
    return match ? decode(match[2] ?? match[3] ?? match[4] ?? '').trim() : '';
}

function styles(attrs) {
    const out = {};
    for (const rule of attr(attrs, 'style').split(';')) {
        const at = rule.indexOf(':');
        if (at > 0) out[rule.slice(0, at).trim().toLowerCase()] = rule.slice(at + 1).trim().toLowerCase();
    }
    return out;
}

// #rgb, #rrggbb or rgb(r, g, b) as #rrggbb
export function hexColor(value) {
    const raw = text(value).trim().toLowerCase().replace(/\s*!important$/, '');
    if (/^#[0-9a-f]{6}$/.test(raw)) return raw;
    if (/^#[0-9a-f]{3}$/.test(raw)) return `#${[...raw.slice(1)].map((c) => c + c).join('')}`;
    const rgb = /^rgba?\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})\s*(?:,\s*(?:1|1\.0+)\s*)?\)$/.exec(raw);
    if (rgb && rgb.slice(1, 4).every((n) => Number(n) <= 255)) {
        return `#${rgb.slice(1, 4).map((n) => Number(n).toString(16).padStart(2, '0')).join('')}`;
    }
    return null;
}

// an embedded YouTube or Vimeo player as a plain link, which the new pages play
export function videoLink(src) {
    const url = text(src).trim().replace(/^\/\//, 'https://');
    const youtube = /^https?:\/\/(?:www\.)?(?:youtube(?:-nocookie)?\.com\/embed\/|youtu\.be\/)([\w-]{6,})/i.exec(url);
    if (youtube) return `https://www.youtube.com/watch?v=${youtube[1]}`;
    const vimeo = /^https?:\/\/(?:player\.)?vimeo\.com\/(?:video\/)?(\d+)/i.exec(url);
    return vimeo ? `https://vimeo.com/${vimeo[1]}` : null;
}

const cell = (value) => value.replace(/\s*\n+\s*/g, ' ').replace(/\|/g, '\\|').trim();
function gfmTable(rows) {
    const width = Math.max(0, ...rows.map((row) => row.length));
    if (!width) return '';
    const line = (row) => `| ${Array.from({ length: width }, (_, i) => row[i] ?? '').join(' | ')} |`;
    return `\n\n${[line(rows[0]), line(rows[0].map(() => '---').concat(Array(width - rows[0].length).fill('---'))), ...rows.slice(1).map(line)].join('\n')}\n\n`;
}

// Old TinyMCE HTML to the Markdown the new editor writes: bold, italics,
// underline, strikethrough, colors, alignment, lists, quotes, tables, links,
// video links and (with `image`) images. Anything else is dropped and counted.
export function htmlToMarkdown(html, { image } = {}) {
    const dropped = { images: 0, embeds: 0 };
    const out = [''];
    const stack = [];
    const lists = [];
    let skipping = null;
    let pre = 0;
    let aligned = 0;
    const push = (value) => { out[out.length - 1] += value; };
    // an element whose content is rewritten once it closes
    const capture = (name, wrap, extra = {}) => { out.push(''); stack.push({ name, wrap, ...extra }); };
    const close = (entry) => {
        if (entry.wrap) {
            const inner = out.pop();
            push(entry.wrap(inner));
        } else push(entry.post ?? '');
        if (entry.aligned) aligned -= 1;
        if (entry.list) lists.pop();
    };
    // ** and friends can't touch spaces, so spaces move outside
    const around = (open, end = open) => (inner) => {
        const body = inner.trim();
        if (!body) return inner.replace(/\S/g, '');
        return `${/^\s/.test(inner) ? ' ' : ''}${open}${body}${end}${/\s$/.test(inner) ? ' ' : ''}`;
    };
    const alignment = (attrs) => {
        const value = (styles(attrs)['text-align'] || attr(attrs, 'align')).toLowerCase();
        return ALIGNS.has(value) && aligned === 0 ? value : null;
    };
    const blockOpen = (name, attrs, prefix = '') => {
        const align = alignment(attrs);
        if (align) aligned += 1;
        push(`${align ? `\n\n<div style="text-align: ${align}">` : ''}\n\n${prefix}`);
        stack.push({ name, post: `\n\n${align ? '</div>\n\n' : ''}`, aligned: Boolean(align) });
    };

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
        if (closing) {
            if (name === 'pre') {
                pre = Math.max(0, pre - 1);
                push('\n```\n\n');
                continue;
            }
            const at = stack.findLastIndex((entry) => entry.name === name);
            if (at === -1) continue;
            while (stack.length > at) close(stack.pop());
            continue;
        }
        const selfClosing = /\/\s*$/.test(attrs);
        if (EMBEDS.has(name)) {
            const link = videoLink(attr(attrs, 'src'));
            if (link) push(`\n\n${link}\n\n`);
            else dropped.embeds += 1;
            if (SKIPPED.has(name) && !selfClosing) skipping = name;
            continue;
        }
        if (SKIPPED.has(name)) {
            if (!selfClosing) skipping = name;
            continue;
        }
        const css = styles(attrs);
        if (/^h[1-6]$/.test(name)) {
            blockOpen(name, attrs, `${'#'.repeat(Number(name[1]))} `);
        } else if (BLOCKS.has(name)) {
            blockOpen(name, name === 'center' ? 'align="center"' : attrs);
        } else if (name === 'br') {
            push('  \n');
        } else if (name === 'hr') {
            push('\n\n---\n\n');
        } else if (name === 'img') {
            const src = attr(attrs, 'src');
            const url = image ? image(src) : null;
            if (url) push(`![${escapeMarkdown(attr(attrs, 'alt').replace(/\s+/g, ' '))}](${url})`);
            else dropped.images += 1;
        } else if (name === 'strong' || name === 'b') {
            capture(name, around('**'));
        } else if (name === 'em' || name === 'i') {
            capture(name, around('_'));
        } else if (name === 'u' || name === 'ins') {
            capture(name, around('<u>', '</u>'));
        } else if (name === 's' || name === 'strike' || name === 'del') {
            capture(name, around('~~'));
        } else if (name === 'span' || name === 'font' || name === 'mark') {
            const wraps = [];
            const fg = hexColor(css.color || attr(attrs, 'color'));
            const bg = hexColor(css['background-color'] || (name === 'mark' ? '#fcb900' : ''));
            if (fg || bg) {
                const style = [fg && `color: ${fg}`, bg && `background-color: ${bg}`].filter(Boolean).join('; ');
                wraps.push(around(`<span style="${style};">`, '</span>'));
            }
            if (/underline/.test(css['text-decoration'] ?? '')) wraps.push(around('<u>', '</u>'));
            if (/line-through/.test(css['text-decoration'] ?? '')) wraps.push(around('~~'));
            if (/^(bold|[6-9]00)$/.test(css['font-weight'] ?? '')) wraps.push(around('**'));
            if (css['font-style'] === 'italic') wraps.push(around('_'));
            capture(name, (inner) => wraps.reduce((value, wrap) => wrap(value), inner));
        } else if (name === 'code' && !pre) {
            capture(name, around('`'));
        } else if (name === 'a') {
            const url = attr(attrs, 'href');
            const safe = /^(https?:|mailto:)/i.test(url) ? url : null;
            capture(name, (inner) => {
                const label = inner.trim();
                if (!safe) return label;
                // a bare video link stays bare, so it becomes a player
                if (videoLink(safe) && (!label || label === escapeMarkdown(safe))) return `\n\n${videoLink(safe)}\n\n`;
                return `[${label || escapeMarkdown(safe)}](${safe.replace(/[()\s]/g, encodeURIComponent)})`;
            });
        } else if (name === 'ul' || name === 'ol') {
            lists.push(name);
            push('\n\n');
            stack.push({ name, post: '\n\n', list: true });
        } else if (name === 'li') {
            push(`\n${'  '.repeat(Math.max(0, lists.length - 1))}${lists.at(-1) === 'ol' ? '1.' : '-'} `);
        } else if (name === 'blockquote') {
            capture(name, (inner) => `\n\n${inner.trim().split('\n').map((line) => `> ${line}`.trimEnd()).join('\n')}\n\n`);
        } else if (name === 'pre') {
            pre += 1;
            push('\n\n```\n');
        } else if (name === 'table') {
            const rows = [];
            capture(name, () => gfmTable(rows), { rows });
        } else if (name === 'tr') {
            stack.findLast((entry) => entry.name === 'table')?.rows.push([]);
        } else if (name === 'td' || name === 'th') {
            const table = stack.findLast((entry) => entry.name === 'table');
            capture(name, (inner) => {
                if (!table) return ` ${inner} `;
                if (!table.rows.length) table.rows.push([]);
                table.rows.at(-1).push(cell(inner));
                return '';
            });
        }
    }
    while (stack.length) close(stack.pop());
    const markdown = out[0]
        .split('\n').map((line) => line.replace(/[ \t]+$/, (trailing) => (trailing === '  ' ? trailing : ''))).join('\n')
        .replace(/^[ \t]+(?=\S)(?![-0-9])/gm, '')
        .replace(/\n{3,}/g, '\n\n')
        .replace(/  \n(\n|$)/g, '\n$1')
        .trim();
    return { markdown, dropped };
}

// the old site's picker gave hex colors; anything else is left out
export const color = (value) => hexColor(value);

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

// Old images can't stay where they are (the new pages only show the apply
// bucket), so each gets a bucket path and goes in the manifest to upload.
const IMAGE_EXT = { 'image/png': 'png', 'image/jpeg': 'jpg', 'image/jpg': 'jpg', 'image/webp': 'webp', 'image/gif': 'gif' };
export function imagePath(src) {
    const source = text(src).trim().replace(/^\/\//, 'https://');
    const data = /^data:(image\/[a-z+.-]+);base64,/i.exec(source);
    if (!data && !/^https?:\/\/[^\s"'<>]+$/i.test(source)) return null;
    const ext = data
        ? IMAGE_EXT[data[1].toLowerCase()] ?? 'img'
        : (/\.(png|jpe?g|webp|gif)(?:[?#]|$)/i.exec(source)?.[1].toLowerCase().replace('jpeg', 'jpg') ?? 'img');
    const hash = createHash('sha256').update(source).digest('hex').slice(0, 24);
    return { source, path: `migrated/${hash}.${ext}` };
}

export function generateMigrationSql(applications, users, { now = Date.now(), imageBase = null } = {}) {
    if (!Array.isArray(applications) || !Array.isArray(users)) throw new Error('Both inputs must be JSON arrays.');
    const warnings = [];
    const images = new Map();
    const bucket = imageBase ? `${imageBase.replace(/\/+$/, '')}/storage/v1/object/public/apply/` : null;
    const image = bucket ? (src) => {
        const found = imagePath(src);
        if (!found) return null;
        images.set(found.path, found.source);
        return bucket + found.path;
    } : undefined;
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
            const converted = htmlToMarkdown(html, { image });
            dropped.images += converted.dropped.images;
            dropped.embeds += converted.dropped.embeds;
            return converted.markdown;
        };
        const description = markdown(app.more);
        const acceptance = markdown(results.acceptanceMessage);
        const rejection = markdown(results.rejectionMessage);
        if (dropped.images || dropped.embeds) {
            warn(`had ${dropped.images} image(s) and ${dropped.embeds} embed(s) that couldn't be kept; they were dropped`);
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
        `INSERT INTO public.application_links (user_id, application_id, anonymity_id, created_at)
SELECT r.user_id, r.application_id, r.anonymity_id, r.created_at
FROM public.application_reveals AS r
JOIN public.applications AS a ON a.id = r.application_id
WHERE r.purpose = 'result' AND a.public_id IN (SELECT public_id FROM migrated_new)
ON CONFLICT DO NOTHING;`,
        'COMMIT;',
        `SELECT public_id, slug FROM public.applications WHERE public_id IN (${ids.map(sql).join(', ') || 'NULL'}) ORDER BY slug;`,
        '',
    ].join('\n\n');
    counts.images = images.size;
    return { sql: output, counts, warnings, organizers, images: [...images].map(([path, source]) => ({ path, source })) };
}

async function readJson(path, label) {
    let raw;
    try { raw = await readFile(path, 'utf8'); } catch { throw new Error(`Unable to read the ${label} file.`); }
    try { return JSON.parse(raw); } catch { throw new Error(`The ${label} file must be valid JSON (use mongoexport --jsonArray).`); }
}

export async function main(args) {
    const rest = [...args];
    let imageBase = null;
    const flag = rest.indexOf('--images');
    if (flag !== -1) {
        imageBase = rest.splice(flag, 2)[1];
        if (!/^(https:\/\/[^\s/]+|http:\/\/(localhost|127\.0\.0\.1)(:\d+)?)\/?$/.test(imageBase ?? '')) throw new Error('--images takes the site\'s Supabase URL, like https://base.example.org');
    }
    const [applicationsPath, usersPath, output, ...extra] = rest;
    if (!applicationsPath || !usersPath || !output || extra.length) {
        throw new Error('Usage: node scripts/migrate_old_applications.mjs APPLICATIONS.json USERS.json OUTPUT.sql [--images SUPABASE_URL]');
    }
    if ([applicationsPath, usersPath].some((path) => resolve(path) === resolve(output))) throw new Error('Input and output paths must differ.');
    const { sql: text, counts, warnings, organizers, images } = generateMigrationSql(
        await readJson(applicationsPath, 'applications'),
        await readJson(usersPath, 'users'),
        { imageBase },
    );
    const manifest = `${output}.images.json`;
    try {
        await writeFile(output, text, { flag: 'wx', mode: 0o600 });
        if (images.length) await writeFile(manifest, JSON.stringify(images, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
    } catch { throw new Error('Unable to create output. Choose a new output path; existing files are never overwritten.'); }
    process.stdout.write(
        `Wrote ${counts.applications} applications, ${counts.results} results, ${counts.reveals} reveals and ${counts.viewers} viewer emails. No database connection was made.\n`
        + (images.length ? `Upload ${images.length} image(s) listed in ${manifest} with scripts/upload_migrated_images.mjs before running the SQL.\n` : '')
        + (imageBase ? '' : 'Images were dropped; pass --images SUPABASE_URL to keep them.\n')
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
