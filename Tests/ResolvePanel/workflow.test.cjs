const test = require('node:test');
const assert = require('node:assert/strict');
const { reconnect, syncReview, syncGrooming, reviewLabels, importOriginalWithProxy, bindingsFor } = require('../../Integrations/Resolve/workflow');

function fixture(initialPath) {
    const proxy = '/Editorial/Take.mov';
    const original = '/Finishing/Take.mov';
    let current = initialPath || proxy;
    let replacements = 0;
    let linkOK = false;
    let attached = '';
    const binding = {
        id: 'clip', record: { proxyPath: proxy },
        item: {
            GetClipProperty: key => key === 'File Path' ? current : attached,
            ReplaceClip: p => { replacements++; current = p; return true; },
            SetThirdPartyMetadata: () => true,
            LinkProxyMedia: p => {
                assert.equal(p, proxy);
                if (linkOK) attached = p;
                return linkOK;
            },
        },
    };
    return { binding, original, replacements: () => replacements, allowLink: () => { linkOK = true; } };
}

test('a retry finishes attaching the proxy without replacing the clip a second time', async () => {
    const f = fixture();
    const remembered = [];
    const remember = (id, record) => remembered.push({ id, ...record });
    await assert.rejects(reconnect(f.binding, f.original, remember), /Original connected/);
    assert.equal(remembered.at(-1).originalPath, f.original);
    f.allowLink();
    await reconnect(f.binding, f.original, remember);
    assert.equal(f.replacements(), 1);
});

test('native full-resolution link verifies the existing clip ID and attached proxy', async () => {
    const f = fixture();
    const { item, record, id } = f.binding;
    const read = item.GetClipProperty;
    let source = record.proxyPath;
    item.GetClipProperty = key => key === 'File Path' ? source : read(key);
    const originalLink = item.LinkProxyMedia;
    item.LinkFullResolutionMedia = p => { source = p; return originalLink(record.proxyPath); };
    item.LinkProxyMedia = () => assert.fail('Native link already attached the proxy');
    item.GetUniqueId = () => id;
    f.allowLink();
    await reconnect(f.binding, f.original, () => {});
    assert.equal(source, f.original);
    assert.equal(f.replacements(), 0);
});

test('a misleading native link result fails without replacing or reimporting the clip', async () => {
    const f = fixture();
    f.binding.item.LinkFullResolutionMedia = () => true;
    await assert.rejects(reconnect(f.binding, f.original, () => {}), /did not confirm the original path/);
    assert.equal(f.replacements(), 0);
});

test('reconnect rejects changed Resolve item IDs', async () => {
    const f = fixture();
    f.binding.item.GetUniqueId = () => 'different';
    await assert.rejects(reconnect(f.binding, f.original, () => {}), /changed the Media Pool item ID/);
});

test('a returned project can reconnect when the unavailable proxy prevents a native link', async () => {
    const f = fixture('/offline/Test-proxy.mov');
    f.binding.record.proxyPath = '/offline/Test-proxy.mov';
    f.binding.record.remoteProxyID = 'downloaded';
    f.binding.item.LinkFullResolutionMedia = () => false;
    const fallback = f.binding.item.ReplaceClip;
    f.binding.item.ReplaceClipPreserveSubClip = fallback;
    f.binding.item.ReplaceClip = () => assert.fail('Use Resolve’s extent-preserving fallback');
    await reconnect(f.binding, f.original, () => {});
    assert.equal(f.binding.record.originalPath, f.original);
    assert.equal(f.replacements(), 1);
});

test('native link rejection for an available proxy leaves the existing clip alone', async () => {
    const f = fixture(__filename);
    f.binding.record.proxyPath = __filename;
    f.binding.item.LinkFullResolutionMedia = () => false;
    await assert.rejects(reconnect(f.binding, f.original, () => {}), /rejected the full-resolution link/);
    assert.equal(f.replacements(), 0);
});

test('Resolve can load a binding from returned project metadata dictionaries', async () => {
    const record = { assetID: 'clip', fingerprint: 'original', proxyPath: '/Edit/Clip.mov',
        studioScope: 'studio-project', catalogPath: 'https://studio.example' };
    const item = { GetThirdPartyMetadata: key => {
        if (key) return undefined;
        return { 'com.stradaxr.mam.proxyBinding.v1': JSON.stringify(record) };
    } };
    const results = await bindingsFor(new Map([['resolve-clip', item]]), {});
    assert.deepEqual(results, [{ id: 'resolve-clip', item, record }]);
});

test('source import attaches the verified proxy to one Media Pool item', async () => {
    const proxy = require.resolve('./hosted.test.cjs');
    const original = __filename;
    const folder = {};
    let attached = '';
    let saved;
    const item = {
        GetClipProperty: key => key === 'File Path' ? original : attached,
        GetUniqueId: () => 'cut',
        SetThirdPartyMetadata: data => {
            saved = JSON.parse(data['com.stradaxr.mam.proxyBinding.v1']);
            return true;
        },
        LinkProxyMedia: file => { attached = file; return true; },
    };
    const pool = {
        SetCurrentFolder: destination => destination === folder,
        ImportMedia: sources => { assert.deepEqual(sources, [original]); return [item]; },
    };
    const clip = { proxyPath: proxy, originalFingerprint: 'fingerprint', proxyID: 'proof', assetID: 'asset',
        studioScope: 'remote-project' };
    const result = await importOriginalWithProxy(pool, clip, original, 'catalog', () => {}, folder);
    assert.equal(attached, proxy);
    assert.equal(saved.originalPath, original);
    assert.equal(saved.proxyID, clip.proxyID);
    assert.equal(saved.studioScope, clip.studioScope);
    assert.equal(result.item, item);
});

