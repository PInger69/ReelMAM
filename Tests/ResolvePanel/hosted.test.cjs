'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { createHash, randomUUID } = require('node:crypto');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { HostedLibrary, sameSource } = require('../../Integrations/Resolve/hosted');
const workflow = require('../../Integrations/Resolve/workflow');

const invite = 'https://studio.example/join#sxr_' + 'a'.repeat(43);
const projectID = randomUUID();
const scope = '/v1/p/' + projectID + '/';
const localLink = invite.replace('https://studio.example', 'http://localhost:63038');
function scopedLibrary(request) {
    return new HostedLibrary({ origin: 'https://studio.example', projectID, request });
}
function asset() {
    const id = randomUUID();
    const sourceRevision = 'sr1-' + createHash('sha256').update(id + '\nsource-fingerprint').digest('hex');
    return { id, sourceRevision, fileName: 'A001.mov', proxy: { id: randomUUID(), fileName: 'A001.mov' } };
}

test('pairing validates the project and requests only scoped catalog pages', async () => {
    const clips = [asset(), asset()];
    const calls = [];
    const library = await HostedLibrary.connect(invite, 'ab', (url, options) => {
        assert.equal(new URL(url).origin, 'https://studio.example');
        assert.equal(options.redirect, 'error');
        assert.equal(options.headers.Authorization, 'Bearer ' + new URL(invite).hash.slice(1));
        const route = new URL(url);
        calls.push(route.pathname);
        if (route.pathname === '/v1/me') return Response.json({ initials: null, projectID });
        if (route.pathname === '/v1/me/initials') {
            assert.equal(options.method, 'POST');
            assert.equal(options.headers['X-StradaXR'], '1');
            assert.equal(route.searchParams.get('value'), 'AB');
            return Response.json({ initials: 'AB' });
        }
        if (route.pathname === scope + 'me') return Response.json({ projectID, projectName: 'Approved project' });
        assert.equal(route.pathname, scope + 'assets');
        return Response.json({ items: [clips[Number(route.searchParams.get('offset'))]], total: 2 });
    });
    assert.equal((await library.list()).size, 2);
    assert.equal(calls.length, 5);
});

test('global grants and unconfirmed projects cannot pair', async () => {
    await assert.rejects(HostedLibrary.connect(invite, 'ab', url => {
        assert.equal(new URL(url).pathname, '/v1/me');
        return Response.json({ initials: 'AB' });
    }), /specific S.A.M. project/);
    await assert.rejects(HostedLibrary.connect(invite, 'ab', url => {
        if (new URL(url).pathname === '/v1/me') return Response.json({ initials: 'AB', projectID });
        assert.equal(new URL(url).pathname, scope + 'me');
        return Response.json({ projectID: randomUUID(), projectName: 'Wrong project' });
    }), /verify the paired project/);
});

test('only an explicit localhost pairing can request a verified original', async () => {
    const a = asset();
    for (const link of [invite.replace('https:', 'http:'), localLink.replace('localhost:', '127.0.0.1:'),
        localLink.replace(':63038', ''), localLink.replace('localhost:', 'localhost.:'),
        localLink.replace('localhost:', 'localhost.evil:')]) {
        await assert.rejects(HostedLibrary.connect(link, 'ab', () => assert.fail()), /connection link/);
    }
    const browser = await HostedLibrary.connect(localLink, '', url => {
        const route = new URL(url);
        if (route.pathname === '/v1/me') return Response.json({ projectID, initials: 'AB' });
        if (route.pathname === scope + 'me') return Response.json({ projectID, projectName: 'Approved project', canResolveOriginal: true });
        assert.equal(route.pathname, scope + 'assets/' + a.id + '/resolve-original');
        assert.equal(route.searchParams.get('revision'), a.sourceRevision);
        return Response.json({ assetID: a.id, sourceRevision: a.sourceRevision, sourcePath: '/studio/A001.braw' });
    });
    assert.equal((await browser.profile()).canResolveOriginal, true);
    assert.equal((await browser.original(a.id, a.sourceRevision)).sourcePath, '/studio/A001.braw');
    const remote = scopedLibrary(() => assert.fail());
    await assert.rejects(remote.original(a.id, a.sourceRevision), /authorized S.A.M. host/);
});

