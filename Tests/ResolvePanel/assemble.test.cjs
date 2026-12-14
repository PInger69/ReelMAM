const { test } = require('node:test');
const assert = require('node:assert/strict');
const { assembleCuts } = require('../../Integrations/Resolve/assemble');

function fixture() {
    const source = { GetUniqueId: () => 'clip' };
    const previous = { GetName: () => 'Selects', GetUniqueId: () => 'existing' };
    let active = previous;
    let supplied, marker, removed;
    const sequence = {
        name: 'Selects', startTimecode: '01:00:00:00', rateNumerator: 24, rateDenominator: 1, dropFrame: false,
        cuts: [{ id: 'cue', assetID: 'asset', inFrame: 7, outFrame: 14, recordStart: 0, recordFrames: 8,
            sourceRateNumerator: 24, sourceRateDenominator: 1, note: 'Keep the reaction' }],
    };
    const cut = {
        GetMediaPoolItem: () => source, GetStart: () => 86400, GetDuration: () => 8,
        GetSourceStartTime: () => 36000 + 7 / 24, GetSourceEndTime: () => 36000 + 15 / 24,
        GetLeftOffset: () => 7,
    };
    const timeline = {
        GetUniqueId: () => 'created', GetStartTimecode: () => sequence.startTimecode,
        GetSettings: () => ({ timelineFrameRate: '24', timelineDropFrameTimecode: '0' }),
        GetStartFrame: () => 86400, GetItemListInTrack: () => [cut],
        AddMarker: (...args) => { marker = args; return true; },
    };
    const project = {
        GetCurrentTimeline: () => active, GetTimelineCount: () => 1, GetTimelineByIndex: () => previous,
        SetCurrentTimeline: value => { active = value; return true; },
    };
    const pool = {
        CreateEmptyTimeline: () => timeline,
        AppendToTimeline: values => { supplied = values; return [cut]; },
        DeleteTimelines: values => { removed = values; return true; },
    };
    const bindings = new Map([['asset', { id: 'clip', item: source }]]);
    return { cut, timeline, previous, args: { project, pool, sequence, bindings, ensureActive() {} },
        supplied: () => supplied, marker: () => marker, active: () => active, removed: () => removed };
}

test('sends an exclusive end to Resolve and verifies the saved cut and its note', async () => {
    const f = fixture();
    assert.deepEqual(await assembleCuts(f.args), { name: 'Selects (2)', cuts: 1 });
    assert.deepEqual(f.supplied(), [{ mediaPoolItem: f.args.bindings.get('asset').item, startFrame: 7, endFrame: 15, recordFrame: 86400 }]);
    assert.equal(f.marker()[0], 0);
    assert.equal(f.marker()[3], 'Keep the reaction');
    assert.equal(f.active(), f.timeline);
});

test('discards only the timeline it created if Resolve changes a frame range', async () => {
    const f = fixture();
    f.cut.GetDuration = () => 7;
    await assert.rejects(assembleCuts(f.args), /different source or frame range/);
    assert.deepEqual(f.removed(), [f.timeline]);
    assert.equal(f.active(), f.previous);
});

test('preserves the record frame length and source intention for a mixed-rate cut', async () => {
    const f = fixture();
    Object.assign(f.args.sequence.cuts[0], { inFrame: 19, outFrame: 24, recordFrames: 5, sourceRateNumerator: 30 });
    f.cut.GetLeftOffset = () => 15.2;
    f.cut.GetDuration = () => 5;
    f.cut.GetSourceStartTime = () => 36000 + 19 / 30;
    f.cut.GetSourceEndTime = () => 36000 + 19 / 30 + 5 / 24;
    await assembleCuts(f.args);
    assert.equal(f.supplied()[0].endFrame, 26);
    assert.match(f.marker()[3], /S\.A\.M\. source frames 19–24/);
});
