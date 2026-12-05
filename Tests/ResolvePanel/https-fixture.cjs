'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const { spawn } = require('node:child_process');
const { createHash, X509Certificate } = require('node:crypto');
const { HostedLibrary } = require('../../Integrations/Resolve/hosted');
const workflow = require('../../Integrations/Resolve/workflow');

async function main() {
    const input = JSON.parse(await fs.readFile(process.argv[2], 'utf8'));
    const projectPath = '/v1/p/' + input.project;
    const clipPath = projectPath + '/assets/' + input.asset;
    const panelRoute = projectPath + '/resolve-panel';
    const call = (route, { cookie, token, method = 'GET', body, headers = {} } = {}) =>
        fetch(input.origin + route, {
            method,
            signal: AbortSignal.timeout(10_000),
            headers: {
                'X-StradaXR': '1',
                ...(body ? { 'Content-Type': 'application/json' } : {}),
                ...(cookie ? { Cookie: cookie } : {}),
                ...(token ? { Authorization: 'Bearer ' + token } : {}),
                ...headers,
            },
            body: body && JSON.stringify(body),
        });
    async function login(email) {
        const request = await call('/v1/auth/request-code', { method: 'POST', body: { email } });
        assert.equal(request.status, 200, 'Email code request');
        const { challenge } = await request.json();
        const delivery = JSON.parse(await fs.readFile(input.outbox, 'utf8'));
        assert.equal(delivery.email, email);
        const confirmation = await call('/v1/auth/verify-code', {
            method: 'POST', body: { challenge, code: delivery.code },
        });
        assert.equal(confirmation.status, 200, 'Email code confirmation');
        const cookie = confirmation.headers.get('set-cookie');
        assert.match(cookie, /^sx=.+;.+HttpOnly.+Secure/);
        return cookie.split(';')[0];
    }
    async function pair(cookie) {
        const response = await call(panelRoute, { method: 'POST', cookie });
        assert.equal(response.status, 200, 'Editor pairing');
        return panelLink((await response.json()).link);
    }
    function panelLink(link) {
        const parsed = new URL(link);
        assert.equal(parsed.origin, input.origin);
        assert.equal(parsed.pathname, '/join');
        return { link, token: parsed.hash.slice(1) };
    }
    async function pairInChrome(editor, viewer) {
        const { chromium } = require(process.env.SAM_RESOLVE_HTTPS_PLAYWRIGHT);
        const certificate = new X509Certificate(await fs.readFile(process.env.NODE_EXTRA_CA_CERTS));
        const spki = certificate.publicKey.export({ type: 'spki', format: 'der' });
        const pin = createHash('sha256').update(spki).digest('base64');
        const browser = await chromium.launch({
            executablePath: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
            headless: true,
            args: ['--ignore-certificate-errors-spki-list=' + pin],
        });
        try {
            async function projectInBrowser(cookie) {
                const context = await browser.newContext({ viewport: { width: 1440, height: 860 } });
                await context.addCookies([{ name: 'sx', value: cookie.slice(3), url: input.origin,
                    httpOnly: true, secure: true, sameSite: 'Strict' }]);
                await context.addInitScript(() => {
                    Object.defineProperty(navigator, 'clipboard', {
                        value: { writeText: () => Promise.reject(new Error('Use selection in the fixture')) },
                    });
                });
                const page = await context.newPage();
                await page.route('**/*', route => new URL(route.request().url()).origin === input.origin ?
                    route.continue() : route.abort());
                await page.goto(input.origin + '/?view=clips&project=' + input.project);
                await page.locator('.workspace-context').getByRole('heading', { name: 'Review Fixture' }).waitFor({ timeout: 10_000 });
                return page;
            }
            const viewerPage = await projectInBrowser(viewer);
            assert.equal(await viewerPage.getByRole('button', { name: 'Connect Resolve Panel' }).count(), 0);
            const editorPage = await projectInBrowser(editor);
            await editorPage.getByRole('button', { name: 'Connect Resolve Panel' }).click({ timeout: 10_000 });
            const link = editorPage.getByRole('textbox', { name: 'Resolve panel connection link' });
            await link.waitFor({ timeout: 10_000 });
            const value = await link.inputValue();
            await editorPage.getByRole('button', { name: 'Copy Link' }).click();
            assert.equal(await link.evaluate(field => field === document.activeElement &&
                field.selectionStart === 0 && field.selectionEnd === field.value.length), true);
            await editorPage.getByRole('button', { name: 'Done' }).click();
            assert.equal(await link.count(), 0);
            console.log('Chrome fixture passed: viewer has no pairing action; editor can create and select the HTTPS link.');
            return panelLink(value);
        } finally {
            await browser.close();
        }
    }
    async function pairInWebKit(editor, viewer) {
        const cert = new X509Certificate(await fs.readFile(process.env.NODE_EXTRA_CA_CERTS));
        const link = await new Promise((resolve, reject) => {
            const child = spawn(process.env.SAM_RESOLVE_HTTPS_WEBKIT, [], { timeout: 30_000 });
            let output = '';
            child.stdout.setEncoding('utf8').on('data', part => { output += part; });
            child.stderr.pipe(process.stderr);
            child.on('error', reject);
            child.on('close', code => code === 0 ? resolve(output.trim()) : reject(new Error('WKWebView fixture failed')));
            child.stdin.end(JSON.stringify({
                origin: input.origin, project: input.project, editorCookie: editor, viewerCookie: viewer,
                certificate: cert.raw.toString('base64'),
            }));
        });
        console.log('WKWebView fixture passed: separate viewer and editor contexts and selectable HTTPS link.');
        return panelLink(link);
    }
    async function mark(cookie, label, seconds) {
        const query = new URLSearchParams({ label, seconds: String(seconds) }).toString().replace(/\+/g, '%20');
        const response = await call(clipPath + '/tags?' + query, { method: 'POST', cookie });
        assert.equal(response.status, 200, 'Save review tag from the account session');
        const tag = await response.json();
        assert.equal(tag.label, label);
        assert.equal(tag.startSeconds, seconds);
    }
    async function reviewFields(library, asset) {
        const detail = await library.assetDetails(asset.id, asset.sourceRevision);
        return {
            review: detail.review,
            notes: detail.asset.notes,
            rating: detail.asset.rating,
            markers: detail.markers,
            tags: detail.tags.filter(tag => tag.userEdited),
            frameRateNum: detail.asset.frameRateNum,
            frameRateDen: detail.asset.frameRateDen,
            durationFrames: detail.asset.durationFrames,
        };
    }

    assert.equal((await call(panelRoute, { method: 'POST' })).status, 401);
    const editor = await login(input.editorEmail);
    const editorMe = await call(projectPath + '/me', { cookie: editor }).then(response => response.json());
    assert.equal(editorMe.accountID, input.editorID);
    assert.equal(editorMe.canPairResolvePanel, true);
    await mark(editor, 'Edit in', 1.25);
    const review = await call(clipPath + '/review?field=take&value=good&previous=', { cookie: editor, method: 'POST' });
    assert.equal(review.status, 200);

    const viewer = await login(input.viewerEmail);
    const viewerMe = await call(projectPath + '/me', { cookie: viewer }).then(response => response.json());
    assert.equal(viewerMe.projectRole, 'viewer');
    assert.notEqual(viewerMe.canPairResolvePanel, true);
    assert.equal((await call(panelRoute, { cookie: viewer, method: 'POST' })).status, 403);
    assert.equal((await call(clipPath + '/tags?label=Viewer&seconds=0', { cookie: viewer, method: 'POST' })).status, 403);

    const chrome = process.env.SAM_RESOLVE_HTTPS_PLAYWRIGHT ? await pairInChrome(editor, viewer) : null;
    const native = process.env.SAM_RESOLVE_HTTPS_WEBKIT ? await pairInWebKit(editor, viewer) : null;
    const first = native ?? chrome ?? await pair(editor);
    if (native && chrome) {
        assert.deepEqual(await (await HostedLibrary.connect(chrome.link)).profile(),
                         { name: 'Review Fixture', canResolveOriginal: false });
    }
    const library = await HostedLibrary.connect(first.link);
    const opts = { token: first.token };
    const panelMe = await call('/v1/me', opts).then(response => response.json());
    assert.equal(panelMe.accountID, input.editorID);
    assert.equal(panelMe.projectID, input.project);
    assert.equal(panelMe.initials, editorMe.initials);
    assert.deepEqual(await library.profile(), { name: 'Review Fixture', canResolveOriginal: false });
    const otherPath = '/v1/p/' + input.otherProject + '/me';
    assert.equal((await call(otherPath, { cookie: editor })).status, 200, 'Editor can own another project');
    assert.equal((await call(otherPath, opts)).status, 403, 'Panel remains scoped to the selected project');
    assert.equal((await call(clipPath + '/resolve-original', opts)).status, 403);
    assert.equal((await call(clipPath + '/tags?label=Panel&seconds=0', { ...opts, method: 'POST' })).status, 403);
    assert.equal((await call(panelRoute, { ...opts, method: 'POST' })).status, 403, 'Panel cannot issue another credential');

    const asset = (await library.list()).get(input.asset);
    assert.ok(asset?.proxy, 'Paired editor sees the authorized proxy');
    const file = await library.download(asset, input.cache);
    const bytes = await fs.readFile(file);
    assert.equal(createHash('sha256').update(bytes).digest('hex'), input.proxySHA);
    const range = await library.media(asset, { headers: { Range: 'bytes=0-255' } });
    assert.equal(range.status, 206);
    assert.deepEqual(Buffer.from(await range.arrayBuffer()), bytes.subarray(0, 256));

    // Only the Resolve SDK boundary is simulated. These are the panel's actual import and sync functions.
    const nativeMarker = { color: 'Blue', name: 'Existing cut', note: '', duration: 1, customData: '' };
    const markers = { 3: nativeMarker };
    const metadata = {};
    const item = {
        GetUniqueId: () => 'test-resolve-media-pool-item',
        GetClipProperty: property => property === 'File Path' ? file : undefined,
        GetMarkers: () => ({ ...markers }),
        AddMarker: (frame, color, name, note, duration, customData) => {
            if (Object.hasOwn(markers, frame)) return false;
            markers[frame] = { color, name, note, duration, customData };
            return true;
        },
        GetThirdPartyMetadata: key => key ? metadata[key] : { ...metadata },
        SetThirdPartyMetadata: data => { Object.assign(metadata, data); return true; },
    };
    const folder = {};
    const pool = {
        SetCurrentFolder: chosen => chosen === folder,
        ImportMedia: files => { assert.deepEqual(files, [file]); return [item]; },
    };
    const binding = await workflow.importProxy(pool, {
        assetID: asset.id,
        originalFingerprint: asset.sourceRevision,
        proxyPath: file,
        remoteProxyID: asset.proxy.id,
        studioScope: library.cacheID,
        samProjectID: library.projectID,
    }, library.origin, () => {}, folder);
    assert.equal(binding.record.samProjectID, input.project);
    const initial = await reviewFields(library, asset);
    assert.equal((await workflow.syncGrooming(binding, initial)).conflicts, 0);
    assert.equal(markers[30].name, 'Edit in');
    assert.equal(markers[30].color, 'Cyan');
    assert.equal(markers[1].name, 'S.A.M. · Good take');
    await mark(editor, 'Edit out', 2.5);
    const updated = await reviewFields(library, asset);
    assert.equal((await workflow.syncGrooming(binding, updated)).conflicts, 0);
    assert.equal(markers[60].name, 'Edit out');
    assert.equal(markers[30].name, 'Edit in');
    assert.deepEqual(markers[3], nativeMarker);

    const second = await login(input.secondEmail);
    const secondPair = await pair(second);
    const secondLibrary = await HostedLibrary.connect(secondPair.link);
    const secondMe = await call('/v1/me', { token: secondPair.token }).then(response => response.json());
    assert.equal(secondMe.accountID, input.secondID);
    assert.notEqual(secondLibrary.cacheID, library.cacheID);
    assert.equal((await secondLibrary.list()).get(input.asset)?.id, input.asset);
    assert.equal((await call('/v1/session/end', { cookie: editor, method: 'POST' })).status, 200);
    assert.equal((await call('/v1/me', opts)).status, 401, 'Parent sign-out revokes the panel');
    assert.equal((await secondLibrary.list()).get(input.asset)?.id, input.asset);

    const owner = await login(input.ownerEmail);
    const revoke = await call('/v1/account/revoke-member', {
        cookie: owner, method: 'POST', body: { project: input.project, member: input.secondID },
    });
    assert.equal(revoke.status, 200);
    assert.equal((await call(projectPath + '/assets', { token: secondPair.token })).status, 403);

    const exportDirectory = process.env.SAM_RESOLVE_HTTPS_RESULT_DIR;
    if (exportDirectory) {
        const path = require('node:path');
        const exported = path.join(exportDirectory, 'FixtureProxy.mp4');
        await fs.copyFile(file, exported);
        const data = { proxy: exported, assetID: asset.id, expectedMarkers: [30, 60], initial, updated };
        await fs.writeFile(path.join(exportDirectory, 'FixtureGrooming.json'), JSON.stringify(data, null, 2));
    }

    console.log('HTTPS fixture passed: email sign-in, two editor pairings, authorized tags and proxy bytes, exact Resolve marker frames, later sync, sign-out, and membership revocation.');
}

main().catch(error => {
    console.error(error);
    process.exitCode = 1;
});