test('interrupted transfers resume by served ETag, reused copies stay pinned, and revoked invites cannot download', async t => {
    const a = asset();
    const root = await fs.mkdtemp(path.join(os.tmpdir(), 'strada-home-'));
    t.after(() => fs.rm(root, { force: true, recursive: true }));
    let gets = 0, revoked = false, etag = '"marked-1"', changedSource = false;
    const library = scopedLibrary((route, options) => {
        assert.equal(route, 'p/' + projectID + '/proxies/' + a.proxy.id);
        if (revoked) return new Response(null, { status: 401 });
        const headers = { ETag: etag, 'Content-Length': '6', 'X-Strada-Asset': a.id,
            'X-Strada-Source-Revision': changedSource ? 'different' : a.sourceRevision };
        if (options.method === 'HEAD') return new Response(null, { headers });
        gets++;
        if (gets === 1) return new Response('abc', { headers });
        if (gets === 2) {
            assert.equal(options.headers.Range, 'bytes=3-');
            assert.equal(options.headers['If-Range'], etag);
            return new Response('def', { status: 206, headers: { ...headers, 'Content-Length': '3', 'Content-Range': 'bytes 3-5/6' } });
        }
        return new Response('UVWXYZ', { headers });
    });
    await assert.rejects(library.download(a, root), /resume/);
    const first = await library.download(a, root);
    assert.equal(await fs.readFile(first, 'utf8'), 'abcdef');
    assert.equal(await library.download(a, root), first);
    assert.equal(gets, 2);
    etag = '"marked-2"';
    const next = await library.download(a, root);
    assert.notEqual(next, first);
    assert.equal(await fs.readFile(first, 'utf8'), 'abcdef');
    assert.equal(await fs.readFile(next, 'utf8'), 'UVWXYZ');
    changedSource = true;
    await assert.rejects(library.download(a, root), /identity/);
    revoked = true;
    await assert.rejects(library.download(a, root), /revoked/);
});

test('a returned remote project can finish with only the original at the studio', async () => {
    const a = asset();
    const record = { assetID: a.id, fingerprint: a.sourceRevision, remoteProxyID: a.proxy.id,
        proxyPath: '/offline-home-cache/A001.mov', catalogPath: 'https://studio.example' };
    const original = '/studio/Camera A/A001.mov';
    let current = record.proxyPath;
    const item = { GetClipProperty: () => current, ReplaceClip: p => { current = p; return true; },
        SetThirdPartyMetadata: () => true, LinkProxyMedia: () => assert.fail('Remote proxy is offline') };
    assert.ok(sameSource(record, 'source-fingerprint'));
    assert.ok(!sameSource(record, 'changed-fingerprint'));
    await workflow.reconnect({ id: 'item', item, record }, original, () => {});
    assert.equal(current, original);
});

test('one preview request waits for the studio check and keeps the requested byte range', async () => {
    const clip = asset();
    let calls = 0;
    const library = scopedLibrary((route, options) => {
        assert.equal(route, 'p/' + projectID + '/proxies/' + clip.proxy.id);
        assert.equal(options.headers.Range, 'bytes=0-3');
        if (++calls === 1) return new Response(null, { status: 202, headers: { 'Retry-After': '1' } });
        return new Response('HEVC', { status: 206, headers: { 'X-Strada-Asset': clip.id,
            'X-Strada-Source-Revision': clip.sourceRevision } });
    });
    assert.equal(await (await library.media(clip, { headers: { Range: 'bytes=0-3' } })).text(), 'HEVC');
    assert.equal(calls, 2);
});

test('proxy identifiers may be UUIDs or project ingest digests', () => {
    const { proxyID } = require('../../Integrations/Resolve/hosted');
    assert.equal(proxyID.test(require('node:crypto').randomUUID()), true);
    assert.equal(proxyID.test('a'.repeat(64)), true);
    for (const bad of ['a'.repeat(63), '../' + 'a'.repeat(61), undefined, null]) assert.equal(proxyID.test(bad), false);
});
