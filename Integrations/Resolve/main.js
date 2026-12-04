'use strict';

const { app, BrowserWindow, dialog, ipcMain, net, protocol } = require('electron');
const fs = require('node:fs');
const path = require('node:path');
const { createHash, randomUUID } = require('node:crypto');
const integration = require('./WorkflowIntegration.node');
const workflow = require('./workflow');
const { HostedLibrary, proxyID, sameSource, uuid } = require('./hosted');
const { assembleCuts } = require('./assemble');
const { exportTimeline } = require('./timeline');

protocol.registerSchemesAsPrivileged([{ scheme: 'strada-preview', privileges: {
    standard: true, secure: true, stream: true, supportFetchAPI: true,
} }]);

const pluginID = 'com.stradaxr.resolve.ingest';
const stateDir = path.join(app.getPath('appData'), pluginID);
let win, resolve, snapshot, hosted, preview;
let busy = false;

function loadBindings(filename) {
    try { return JSON.parse(fs.readFileSync(path.join(stateDir, filename), 'utf8')); }
    catch (error) { if (error.code === 'ENOENT') return {}; throw error; }
}

function saveBindings(filename, bindings) {
    fs.mkdirSync(stateDir, { recursive: true });
    const target = path.join(stateDir, filename);
    const temp = target + '.' + process.pid + '.tmp';
    fs.writeFileSync(temp, JSON.stringify(bindings), { mode: 0o600 });
    fs.renameSync(temp, target);
}

async function projectContext() {
    if (!resolve) {
        if (!await integration.Initialize(pluginID)) throw Error('Open this panel from DaVinci Resolve Studio.');
        resolve = await integration.GetResolve();
    }
    const manager = await resolve.GetProjectManager();
    const project = await manager.GetCurrentProject();
    if (!project) throw Error('Open a Resolve project and refresh.');
    const id = await project.GetUniqueId();
    if (!id) throw Error('Resolve could not identify the active project.');
    const filename = createHash('sha256').update(id).digest('hex') + '.json';
    return { id, project, name: await project.GetName(), pool: await project.GetMediaPool(), filename };
}

async function ensureProject(id) {
    if ((await projectContext()).id !== id) throw Error('The active Resolve project changed. Refresh the panel.');
}

function bindingMatches(record, library, asset) {
    return Boolean(asset && record.samProjectID === library.projectID && proxyID.test(record.remoteProxyID) &&
        record.assetID === asset.id && sameSource(record, asset.sourceRevision));
}

async function projectBindings(ctx) {
    return workflow.bindingsFor(await workflow.indexItems(ctx.pool), loadBindings(ctx.filename));
}

function authorizedBindings(records, current) {
    return records.filter(({ record }) => bindingMatches(record, current.library, current.clips.get(record.assetID)));
}

async function applyGrooming(binding, current, asset) {
    const detail = await current.library.assetDetails(asset.id, asset.sourceRevision);
    const fields = { review: detail.review, notes: detail.asset.notes, rating: detail.asset.rating,
        markers: detail.markers, tags: detail.tags?.filter(tag => tag.userEdited),
        frameRateNum: detail.asset.frameRateNum, frameRateDen: detail.asset.frameRateDen,
        durationFrames: detail.asset.durationFrames };
    await ensureProject(current.projectID);
    return workflow.syncGrooming(binding, fields);
}

function cueStatus(conflicts) {
    return conflicts ? ' · ' + conflicts + ' cue(s) retained as metadata because Resolve could not add them at their source frames' : '';
}

async function refresh() {
    snapshot = null;
    const ctx = await projectContext();
    const state = { project: ctx.name, projectID: ctx.id, hosted: false, rows: [], sequences: [],
        samProject: '', samProjectID: '', canResolveOriginal: false, projects: [] };
    if (!hosted) return state;
    const profile = await hosted.profile();
    const [clips, records, sequences] = await Promise.all([
        hosted.list(), projectBindings(ctx), hosted.sequences(),
    ]);
    await ensureProject(ctx.id);
    const context = { projectID: ctx.id, library: hosted, clips, canResolveOriginal: profile.canResolveOriginal,
        sequenceIDs: new Set(sequences.map(sequence => sequence.id)) };
    const imported = new Set(authorizedBindings(records, context).map(({ record }) => record.assetID));
    snapshot = context;
    return { ...state, hosted: true, samProject: profile.name, samProjectID: hosted.projectID,
        canResolveOriginal: profile.canResolveOriginal, sequences,
        projects: [{ id: hosted.projectID, name: profile.name }],
        rows: [...clips.values()].filter(asset => asset.proxy || imported.has(asset.id)).map(asset => ({
            id: asset.id, name: asset.fileName, detail: [asset.reelName, asset.startTimecode].filter(Boolean).join(' · '),
            review: workflow.reviewLabels(asset.review), imported: imported.has(asset.id), proxyReady: Boolean(asset.proxy),
        })),
    };
}

