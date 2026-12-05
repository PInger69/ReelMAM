'use strict';

const fs = require('node:fs/promises');
const path = require('node:path');
const { createHash, randomUUID } = require('node:crypto');

const trackTypes = ['video', 'audio', 'subtitle'];
const takeFields = ['take', 'usage', 'footage', 'priority', 'reviewedBy', 'reviewedAt'];

function fileStem(name) {
    return name.normalize('NFC').replace(/[^\p{L}\p{N} ._-]/gu, '_')
        .replace(/^[. ]+|[. ]+$/g, '').slice(0, 60) || 'Timeline';
}

async function optional(target, method, ...args) {
    return typeof target?.[method] === 'function' ? target[method](...args) : undefined;
}

function portableBinding(binding) {
    const { record } = binding;
    if (!record.assetID || !record.fingerprint) return undefined;
    // Mirrors Asset.editorSourceRevision. The sidecar carries the revision, without private storage paths.
    const sourceRevision = record.fingerprint.startsWith('sr1-') ? record.fingerprint
        : 'sr1-' + createHash('sha256').update(record.assetID + '\n' + record.fingerprint).digest('hex');
    const review = binding.review ?? record.review;
    const result = { assetID: record.assetID, sourceRevision, proxyID: record.remoteProxyID ?? record.proxyID };
    if (review) {
        result.review = Object.fromEntries(takeFields.filter(key => typeof review[key] === 'string')
            .map(key => [key, review[key]]));
    }
    return result;
}

async function markers(target) {
    const value = await optional(target, 'GetMarkers');
    return Object.entries(value || {}).map(([frame, marker]) => ({
        frame: Number(frame), name: marker.name, color: marker.color, note: marker.note, duration: marker.duration,
    }));
}

async function timelineItem(item, bindings) {
    const media = await optional(item, 'GetMediaPoolItem');
    const mediaPoolID = await optional(media, 'GetUniqueId');
    const source = media && {
        inFrame: await optional(item, 'GetSourceStartFrame'),
        outFrame: await optional(item, 'GetSourceEndFrame'),
        inSeconds: await optional(item, 'GetSourceStartTime'),
        outSeconds: await optional(item, 'GetSourceEndTime'),
        leftOffset: await optional(item, 'GetLeftOffset', true),
        rightOffset: await optional(item, 'GetRightOffset', true),
    };
    return {
        id: await optional(item, 'GetUniqueId'),
        name: await item.GetName(),
        kind: await optional(item, 'GetType'),
        recordInFrame: await item.GetStart(true),
        recordOutFrame: await item.GetEnd(true),
        durationFrames: await item.GetDuration(true),
        mediaPoolID,
        source,
        binding: bindings.get(mediaPoolID),
        properties: await optional(item, 'GetProperties'),
        markers: await markers(item),
    };
}

async function snapshot(project, timeline, id, name, records) {
    const bindings = new Map();
    for (const record of records) {
        const binding = portableBinding(record);
        if (binding) bindings.set(record.id, binding);
    }
    const tracks = [];
    for (const type of trackTypes) {
        const count = await timeline.GetTrackCount(type);
        if (!Number.isSafeInteger(count) || count < 0) throw Error('Resolve could not read the ' + type + ' tracks.');
        for (let index = 1; index <= count; index++) {
            const items = [];
            for (const item of await timeline.GetItemListInTrack(type, index) || []) {
                items.push(await timelineItem(item, bindings));
            }
            tracks.push({ type, index, name: await optional(timeline, 'GetTrackName', type, index),
                enabled: await optional(timeline, 'GetIsTrackEnabled', type, index),
                locked: await optional(timeline, 'GetIsTrackLocked', type, index), items });
        }
    }
    const settings = await optional(timeline, 'GetSettings') ?? {};
    return {
        version: 1,
        project: { id: await project.GetUniqueId(), name: await project.GetName() },
        timeline: { id, name, firstFrame: await timeline.GetStartFrame(), lastFrame: await timeline.GetEndFrame(),
            startTimecode: await optional(timeline, 'GetStartTimecode'),
            frameRate: settings.timelineFrameRate, dropFrame: settings.timelineDropFrameTimecode,
            width: settings.timelineResolutionWidth, height: settings.timelineResolutionHeight },
        markers: await markers(timeline),
        tracks,
    };
}

async function exportTimeline({ resolve, project, outputDirectory, records = [] }) {
    const timeline = await project.GetCurrentTimeline();
    if (!timeline) throw Error('Open the Resolve timeline to export.');
    const id = await timeline.GetUniqueId();
    if (!id) throw Error('Resolve could not identify the active timeline.');
    const exportType = await resolve.EXPORT_DRT;
    if (typeof timeline.Export !== 'function' || !Number.isFinite(exportType)) {
        throw Error('This Resolve integration could not access the native timeline export API.');
    }

    const name = await timeline.GetName();
    const stem = fileStem(name);
    const destination = await fs.realpath(outputDirectory);
    const stage = await fs.mkdtemp(path.join(destination, '.sam-export-'));
    const directory = path.join(destination, stem + ' - S.A.M. - ' + randomUUID());
    const nativeFile = stem + '.drt';
    const metadataFile = 'Timeline.json';
    try {
        const data = await snapshot(project, timeline, id, name, records);
        if (await (await project.GetCurrentTimeline())?.GetUniqueId() !== id) {
            throw Error('The active timeline changed. Select the timeline and export again.');
        }
        const timelinePath = path.join(stage, nativeFile);
        const subtype = await resolve.EXPORT_NONE; // Resolve ignores the subtype for DRT.
        const args = [timelinePath, exportType];
        if (Number.isFinite(subtype)) args.push(subtype);
        if (!await timeline.Export(...args)) throw Error('Resolve could not export the native timeline.');
        const native = await fs.lstat(timelinePath);
        if (!native.isFile() || !native.size) throw Error('Resolve returned an empty timeline export.');
        if (await (await project.GetCurrentTimeline())?.GetUniqueId() !== id) {
            throw Error('The active timeline changed. Select the timeline and export again.');
        }
        data.nativeFile = nativeFile;
        await fs.writeFile(path.join(stage, metadataFile), JSON.stringify(data, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
        await fs.rename(stage, directory);
        const items = data.tracks.flatMap(track => track.items);
        return { directory, timelinePath: path.join(directory, nativeFile), metadataPath: path.join(directory, metadataFile),
            clips: items.length, boundClips: items.filter(item => item.binding).length };
    } finally {
        await fs.rm(stage, { recursive: true, force: true });
    }
}

module.exports = { exportTimeline };
