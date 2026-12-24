'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { exportTimeline } = require('../../Integrations/Resolve/timeline');

async function fixture(t) {
    const outputDirectory = await fs.mkdtemp(path.join(os.tmpdir(), 'sam-timeline-test-'));
    t.after(() => fs.rm(outputDirectory, { recursive: true, force: true }));
    const sourceRevision = 'sr1-' + 'a'.repeat(64);
    const item = {
        GetUniqueId: () => 'timeline-item', GetName: () => 'Take 1',
        GetType: () => 'video', GetMediaPoolItem: () => ({ GetUniqueId: () => 'pool-clip' }),
        GetStart: precision => precision ? 86404.25 : 86404,
        GetEnd: precision => precision ? 86454.25 : 86454,
        GetDuration: () => 50,
        GetSourceStartFrame: () => 32, GetSourceEndFrame: () => 82,
        GetLeftOffset: () => 32, GetRightOffset: () => 18,
        GetProperties: () => ({ ZoomX: 1.25, AudioVolume: -3 }),
        GetMarkers: () => ({ 2: { name: 'Beat', color: 'Blue', note: 'Cut here', duration: 1 } }),
    };
    const title = {
        GetName: () => 'Title', GetType: () => 'generator',
        GetStart: () => 86500, GetEnd: () => 86512, GetDuration: () => 12,
    };
    const resolve = { EXPORT_DRT: 7, EXPORT_NONE: 0 };
    const timeline = {
        GetUniqueId: () => 'timeline',
        GetName: () => '../A/B',
        GetStartFrame: () => 86400, GetEndFrame: () => 86512,
        GetStartTimecode: () => '01:00:00:00',
        GetSettings: () => ({ timelineFrameRate: '24', timelineResolutionWidth: '1920', timelineResolutionHeight: '1080' }),
        GetTrackCount: type => type === 'video' ? 2 : 0,
        GetItemListInTrack: (_, index) => [index === 1 ? item : title],
        GetTrackName: (_, index) => 'Video ' + index,
        GetIsTrackEnabled: () => true,
        GetIsTrackLocked: () => false,
        async Export(file, type, subtype) {
            assert.equal(type, resolve.EXPORT_DRT);
            assert.equal(subtype, resolve.EXPORT_NONE);
            assert.match(file, /\.drt$/);
            await fs.writeFile(file, 'Resolve native timeline');
            return true;
        },
    };
    const project = { GetUniqueId: () => 'project', GetName: () => 'Pilot', GetCurrentTimeline: () => timeline };
    const records = [{ id: 'pool-clip', record: { assetID: 'sam-asset', fingerprint: sourceRevision,
        proxyID: 'sam-proxy', catalogPath: '/private/catalog.sqlite', proxyPath: '/private/proxy.mov' },
    review: { take: 'good', footage: 'bts' } }];
    return { timeline, resolve, project, records, outputDirectory, sourceRevision };
}

test('exports the active native timeline and a portable summary without changing the project', async t => {
    const settings = await fixture(t);
    const result = await exportTimeline(settings);
    const data = JSON.parse(await fs.readFile(result.metadataPath, 'utf8'));
    assert.equal(path.dirname(result.directory), await fs.realpath(settings.outputDirectory));
    assert.equal(await fs.readFile(result.timelinePath, 'utf8'), 'Resolve native timeline');
    assert.equal(data.nativeFile, path.basename(result.timelinePath));
    assert.deepEqual(data.project, { id: 'project', name: 'Pilot' });
    assert.equal(data.timeline.startTimecode, '01:00:00:00');
    assert.equal(data.timeline.frameRate, '24');
    assert.equal(result.clips, 2);
    assert.equal(result.boundClips, 1);
    const [video, graphics] = data.tracks;
    assert.equal(video.index, 1);
    assert.equal(video.enabled, true);
    assert.equal(graphics.items[0].kind, 'generator');
    assert.equal(graphics.items[0].binding, undefined);
    const [clip] = video.items;
    assert.equal(clip.recordInFrame, 86404.25);
    assert.equal(clip.recordOutFrame, 86454.25);
    assert.deepEqual(clip.source, { inFrame: 32, outFrame: 82, leftOffset: 32, rightOffset: 18 });
    assert.deepEqual(clip.properties, { ZoomX: 1.25, AudioVolume: -3 });
    assert.deepEqual(clip.markers, [{ frame: 2, color: 'Blue', name: 'Beat', note: 'Cut here', duration: 1 }]);
    assert.deepEqual(clip.binding, { assetID: 'sam-asset', sourceRevision: settings.sourceRevision,
        proxyID: 'sam-proxy', review: { take: 'good', footage: 'bts' } });
    assert.doesNotMatch(JSON.stringify(data), /catalog\.sqlite|\/private\/proxy\.mov/);
    const second = await exportTimeline(settings);
    assert.notEqual(result.directory, second.directory);
    assert.equal((await fs.readdir(settings.outputDirectory)).length, 2);
});

test('cleans the staged files if Resolve returns a failed export', async t => {
    const settings = await fixture(t);
    settings.timeline.Export = async file => {
        await fs.writeFile(file, 'Unfinished timeline');
        return false;
    };
    await assert.rejects(exportTimeline(settings), /could not export/);
    assert.deepEqual(await fs.readdir(settings.outputDirectory), []);
});

test('does not write a package after the user changes the active timeline', async t => {
    const settings = await fixture(t);
    let reads = 0;
    settings.project.GetCurrentTimeline = () => ++reads === 1 ? settings.timeline : { GetUniqueId: () => 'other' };
    await assert.rejects(exportTimeline(settings), /active timeline changed/);
    assert.deepEqual(await fs.readdir(settings.outputDirectory), []);
});
