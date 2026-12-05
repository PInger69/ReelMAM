'use strict';

function invalidCut(cut) {
    return ![cut.inFrame, cut.outFrame, cut.recordStart, cut.recordFrames, cut.sourceRateNumerator,
        cut.sourceRateDenominator].every(Number.isSafeInteger)
        || cut.inFrame < 0 || cut.outFrame < cut.inFrame || cut.recordStart < 0 || cut.recordFrames < 1
        || cut.sourceRateNumerator < 1 || cut.sourceRateDenominator < 1;
}

async function availableName(project, name) {
    const names = new Set();
    for (let index = 1, count = await project.GetTimelineCount(); index <= count; index++) {
        const timeline = await project.GetTimelineByIndex(index);
        if (timeline) names.add(await timeline.GetName());
    }
    const base = name.replace(/[\x00-\x1f/\\:]/g, ' ').trim().slice(0, 100) || 'S.A.M. Cuts';
    if (!names.has(base)) return base;
    let number = 2;
    while (names.has(base + ' (' + number + ')')) number++;
    return base + ' (' + number + ')';
}

async function setTimebase(timeline, sequence) {
    const rate = sequence.rateNumerator / sequence.rateDenominator;
    const dropFrame = sequence.dropFrame ? '1' : '0';
    const matches = settings => Math.abs(parseFloat(settings?.timelineFrameRate) - rate) < 0.01
        && String(settings?.timelineDropFrameTimecode ?? '0') === dropFrame;
    if (!matches(await timeline.GetSettings())) {
        if (!await timeline.SetSettings({ useCustomSettings: '1' })
            || !await timeline.SetSettings({ timelineFrameRate: rate.toFixed(3), timelineDropFrameTimecode: dropFrame })
            || !matches(await timeline.GetSettings())) {
            throw Error('Resolve could not set the saved cut’s frame rate and drop-frame mode.');
        }
    }
    if (await timeline.GetStartTimecode() !== sequence.startTimecode
        && !await timeline.SetStartTimecode(sequence.startTimecode)) {
        throw Error('Resolve could not set the saved cut’s start timecode.');
    }
    if (await timeline.GetStartTimecode() !== sequence.startTimecode) {
        throw Error('Resolve returned a different timeline start timecode.');
    }
}

async function verifyCuts(timeline, expected, startFrame) {
    const actual = await timeline.GetItemListInTrack('video', 1) || [];
    if (actual.length !== expected.length) throw Error('Resolve returned a different number of cuts.');
    for (const [index, item] of actual.entries()) {
        const { cut, binding, sourcePerRecordFrame } = expected[index];
        const source = await item.GetMediaPoolItem();
        const seconds = await item.GetSourceEndTime() - await item.GetSourceStartTime();
        const sourceFrames = seconds * cut.sourceRateNumerator / cut.sourceRateDenominator;
        const sourceOffset = await item.GetLeftOffset(true) * sourcePerRecordFrame;
        const tolerance = sourcePerRecordFrame === 1 ? 0.25 : 1.01;
        if (!source || await source.GetUniqueId() !== binding.id ||
            await item.GetStart() !== startFrame + cut.recordStart ||
            await item.GetDuration() !== cut.recordFrames ||
            !Number.isFinite(sourceOffset) || Math.abs(sourceOffset - cut.inFrame) >= 0.01 ||
            !Number.isFinite(sourceFrames) || Math.abs(sourceFrames - cut.recordFrames * sourcePerRecordFrame) >= tolerance) {
            throw Error('Resolve returned a different source or frame range for cut ' + (index + 1) + '.');
        }
    }
}

async function assembleCuts({ project, pool, sequence, bindings, ensureActive }) {
    const rate = sequence.rateNumerator / sequence.rateDenominator;
    if (!Array.isArray(sequence.cuts) || !sequence.cuts.length || !Number.isFinite(rate) || rate <= 0) {
        throw Error('Select a saved S.A.M. cut with valid timing.');
    }
    const expected = sequence.cuts.map(cut => {
        const binding = bindings.get(cut.assetID);
        if (!binding || invalidCut(cut)) throw Error('A cut is missing a verified Media Pool item or frame range.');
        const sourcePerRecordFrame = cut.sourceRateNumerator / cut.sourceRateDenominator / rate;
        // Resolve rounds native edit points to the available record frames. Preserve
        // S.A.M.'s calculated placement and reject any range Resolve cannot represent.
        const endFrame = sourcePerRecordFrame === 1 ? cut.outFrame + 1
            : cut.inFrame + Math.ceil(cut.recordFrames * sourcePerRecordFrame - 1e-7);
        return { cut, binding, sourcePerRecordFrame, endFrame };
    });
    const previous = await project.GetCurrentTimeline();
    const name = await availableName(project, sequence.name);
    await ensureActive();
    const timeline = await pool.CreateEmptyTimeline(name, sequence.startTimecode);
    if (!timeline) throw Error('Resolve could not create the timeline.');
    try {
        const timelineID = await timeline.GetUniqueId();
        if (!timelineID) throw Error('Resolve could not identify the timeline it created.');
        await setTimebase(timeline, sequence);
        await ensureActive();
        if (!await project.SetCurrentTimeline(timeline)
            || await (await project.GetCurrentTimeline())?.GetUniqueId() !== timelineID) {
            throw Error('Resolve could not activate the S.A.M. timeline.');
        }
        const startFrame = await timeline.GetStartFrame();
        const items = await pool.AppendToTimeline(expected.map(({ cut, binding, endFrame }) => ({
            mediaPoolItem: binding.item, startFrame: cut.inFrame, endFrame,
            recordFrame: startFrame + cut.recordStart,
        })));
        if (!Array.isArray(items) || !items.length) throw Error('Resolve could not add the saved cuts.');
        await verifyCuts(timeline, expected, startFrame);
        for (const [index, { cut, sourcePerRecordFrame }] of expected.entries()) {
            const range = sourcePerRecordFrame === 1 ? '' : 'S.A.M. source frames ' + cut.inFrame + '–' + cut.outFrame;
            const note = [cut.note, range].filter(Boolean).join('\n');
            if (note && !await timeline.AddMarker(cut.recordStart, 'Blue', 'S.A.M. cut ' + (index + 1),
                note, 1, 'com.stradaxr.mam.cut:' + cut.id)) {
                throw Error('Resolve could not save the note for cut ' + (index + 1) + '.');
            }
        }
        return { name, cuts: expected.length };
    } catch (error) {
        await ensureActive();
        if (previous) await project.SetCurrentTimeline(previous);
        if (!await pool.DeleteTimelines([timeline])) {
            throw Error(error.message + ' Resolve left the incomplete timeline ' + name + ' open for inspection.');
        }
        throw error;
    }
}

module.exports = { assembleCuts };