test('S.A.M. markers are idempotent and independent from editor markers', async () => {
    const markers = { 1: { name: 'Editor note', color: 'Purple', note: 'Keep this' } };
    const editorMarker = markers[1];
    let additions = 0;
    const item = {
        GetMarkers: () => markers,
        AddMarker: (frame, color, name, note, duration, customData) => {
            if (markers[frame]) return false;
            markers[frame] = { color, name, note, duration, customData };
            additions++;
            return true;
        },
        DeleteMarkerByCustomData: customData => {
            const entry = Object.entries(markers).find(([, marker]) => marker.customData === customData);
            if (!entry) return false;
            delete markers[entry[0]];
            return true;
        },
    };
    const review = { take: 'good', footage: 'broll', usage: 'use', priority: 'high' };
    assert.deepEqual(reviewLabels(review), ['Good take', 'Use', 'B-roll', 'High priority']);
    const binding = { item };
    await syncReview(binding, review);
    assert.equal(markers[2].color, 'Green');
    assert.equal(markers[2].note, 'Good take · Use · B-roll · High priority');
    await syncReview(binding, review);
    assert.equal(additions, 1);
    await syncReview(binding, { take: 'bad' });
    assert.equal(markers[2].color, 'Red');
    await syncReview(binding, undefined);
    assert.equal(markers[2].color, 'Red');
    await syncReview(binding, { take: '', usage: '', footage: '', priority: '' });
    assert.deepEqual(markers, { 1: editorMarker });
});

test('clip grooming preserves exact cue offsets, durations, and editor-owned fields', async () => {
    const reviewInfo = 'com.stradaxr.mam.clipGrooming.v1';
    const editorCue = { color: 'Purple', name: 'Editor note', note: 'Keep this' };
    const markers = { 24: editorCue };
    const metadata = { 'My project field': 'Keep this too' };
    let metadataWrites = 0;
    let markerWrites = 0;
    const item = {
        GetThirdPartyMetadata: key => metadata[key],
        SetThirdPartyMetadata: values => { Object.assign(metadata, values); metadataWrites++; return true; },
        GetMarkers: () => markers,
        AddMarker: (frame, color, name, note, duration, customData) => {
            if (markers[frame]) return false;
            markers[frame] = { color, name, note, duration, customData };
            markerWrites++;
            return true;
        },
        DeleteMarkerByCustomData: customData => {
            const entry = Object.entries(markers).find(([, marker]) => marker.customData === customData);
            if (!entry) return false;
            delete markers[entry[0]];
            return true;
        },
    };
    const binding = { item };
    const fields = {
        review: { take: 'good' }, rating: 4, notes: 'Approved in review',
        look: { mode: 'lut', lutName: 'Camera look.cube' },
        frameRateNum: 24000, frameRateDen: 1001, durationFrames: 200,
        markers: [{ id: 'native-cue', inFrame: 10, outFrame: 18, name: 'Opening beat', color: 'green' }],
        tags: [{ id: 'user-tag', label: 'Door close', userEdited: true, startSeconds: 1001 / 1000 },
            { id: 'tag-with-range', label: 'Vehicle', source: 'manual', startSeconds: 2, endSeconds: 3 },
            { id: 'auto-tag', label: 'AI label', userEdited: false, startSeconds: 4 }],
    };
    assert.deepEqual(await syncGrooming(binding, fields), { conflicts: 1 });
    const portable = JSON.parse(metadata[reviewInfo]);
    assert.equal(portable.notes, fields.notes);
    assert.equal(portable.rating, 4);
    assert.equal(portable.review.take, 'good');
    assert.equal(portable.look, 'Camera look.cube');
    assert.deepEqual(portable.tags.map(tag => [tag.name, tag.frame]), [['Door close', 24], ['Vehicle', 48]]);
    assert.equal(markers[10].duration, 9);
    assert.equal(markers[48].duration, 24);
    assert.equal(markers[24], editorCue);
    assert.equal(metadata['My project field'], 'Keep this too');
    const note = Object.values(markers).find(marker => marker.name === 'S.A.M. clip notes').note;
    assert.match(note, /viewing look reference · Camera look.cube/);
    const writes = markerWrites;
    await syncGrooming(binding, fields);
    assert.equal(markerWrites, writes);
    assert.equal(metadataWrites, 1);
    await syncGrooming(binding, { ...fields, tags: [], markers: [] });
    assert.equal(markers[10], undefined);
    assert.equal(markers[48], undefined);
    assert.equal(markers[24], editorCue);
});

test('a clip manually relinked to different footage is left alone', async () => {
    const f = fixture('/Elsewhere/Take.mov');
    await assert.rejects(reconnect(f.binding, f.original, () => assert.fail()), /outside Strada/);
    assert.equal(f.replacements(), 0);
});

test('Resolve imports only after it accepts the selected destination', async () => {
    const { importProxy } = require('../../Integrations/Resolve/workflow');
    const folder = {};
    const pool = {
        SetCurrentFolder: destination => { assert.equal(destination, folder); return false; },
        ImportMedia: () => assert.fail('Import would land in a different bin'),
    };
    await assert.rejects(importProxy(pool, { originalFingerprint: 'source', proxyPath: __filename },
        'catalog', () => assert.fail(), folder), /select the import bin/);
});
