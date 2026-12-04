'use strict';

const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { readFileSync } = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

test('Resolve IPC exposes only media from the active S.A.M. pairing', async () => {
    const main = require.resolve('../../Integrations/Resolve/main');
    const handlers = new Map();
    const frame = { setWindowOpenHandler() {}, on() {} };
    const projectID = randomUUID(), assetID = randomUUID();
    const proxy = { id: randomUUID(), fileName: 'Clip.mov' };
    const asset = { id: assetID, fileName: 'Clip.mov', sourceRevision: 'sr1-' + 'c'.repeat(64), proxy };
    const root = { GetClipList: () => [], GetSubFolderList: () => [] };
    const pool = { GetRootFolder: () => root, GetCurrentFolder: () => assert.fail('Unexpected import') };
    const project = { GetUniqueId: () => 'Resolve project ID', GetName: () => 'Editorial', GetMediaPool: () => pool };
    let mediaAllowed = true;
    const electron = {
        app: { getPath: () => '/no-panel-fixture-state', whenReady: () => Promise.resolve(), on() {} },
        BrowserWindow: class { webContents = frame; loadFile() {} },
        protocol: { registerSchemesAsPrivileged() {}, handle() {} },
        ipcMain: { handle: (name, handler) => handlers.set(name, handler) },
        net: { fetch(url) {
            const route = new URL(url).pathname;
            if (route === '/v1/me') return Response.json({ projectID, initials: 'AB' });
            assert.ok(route.startsWith('/v1/p/' + projectID + '/'));
            if (route.endsWith('/me')) return Response.json({ projectID, projectName: 'Authorized bins' });
            if (route.endsWith('/assets')) return Response.json({ items: [asset], total: 1 });
            if (route.endsWith('/resolve-sequences')) return Response.json({ sequences: [] });
            assert.ok(route.endsWith('/proxies/' + proxy.id));
            assert.equal(mediaAllowed, false);
            return new Response(null, { status: 403 });
        } },
    };
    const integration = { Initialize: () => true, GetResolve: () => ({
        GetProjectManager: () => ({ GetCurrentProject: () => project }),
    }) };
    const localRequire = createRequire(main);
    vm.runInNewContext(readFileSync(main, 'utf8'), {
        require: name => name === 'electron' ? electron : name === './WorkflowIntegration.node' ? integration : localRequire(name),
        __dirname: path.dirname(main), Response, Headers,
    });
    await Promise.resolve();

    for (const legacy of ['catalog', 'batch', 'all', 'showBin']) assert.equal(handlers.has(legacy), false);
    const invoke = (name, ...args) => handlers.get(name)({ sender: frame }, ...args);
    assert.equal((await invoke('list')).rows.length, 0);
    await assert.rejects(invoke('preview', assetID), /Connect to S.A.M./);
    const connected = await invoke('join', 'http://localhost:63038/join#sxr_' + 'x'.repeat(43), '');
    assert.equal(connected.samProjectID, projectID);
    assert.equal(connected.rows[0].id, assetID);
    assert.equal(connected.rows[0].proxyReady, true);
    await assert.rejects(invoke('import', ['/Volumes/Uncatalogued.mov']), /Select up to 500 clips/);
    assert.match(await invoke('import', [randomUUID()]), /unavailable in the connected/);
    mediaAllowed = false;
    await assert.rejects(invoke('preview', assetID), /does not have access/);
    await invoke('leave');
    await assert.rejects(invoke('preview', assetID), /Connect to S.A.M./);
});
