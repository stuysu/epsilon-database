import { strict as assert } from 'node:assert';
import { readFile, mkdtemp, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { generateImportSql, main } from './import_anonymity_file_ids.mjs';
const fixturePath = new URL('./fixtures/anonymity_file_ids.json', import.meta.url);

test('three-row fixture preserves file IDs and uses case-insensitive existing-user inserts', async () => {
    const fixture = JSON.parse(await readFile(fixturePath, 'utf8'));
    assert.equal(fixture.length, 3);
    const sql = generateImportSql(fixture);
    assert.equal((sql.match(/INSERT INTO public.user_anonymity \(/g) ?? []).length, 3);
    assert.equal((sql.match(/INSERT INTO public.user_anonymity_history \(/g) ?? []).length, 3);
    assert.equal((sql.match(/WHERE lower\(u.email\) = lower\(/g) ?? []).length, 6);
    assert.equal((sql.match(/ON CONFLICT \(user_id\) DO NOTHING/g) ?? []).length, 3);
    assert.ok(sql.includes('ImPoRt-FiRsT@EXAMPLE.INVALID'));
    assert.ok(sql.includes('legacy_MixedCase_File_01'));
    assert.ok(sql.includes('missing-import@example.invalid'));
    assert.ok(!sql.includes('INSERT INTO public.users'));
    assert.ok(sql.includes('SET standard_conforming_strings = on;\n\nBEGIN;'));
});

test('an existing different mapping is kept and the old file goes to history first', () => {
    const sql = generateImportSql([{ email: 'test@example.invalid', googleDriveAnonymityFileId: 'old_file' }]);
    const history = sql.indexOf('INSERT INTO public.user_anonymity_history');
    const mapping = sql.indexOf('INSERT INTO public.user_anonymity (');
    assert.ok(history >= 0 && history < mapping);
    assert.ok(sql.includes("AND ua.drive_file_id <> 'old_file'"));
    assert.ok(sql.includes('ON CONFLICT (user_id, drive_file_id) DO NOTHING'));
    assert.ok(!/DO UPDATE/.test(sql), 'never replaces a current mapping');
});

test('single quotes are doubled and unrelated fields are excluded', () => {
    const sql = generateImportSql([{ email: "o'brien$@example.invalid", googleDriveAnonymityFileId: 'file_ID-1', anonymitySecret: 'must-not-be-copied' }]);
    assert.ok(sql.includes("lower('o''brien$@example.invalid')"));
    assert.ok(sql.includes("SELECT u.id, 'file_ID-1'"));
    assert.ok(!sql.includes('must-not-be-copied'));
});

test('invalid rows fail without echoing personal data', () => {
    assert.throws(() => generateImportSql({}), /array/);
    assert.throws(() => generateImportSql([{ email: 'private-invalid-value', googleDriveAnonymityFileId: 'id' }]), /^Error: Row 1 needs a valid email\.$/);
    for (const googleDriveAnonymityFileId of ['', 'x'.repeat(201), 'a\0b', null, "id'); DROP TABLE public.users; --", 'id$', 'id with space']) assert.throws(() => generateImportSql([{ email: 'test@example.invalid', googleDriveAnonymityFileId }]), /^Error: Row 1 needs a Drive file ID/);
    assert.doesNotThrow(() => generateImportSql([{ email: 'test@example.invalid', googleDriveAnonymityFileId: 'x'.repeat(200) }]));
    for (const email of ['nul\0evil@example.invalid', 'bell\u0007evil@example.invalid', 'del\u007fevil@example.invalid', 'esc@example.invalid\u001b']) {
        assert.throws(() => generateImportSql([{ email, googleDriveAnonymityFileId: 'id' }]), /^Error: Row 1 needs a valid email\.$/);
    }
});

test('CLI writes a private SQL artifact, never overwrites files, and cannot overwrite input', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'epsilon-offline-import-'));
    try {
        const output = join(dir, 'import.sql');
        await main([fixturePath.pathname, output]);
        assert.ok((await readFile(output, 'utf8')).includes('ON CONFLICT'));
        assert.equal((await stat(output)).mode & 0o777, 0o600);
        await assert.rejects(main([fixturePath.pathname, output]), /existing files are never overwritten/);
        await assert.rejects(main([fixturePath.pathname, fixturePath.pathname]), /paths must differ/);
    } finally { await rm(dir, { recursive: true, force: true }); }
});
