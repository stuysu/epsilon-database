import { readFile, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const DRIVE_FILE_ID = /^[A-Za-z0-9_-]{1,200}$/;

function sqlLiteral(value) {
    return `'${value.replaceAll("'", "''")}'`;
}

export function generateImportSql(records) {
    if (!Array.isArray(records)) throw new Error('Input must be an array of records.');
    const statements = records.map((record, index) => {
        const row = index + 1;
        if (!record || typeof record !== 'object' || Array.isArray(record)) throw new Error(`Row ${row} must be an object.`);
        const { email, googleDriveAnonymityFileId: fileId } = record;
        if (typeof email !== 'string' || !/^[^\s@]+@[^\s@]+$/.test(email.trim()) || /[\x00-\x1f\x7f]/.test(email)) throw new Error(`Row ${row} needs a valid email.`);
        if (typeof fileId !== 'string' || !DRIVE_FILE_ID.test(fileId)) throw new Error(`Row ${row} needs a Drive file ID of 1-200 letters, digits, _ or -.`);
        // Read these two fields only. Never copy secrets or other old-app fields.
        const address = sqlLiteral(email.trim());
        // A user who already set up a new file keeps it; the old one goes to history so they can restore it.
        return `INSERT INTO public.user_anonymity_history (user_id, drive_file_id)\nSELECT ua.user_id, ${sqlLiteral(fileId)}\nFROM public.user_anonymity AS ua\nJOIN public.users AS u ON u.id = ua.user_id\nWHERE lower(u.email) = lower(${address}) AND ua.drive_file_id <> ${sqlLiteral(fileId)}\nON CONFLICT (user_id, drive_file_id) DO NOTHING;\n\n`
            + `INSERT INTO public.user_anonymity (user_id, drive_file_id)\nSELECT u.id, ${sqlLiteral(fileId)}\nFROM public.users AS u\nWHERE lower(u.email) = lower(${address})\nON CONFLICT (user_id) DO NOTHING;`;
    });
    return [
        '-- Offline-generated Drive file-ID import. Review before running as database owner.',
        '-- Missing users are skipped. Existing mappings are preserved; a differing old file goes to history. Safe to rerun.',
        'SET standard_conforming_strings = on;',
        'BEGIN;',
        ...statements,
        'COMMIT;',
        '',
    ].join('\n\n');
}

export async function main(args) {
    const [input, output, ...extra] = args;
    if (!input || !output || extra.length) throw new Error('Usage: node scripts/import_anonymity_file_ids.mjs INPUT.json OUTPUT.sql');
    if (resolve(input) === resolve(output)) throw new Error('Input and output paths must differ.');
    let raw;
    try { raw = await readFile(input, 'utf8'); } catch { throw new Error('Unable to read the input file.'); }
    let records;
    try { records = JSON.parse(raw); } catch { throw new Error('Input must be valid JSON.'); }
    const sql = generateImportSql(records);
    try { await writeFile(output, sql, { flag: 'wx', mode: 0o600 }); }
    catch { throw new Error('Unable to create output. Choose a new output path; existing files are never overwritten.'); }
    process.stdout.write(`Wrote ${records.length} insert statements. No database connection was made.\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    main(process.argv.slice(2)).catch((error) => {
        process.stderr.write(error instanceof Error ? error.message + '\n' : 'Import generation failed.\n');
        process.exitCode = 1;
    });
}