function selectedContext(projectID) {
    if (!snapshot || snapshot.library !== hosted || snapshot.projectID !== projectID) {
        throw Error('Connect to S.A.M. and refresh the active Resolve project.');
    }
    return snapshot;
}

async function perform(kind, ids) {
    if (!Array.isArray(ids) || !ids.length || ids.length > 500 || !ids.every(id => typeof id === 'string' && uuid.test(id))) {
        throw Error('Select up to 500 clips from the S.A.M. project.');
    }
    const ctx = await projectContext();
    const current = selectedContext(ctx.id);
    const originals = kind === 'reconnect' || kind === 'verifyOriginal';
    if (originals && !current.canResolveOriginal) throw Error('Connect to the authorized S.A.M. host to verify originals.');
    const saved = loadBindings(ctx.filename);
    const records = authorizedBindings(await workflow.bindingsFor(await workflow.indexItems(ctx.pool), saved), current);
    const remember = (id, record) => { saved[id] = { ...record }; saveBindings(ctx.filename, saved); };
    const results = [];
    for (const id of new Set(ids)) {
        const asset = current.clips.get(id);
        if (!asset) {
            results.push('This clip is unavailable in the connected S.A.M. project.');
            continue;
        }
        const bindings = records.filter(({ record }) => record.assetID === id);
        try {
            await ensureProject(ctx.id);
            let conflicts = 0;
            if (kind === 'import' && !bindings.length) {
                if (!asset.proxy) throw Error('The project’s verified proxy is offline.');
                const folder = await ctx.pool.GetCurrentFolder();
                if (!folder) throw Error('Select a destination bin in Resolve.');
                const proxyPath = await current.library.download(asset, path.join(app.getPath('videos'), 'StradaXR Editorial Proxies'));
                await current.library.assetDetails(id, asset.sourceRevision);
                await ensureProject(ctx.id);
                const clip = { assetID: id, originalFingerprint: asset.sourceRevision, proxyPath,
                    remoteProxyID: asset.proxy.id, studioScope: current.library.cacheID, samProjectID: current.library.projectID };
                const binding = await workflow.importProxy(ctx.pool, clip, current.library.origin, remember, folder);
                conflicts += (await applyGrooming(binding, current, asset)).conflicts;
                results.push(asset.fileName + ' — proxy imported' + cueStatus(conflicts));
                continue;
            }
            if (!bindings.length) throw Error('Import this proxy first.');
            if (originals) {
                const original = await current.library.original(id, asset.sourceRevision);
                if (kind === 'verifyOriginal') {
                    results.push(asset.fileName + ' — original verified · ' + original.startTimecode +
                        ' · ' + original.durationFrames + ' frames · ' + original.audioChannels + ' audio channels');
                    continue;
                }
                await ensureProject(ctx.id);
                for (const binding of bindings) {
                    await workflow.reconnect(binding, original.sourcePath, remember);
                    conflicts += (await applyGrooming(binding, current, asset)).conflicts;
                }
                results.push(asset.fileName + ' — original connected' + cueStatus(conflicts));
                continue;
            }
            for (const binding of bindings) conflicts += (await applyGrooming(binding, current, asset)).conflicts;
            results.push(asset.fileName + ' — review synced' + cueStatus(conflicts));
        } catch (error) { results.push(asset.fileName + ' — ' + error.message); }
    }
    return results.join('\n');
}

async function buildSavedCut(sequenceID) {
    const ctx = await projectContext();
    const current = selectedContext(ctx.id);
    if (!current.sequenceIDs.has(sequenceID)) throw Error('Choose a saved cut in the connected S.A.M. project.');
    const sequence = await current.library.sequences(sequenceID);
    if (!sequence.cuts.length) throw Error('Add clips to the saved cut in S.A.M. first.');
    const references = new Map(sequence.cuts.map(cut => [cut.assetID, cut]));
    const getRecords = async () => authorizedBindings(await projectBindings(ctx), current);
    function selectBinding(records, cut) {
        const matches = records.filter(({ record }) => record.assetID === cut.assetID && sameSource(record, cut.sourceRevision));
        if (matches.length > 1) throw Error('A saved cut has more than one matching Media Pool item.');
        return matches[0];
    }
    let records = await getRecords();
    const missing = [];
    for (const cut of references.values()) {
        const asset = current.clips.get(cut.assetID);
        if (!asset || asset.sourceRevision !== cut.sourceRevision) {
            throw Error('A saved cut uses media outside the selected project or an older source revision.');
        }
        if (selectBinding(records, cut)) continue;
        if (!asset.proxy) throw Error('A saved cut needs a verified S.A.M. proxy.');
        missing.push(asset.id);
    }
    let importReport;
    if (missing.length) {
        importReport = await perform('import', missing);
        records = await getRecords();
    }
    const bindings = new Map();
    let conflicts = 0;
    for (const cut of references.values()) {
        const binding = selectBinding(records, cut);
        if (!binding) throw Error(importReport || 'A source could not be imported.');
        const activePath = await binding.item.GetClipProperty('File Path');
        if (![binding.record.proxyPath, binding.record.originalPath].some(file => workflow.sameFile(file, activePath))) {
            throw Error('One Media Pool item changed outside S.A.M. Verify its source.');
        }
        conflicts += (await applyGrooming(binding, current, current.clips.get(cut.assetID))).conflicts;
        bindings.set(cut.assetID, binding);
    }
    const result = await assembleCuts({
        project: ctx.project, pool: ctx.pool, sequence, bindings, ensureActive: () => ensureProject(ctx.id)
    });
    return 'Created ' + result.name + ' with ' + result.cuts + ' verified cuts' + cueStatus(conflicts) + '.';
}

