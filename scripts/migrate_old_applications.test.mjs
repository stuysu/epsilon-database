import { strict as assert } from 'node:assert';
import { readFile, mkdtemp, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { color, generateMigrationSql, htmlToMarkdown, imagePath, main, plainSummary, slugify, splitOrganizer, videoLink } from './migrate_old_applications.mjs';

const applicationsPath = new URL('./fixtures/old_applications.json', import.meta.url);
const usersPath = new URL('./fixtures/old_users.json', import.meta.url);
// fixed clock, so the 12-month archive rule is stable
const NOW = Date.parse('2026-11-22T00:00:00.000Z');
const load = async () => generateMigrationSql(
    JSON.parse(await readFile(applicationsPath, 'utf8')),
    JSON.parse(await readFile(usersPath, 'utf8')),
    { now: NOW },
);
const insertFor = (sql, id) => sql.slice(sql.indexOf(`VALUES ('${id}'`), sql.indexOf('ON CONFLICT (public_id)', sql.indexOf(`VALUES ('${id}'`)));

test('applications keep their ObjectId and map status, anonymity and links', async () => {
    const { sql, counts, warnings } = await load();
    assert.equal(counts.applications, 6);
    assert.ok(warnings.some((w) => w.startsWith('Row 4 has no valid _id')));
    assert.ok(sql.includes("VALUES ('5f1a2b3c4d5e6f7081920aa1'"));
    assert.ok(sql.includes("VALUES ('5f1a2b3c4d5e6f7081920aa2'"), 'uppercase ids are lowercased');
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa1'), /'hybrid', 'archived',[\s\S]*'2021-10-12T00:53:20.000Z'/, 'released over 12 months ago is archived but stays released');
    assert.match(sql, /'5f1a2b3c4d5e6f7081920aa2',[\s\S]*?'full', 'archived'/);
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa3'), /NULL, 'hybrid', 'closed'/, 'non-web form link is dropped');
    assert.ok(sql.includes("'https://docs.google.com/forms/d/e/upgraded/viewform'"), 'http links are upgraded');
    assert.ok(warnings.some((w) => w.includes('not a Google Form')), 'other links are dropped with a warning');
    assert.ok(sql.includes("'2021-10-12T00:53:20.000Z'"), '$numberLong dates parse');
    assert.ok(sql.includes("'O''Neil says hi'"));
    assert.ok(!sql.includes('must-not-matter'));
    assert.ok(sql.includes("'#123456'"), 'colors come over');
});

test('slugs are cleaned, reserved words avoided and duplicates suffixed', async () => {
    assert.equal(slugify('Example_Committee 2021!', '5f1a2b3c4d5e6f7081920aa1'), 'example-committee-2021');
    assert.equal(slugify('admin', '5f1a2b3c4d5e6f7081920aa3'), 'application-920aa3');
    assert.equal(slugify('', '5f1a2b3c4d5e6f7081920aa3'), 'application-920aa3');
    assert.ok(slugify('x'.repeat(100), '5f1a2b3c4d5e6f7081920aa3').length <= 57);
    const { sql } = await load();
    assert.ok(sql.includes("ELSE 'example-committee-2021' END"));
    assert.ok(sql.includes("ELSE 'example-committee-2021-920aa2' END"));
    assert.ok(sql.includes('-- /application/admin -> /apply/application-920aa3'));
});

test('results come from the ID lists, skip conflicts and ignore the stale map', async () => {
    const { sql, warnings } = await load();
    assert.ok(sql.includes("('ABCD1234', 'accepted')"));
    assert.ok(sql.includes("('1234ABCD', 'rejected')"));
    assert.ok(sql.includes("('00000001', 'accepted')"));
    assert.ok(!sql.includes('B0770000'));
    assert.ok(!sql.includes('STALE000'));
    assert.ok(warnings.some((w) => w.includes('both accepted and rejected')));
});

test('reveals keep each student\'s first ID and drop unknown users', async () => {
    const { sql, counts, warnings } = await load();
    assert.equal(counts.reveals, 2);
    assert.ok(sql.includes("('migrate-first@example.invalid', 'ABCD1234', '2021-10-12T00:00:00.000Z')"));
    assert.ok(!sql.includes('ABCD9999'));
    assert.ok(!sql.includes('FFFF0000'));
    assert.ok(warnings.some((w) => w.includes('2 reveal(s)')));
});

test('viewer emails are deduplicated and only kept for hybrid applications', async () => {
    const { sql, counts } = await load();
    assert.equal(counts.viewers, 2);
    assert.equal((sql.match(/INSERT INTO public.application_viewers/g) ?? []).length, 1);
    assert.ok(!sql.includes('bad email'));
});

test('live applications come over as closed until cutover', async () => {
    const { sql, warnings } = await load();
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa3'), /'closed',\s*'2099-01-01T00:00:00.000Z', '', '', NULL/);
    assert.ok(warnings.some((w) => w.includes('5f1a2b3c4d5e6f7081920aa3 is still live')));
    assert.ok(!/'open',/.test(sql));
});

test('ended applications without results are never released', async () => {
    const { sql, warnings } = await load();
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa4'), /'hybrid', 'closed',\s*NULL, '', '', NULL,/, 'recent: closed, no release time');
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa6'), /'full', 'archived',\s*NULL, '', '', NULL,/, 'older than 12 months: archived');
    assert.ok(warnings.some((w) => w.includes('5f1a2b3c4d5e6f7081920aa4 ended without results')));
});

test('recent released results stay released; older ones are archived', async () => {
    const { sql } = await load();
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa5'), /'full', 'results_released',[\s\S]*'2026-10-01T00:00:00.000Z'/);
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa2'), /'full', 'archived',[\s\S]*'2021-03-05T00:00:00.000Z'/);
});

test('colors become #rrggbb or are left out', () => {
    assert.equal(color('#0693E3'), '#0693e3');
    assert.equal(color('#abc'), '#aabbcc');
    assert.equal(color('rgb(6, 147, 227)'), '#0693e3');
    assert.equal(color('rgb(300, 0, 0)'), null);
    assert.equal(color('red'), null);
    assert.equal(color(undefined), null);
});

test('formatting the new editor supports carries over', () => {
    const md = (html) => htmlToMarkdown(html).markdown;
    assert.equal(md('<p>a <span style="color: #e03e2d;">red</span> and <span style="background-color: rgb(252, 185, 0);">lit</span></p>'),
        'a <span style="color: #e03e2d;">red</span> and <span style="background-color: #fcb900;">lit</span>');
    assert.equal(md('<p><u>under</u> <span style="text-decoration: underline;">line</span> <s>gone</s> <strike>old</strike></p>'),
        '<u>under</u> <u>line</u> ~~gone~~ ~~old~~');
    assert.equal(md('<p>x<strong> bold </strong>y<em></em></p>'), 'x **bold** y');
    assert.equal(md('<p style="text-align: center;">Hi <strong>there</strong></p><h2 style="text-align:center">Title</h2>'),
        '<div style="text-align: center">\n\nHi **there**\n\n</div>\n\n<div style="text-align: center">\n\n## Title\n\n</div>');
    assert.equal(md('<div style="text-align: right"><p>outer</p><p style="text-align:center">inner</p></div>'),
        '<div style="text-align: right">\n\nouter\n\ninner\n\n</div>', 'alignment never nests');
    assert.equal(md('<table><tbody><tr><td>Day</td><td>Room</td></tr><tr><td>Mon</td><td>a|b<br>c</td></tr></tbody></table>'),
        '| Day | Room |\n| --- | --- |\n| Mon | a\\|b c |');
    assert.equal(md('<p>~tilde~</p>'), '\\~tilde\\~');
});

test('YouTube and Vimeo embeds become links the new pages play', () => {
    assert.equal(videoLink('//www.youtube.com/embed/dQw4w9WgXcQ?rel=0'), 'https://www.youtube.com/watch?v=dQw4w9WgXcQ');
    assert.equal(videoLink('https://player.vimeo.com/video/123456'), 'https://vimeo.com/123456');
    assert.equal(videoLink('https://evil.example/embed/x'), null);
    const { markdown, dropped } = htmlToMarkdown('<p>Watch:</p><p><iframe src="https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ" width="560">no</iframe></p><iframe src="https://example.invalid/x"></iframe>');
    assert.equal(markdown, 'Watch:\n\nhttps://www.youtube.com/watch?v=dQw4w9WgXcQ');
    assert.deepEqual(dropped, { images: 0, embeds: 1 });
});

test('images move to the apply bucket when a base URL is given', async () => {
    const found = imagePath('https://example.invalid/a.png?x=1');
    assert.match(found.path, /^migrated\/[0-9a-f]{24}\.png$/);
    assert.equal(imagePath('//example.invalid/b.JPEG').path.endsWith('.jpg'), true);
    assert.equal(imagePath('data:image/webp;base64,AAAA').path.endsWith('.webp'), true);
    assert.equal(imagePath('javascript:alert(1)'), null);
    assert.equal(imagePath('/relative.png'), null);
    const apps = JSON.parse(await readFile(applicationsPath, 'utf8'));
    const users = JSON.parse(await readFile(usersPath, 'utf8'));
    const { sql, images, counts, warnings } = generateMigrationSql(apps, users, { now: NOW, imageBase: 'https://base.example.org/' });
    assert.equal(images.length, 2);
    assert.equal(counts.images, 2);
    const insert = insertFor(sql, '5f1a2b3c4d5e6f7081920aa4');
    for (const { path, source } of images) {
        assert.ok(insert.includes(`![](https://base.example.org/storage/v1/object/public/apply/${path})`));
        assert.ok(source.startsWith('https://example.invalid/'));
    }
    assert.ok(warnings.some((w) => w.includes('5f1a2b3c4d5e6f7081920aa4 had 0 image(s) and 1 embed(s)')));
});

test('organizers come from bracketed title prefixes and are listed for review', async () => {
    assert.deepEqual(splitOrganizer('[Example Caucus]  Event Coordinator'), { organizer: 'Example Caucus', title: 'Event Coordinator' });
    assert.deepEqual(splitOrganizer('No prefix'), { organizer: null, title: 'No prefix' });
    assert.deepEqual(splitOrganizer('[] Empty'), { organizer: null, title: '[] Empty' });
    assert.deepEqual(splitOrganizer('[Only a prefix]'), { organizer: null, title: '[Only a prefix]' });
    const { sql, organizers } = await load();
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa4'), /'Event Coordinator', 'Example Caucus',/);
    assert.match(insertFor(sql, '5f1a2b3c4d5e6f7081920aa5'), /'Recent Released Role', 'Student Union',/);
    assert.deepEqual(organizers, ['-- 5f1a2b3c4d5e6f7081920aa4: "Example Caucus" from "[Example Caucus] Event Coordinator"']);
    assert.ok(sql.includes(organizers[0]));
});

test('old HTML becomes Markdown and dropped media is reported', async () => {
    const { sql, warnings } = await load();
    const insert = insertFor(sql, '5f1a2b3c4d5e6f7081920aa4');
    assert.ok(insert.includes("'## About & duties\n\nPlan _example_ events.\n\n- One\n- Two [info](https://example.invalid/info)'"));
    assert.ok(!/<(img|iframe|script|p)|fallback text|alert/.test(insert));
    assert.ok(warnings.some((w) => w.includes('5f1a2b3c4d5e6f7081920aa4 had 2 image(s) and 1 embed(s)')));
    assert.ok(insertFor(sql, '5f1a2b3c4d5e6f7081920aa5').includes("'Yes **you**'"), 'decision messages are converted too');
    assert.ok(insertFor(sql, '5f1a2b3c4d5e6f7081920aa1').includes("'Welcome aboard!'"));
    assert.ok(!warnings.some((w) => w.includes('5f1a2b3c4d5e6f7081920aa1') && w.includes('image(s)')), 'no warning without media');
});

test('the converter escapes Markdown and keeps structure', () => {
    const { markdown, dropped } = htmlToMarkdown('<p>a_b *c* [d] &lt;e&gt; &#39;f&#x27;</p><ol><li>x<ul><li>y</li></ul></li></ol><p>1<br>2</p><a href="javascript:alert(1)">bad</a><blockquote>q</blockquote><p><video src="v"></video></p>');
    assert.equal(markdown, "a\\_b \\*c\\* \\[d\\] \\<e> 'f'\n\n1. x\n\n  - y\n\n1  \n2\n\nbad\n\n> q");
    assert.deepEqual(dropped, { images: 0, embeds: 1 });
    assert.equal(htmlToMarkdown(undefined).markdown, '');
});

test('reveals are result reveals only', async () => {
    const { sql } = await load();
    assert.ok(!sql.includes("'status'"));
    assert.equal((sql.match(/, 'result', /g) ?? []).length, 1);
});

test('summaries are plain text and length-limited', () => {
    assert.equal(plainSummary('<p>Help run <strong>example</strong> events &amp; more.</p><p>Next</p>'), 'Help run example events & more. Next');
    const long = plainSummary(`<p>${'word '.repeat(200)}</p>`);
    assert.ok(long.length <= 280 && long.endsWith('…'));
});

test('control characters are rejected in emails and stripped from all output', () => {
    const app = (extra) => ({ _id: '5f1a2b3c4d5e6f7081920ab1', type: 'hybrid', url: 'ctl\u0000test\u0007', ...extra });
    const users = [
        { _id: '6000000000000000000000c1', email: 'nul\u0000evil@example.invalid' },
        { _id: '6000000000000000000000c2', email: 'bell\u0007evil@example.invalid' },
    ];
    const { sql, counts } = generateMigrationSql([app({
        title: 'Title\u0000 with\u001b controls',
        more: 'Line one\nLine\ttwo\u0000\r',
        applicants: [
            { userId: '6000000000000000000000c1', anonymityId: 'ABCD1234' },
            { userId: '6000000000000000000000c2', anonymityId: 'ABCD5678' },
        ],
        applicantEmails: ['nul\u0000evil@example.invalid', 'del\u007fevil@example.invalid'],
    })], users);
    assert.equal(counts.reveals, 0);
    assert.equal(counts.viewers, 0);
    assert.ok(!sql.includes('evil'));
    assert.ok(!/[\x00-\x08\x0b-\x1f\x7f]/.test(sql), 'no control characters except newline and tab');
    assert.ok(sql.includes("'Title with controls'"));
    assert.ok(sql.includes("'Line one Line two'"), 'HTML whitespace collapses in Markdown');
    assert.ok(sql.startsWith('-- Offline') && sql.includes('SET standard_conforming_strings = on;\n\nBEGIN;'));
});

test('bad input fails clearly', () => {
    assert.throws(() => generateMigrationSql({}, []), /JSON arrays/);
});

test('CLI writes a private file and never overwrites', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'epsilon-old-apps-'));
    try {
        const output = join(dir, 'migrate.sql');
        await main([applicationsPath.pathname, usersPath.pathname, output]);
        assert.equal((await stat(output)).mode & 0o777, 0o600);
        await assert.rejects(main([applicationsPath.pathname, usersPath.pathname, output]), /never overwritten/);
        await assert.rejects(main([applicationsPath.pathname, usersPath.pathname, usersPath.pathname]), /must differ/);
    } finally { await rm(dir, { recursive: true, force: true }); }
});

test('reruns only add applications that are new', async () => {
    const { sql } = await load();
    assert.ok(sql.includes('CREATE TEMP TABLE migrated_new'));
    for (const table of ['application_results', 'application_reveals', 'application_viewers']) {
        const block = sql.slice(sql.indexOf(`INSERT INTO public.${table}`));
        assert.ok(block.slice(0, block.indexOf(';')).includes('IN (SELECT public_id FROM migrated_new)'), `${table} only for new applications`);
    }
});
