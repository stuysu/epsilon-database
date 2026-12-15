import { strict as assert } from 'node:assert';
import { test } from 'node:test';
import { imageType, readSource, uploadAll } from './upload_migrated_images.mjs';

const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0]);
const GIF = new Uint8Array([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0, 0, 0, 0]);
const PATH = (n) => `migrated/${String(n).repeat(24)}.png`;

test('file types come from the bytes', () => {
    assert.equal(imageType(PNG), 'image/png');
    assert.equal(imageType(new Uint8Array([0xff, 0xd8, 0xff, 0xe0])), 'image/jpeg');
    assert.equal(imageType(new Uint8Array([...Buffer.from('RIFF'), 0, 0, 0, 0, ...Buffer.from('WEBP'), 0])), 'image/webp');
    assert.equal(imageType(GIF), null);
});

test('data URIs are decoded without a download', async () => {
    const bytes = await readSource(`data:image/png;base64,${Buffer.from(PNG).toString('base64')}`, () => assert.fail('no fetch'));
    assert.deepEqual([...bytes], [...PNG]);
    await assert.rejects(readSource('file:///etc/passwd'), /not a web address/);
});

test('uploads go to the apply bucket and failures are reported', async () => {
    const calls = [];
    const fetcher = async (url, init = {}) => {
        calls.push({ url, init });
        if (url === 'https://old.example/a.png') return new Response(PNG);
        if (url === 'https://old.example/b.gif') return new Response(GIF);
        if (url === 'https://old.example/gone.png') return new Response('', { status: 404 });
        return new Response('{}');
    };
    const { uploaded, failed } = await uploadAll([
        { path: PATH(1), source: 'https://old.example/a.png' },
        { path: PATH(2), source: 'https://old.example/b.gif' },
        { path: PATH(3), source: 'https://old.example/gone.png' },
        { path: '../escape.png', source: 'https://old.example/a.png' },
    ], { url: 'https://base.example', key: 'k', fetcher });
    assert.equal(uploaded, 1);
    assert.deepEqual(failed.map((f) => f.reason), ['not a PNG, JPEG or WebP', 'download failed (404)', 'unexpected path']);
    const upload = calls.find((c) => c.init.method === 'POST');
    assert.equal(upload.url, `https://base.example/storage/v1/object/apply/${PATH(1)}`);
    assert.equal(upload.init.headers['Content-Type'], 'image/png');
    assert.equal(upload.init.headers['x-upsert'], 'true');
});