async function preferMedia(mode) {
    if (!['0', '1'].includes(mode)) throw Error('Choose originals or proxies.');
    const ctx = await projectContext();
    const current = selectedContext(ctx.id);
    await current.library.profile();
    await ensureProject(ctx.id);
    const changed = await ctx.project.SetSettings({ perfProxyMediaMode: mode });
    const settings = await ctx.project.GetSettings();
    if (!changed || String(settings.perfProxyMediaMode) !== mode) {
        throw Error('Resolve did not confirm the project playback setting.');
    }
    return mode === '0' ? 'Resolve now prefers originals. Reconnect originals for proxy-only clips.'
        : 'Resolve now prefers linked proxies when available.';
}

function handle(channel, fn) {
    ipcMain.handle(channel, async (event, ...args) => {
        if (event.sender !== win.webContents || busy) throw Error('Another panel operation is running.');
        busy = true;
        try { return await fn(...args); } finally { busy = false; }
    });
}

app.whenReady().then(() => {
    protocol.handle('strada-preview', async request => {
        const active = preview;
        if (!active || request.url !== active.url || active.library !== hosted) return new Response(null, { status: 404 });
        try {
            const range = request.headers.get('range');
            const media = await active.library.media(active.asset, { headers: range ? { Range: range } : {}, signal: request.signal });
            const headers = new Headers();
            for (const name of ['content-type', 'content-length', 'content-range', 'accept-ranges', 'etag']) {
                if (media.headers.has(name)) headers.set(name, media.headers.get(name));
            }
            headers.set('cache-control', 'no-store');
            return new Response(media.body, { status: media.status, headers });
        } catch { return new Response(null, { status: 503 }); }
    });
    win = new BrowserWindow({ width: 760, height: 560, title: 'S.A.M.',
        webPreferences: { sandbox: true, contextIsolation: true, nodeIntegration: false,
            preload: path.join(__dirname, 'preload.js') } });
    win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
    win.webContents.on('will-navigate', event => event.preventDefault());
    handle('list', refresh);
    handle('join', async (invite, initials) => {
        const candidate = await HostedLibrary.connect(invite, initials, (url, options) => net.fetch(url, options));
        hosted = candidate; preview = null;
        try { return await refresh(); }
        catch (error) { hosted = null; throw error; }
    });
    handle('leave', () => { hosted = null; preview = null; return refresh(); });
    handle('preview', async id => {
        const ctx = await projectContext();
        const current = selectedContext(ctx.id);
        const asset = current.clips.get(id);
        if (!asset?.proxy) throw Error('Select a proxy in the connected S.A.M. project.');
        await current.library.media(asset, { method: 'HEAD' });
        preview = { url: 'strada-preview://media/' + randomUUID(), asset, library: current.library };
        return preview.url;
    });
    handle('import', ids => perform('import', ids));
    handle('reconnect', ids => perform('reconnect', ids));
    handle('verifyOriginal', ids => perform('verifyOriginal', ids));
    handle('syncReview', ids => perform('syncReview', ids));
    handle('buildCut', buildSavedCut);
    handle('preferMedia', preferMedia);
    handle('exportCut', async () => {
        const ctx = await projectContext();
        const current = selectedContext(ctx.id);
        const choice = await dialog.showOpenDialog(win, { properties: ['openDirectory', 'createDirectory'] });
        if (choice.canceled) return '';
        await current.library.profile();
        const clips = await current.library.list();
        await ensureProject(ctx.id);
        const records = authorizedBindings(await projectBindings(ctx), { ...current, clips });
        for (const binding of records) binding.review = clips.get(binding.record.assetID).review;
        const result = await exportTimeline({ resolve, project: ctx.project, outputDirectory: choice.filePaths[0], records });
        return 'Saved ' + result.boundClips + ' S.A.M. clip links with the Resolve timeline to ' + result.directory;
    });
    win.loadFile(path.join(__dirname, 'index.html'));
});
app.on('window-all-closed', () => app.quit());
app.on('will-quit', () => { if (resolve) integration.CleanUp(); });
