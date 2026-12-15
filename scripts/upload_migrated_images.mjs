import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

// Copies the old site's images into the apply bucket, at the paths the
// generated SQL points to. Run it before the SQL. Safe to rerun.
//   SUPABASE_URL=... SUPABASE_SERVICE_ROLE_KEY=... node scripts/upload_migrated_images.mjs OUTPUT.sql.images.json
const MAX_BYTES = 5 * 1024 * 1024;
const PATH = /^migrated\/[0-9a-f]{24}\.(png|jpg|webp|gif|img)$/;

// the bucket takes only these; the type comes from the bytes, not the name
export function imageType(bytes) {
    if (bytes.length > 8 && bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return 'image/png';
    if (bytes.length > 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return 'image/jpeg';
    if (bytes.length > 12 && String.fromCharCode(...bytes.subarray(0, 4)) === 'RIFF' && String.fromCharCode(...bytes.subarray(8, 12)) === 'WEBP') return 'image/webp';
    return null;
}

export async function readSource(source, fetcher = fetch) {
    const data = /^data:image\/[a-z+.-]+;base64,(.*)$/is.exec(source);
    if (data) return new Uint8Array(Buffer.from(data[1], 'base64'));
    if (!/^https?:\/\//i.test(source)) throw new Error('not a web address');
    const response = await fetcher(source, { redirect: 'follow', signal: AbortSignal.timeout(20_000) });
    if (!response.ok) throw new Error(`download failed (${response.status})`);
    const size = Number(response.headers.get('content-length'));
    if (size > MAX_BYTES) throw new Error('over 5 MB');
    return new Uint8Array(await response.arrayBuffer());
}

export async function uploadAll(manifest, { url, key, fetcher = fetch, log = () => {} }) {
    const failed = [];
    let uploaded = 0;
    for (const { path, source } of manifest) {
        try {
            if (!PATH.test(path ?? '')) throw new Error('unexpected path');
            const bytes = await readSource(String(source), fetcher);
            if (bytes.length > MAX_BYTES) throw new Error('over 5 MB');
            const type = imageType(bytes);
            if (!type) throw new Error('not a PNG, JPEG or WebP');
            const response = await fetcher(`${url}/storage/v1/object/apply/${path}`, {
                method: 'POST',
                headers: { Authorization: `Bearer ${key}`, apikey: key, 'Content-Type': type, 'x-upsert': 'true' },
                body: bytes,
            });
            if (!response.ok) throw new Error(`upload failed (${response.status})`);
            uploaded += 1;
            log(`ok    ${path}`);
        } catch (error) {
            failed.push({ path, source, reason: error instanceof Error ? error.message : 'failed' });
            log(`FAIL  ${path}: ${failed.at(-1).reason}`);
        }
    }
    return { uploaded, failed };
}

export async function main(args, env = process.env) {
    const [manifestPath, ...extra] = args;
    if (!manifestPath || extra.length) throw new Error('Usage: node scripts/upload_migrated_images.mjs OUTPUT.sql.images.json');
    const url = (env.SUPABASE_URL ?? '').replace(/\/+$/, '');
    const key = env.SUPABASE_SERVICE_ROLE_KEY ?? '';
    if (!/^https?:\/\//.test(url) || !key) throw new Error('Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY.');
    const manifest = JSON.parse(await readFile(manifestPath, 'utf8'));
    if (!Array.isArray(manifest)) throw new Error('The manifest must be a JSON array.');
    const { uploaded, failed } = await uploadAll(manifest, { url, key, log: (line) => process.stdout.write(`${line}\n`) });
    process.stdout.write(`Uploaded ${uploaded} of ${manifest.length} image(s).\n`);
    if (failed.length) {
        process.stdout.write('These show as broken images until fixed by hand in the editor:\n'
            + failed.map((f) => `  ${f.path} (${f.reason}) from ${f.source.slice(0, 120)}\n`).join(''));
        process.exitCode = 1;
    }
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    main(process.argv.slice(2)).catch((error) => {
        process.stderr.write(error instanceof Error ? error.message + '\n' : 'Upload failed.\n');
        process.exitCode = 1;
    });
}
