'use strict';

const fs = require('node:fs');
const path = require('node:path');

const metadataKey = 'com.stradaxr.mam.proxyBinding.v1';
const reviewMarkerKey = 'com.stradaxr.mam.clipReview.v1';
const groomingKey = 'com.stradaxr.mam.clipGrooming.v1';
const groomingMarkerKey = groomingKey + '.summary';
const cuePrefix = groomingKey + '.cue.';
const markerColors = ['Blue', 'Cyan', 'Green', 'Yellow', 'Red', 'Pink', 'Purple', 'Fuchsia',
    'Rose', 'Lavender', 'Sky', 'Mint', 'Lemon', 'Sand', 'Cocoa', 'Cream'];
const reviewFields = {
    take: { good: 'Good take', bad: 'Bad take' },
    usage: { use: 'Use', hold: 'Hold', avoid: 'Don’t use' },
    footage: { principal: 'Principal footage', broll: 'B-roll', bts: 'Behind the scenes (BTS)',
        interview: 'Interview', reference: 'Reference', vertical: 'Vertical video' },
    priority: { high: 'High priority', normal: 'Normal priority', low: 'Low priority' },
};

function reviewLabels(review) {
    return Object.entries(reviewFields).flatMap(([field, labels]) => {
        const choice = review?.[field];
        return Object.hasOwn(labels, choice) ? [labels[choice]] : [];
    });
}

function sameFile(a, b) {
    if (typeof a !== 'string' || typeof b !== 'string' || !a || !b) return false;
    if (path.resolve(a) === path.resolve(b)) return true;
    try { return fs.realpathSync(a) === fs.realpathSync(b); }
    catch { return false; }
}

async function selectBin(pool, folder) {
    if (!await pool.SetCurrentFolder(folder)) throw Error('Resolve could not select the import bin.');
}

async function indexItems(pool) {
    const items = new Map();
    const folders = [await pool.GetRootFolder()];
    while (folders.length) {
        const folder = folders.pop();
        for (const item of await folder.GetClipList() || []) {
            items.set(await item.GetUniqueId(), item);
        }
        folders.push(...(await folder.GetSubFolderList() || []));
    }
    return items;
}

function validBinding(value) {
    return value && ['assetID', 'proxyPath', 'fingerprint', 'catalogPath'].every(
        key => typeof value[key] === 'string' && value[key].length > 0);
}

async function bindingsFor(items, saved) {
    const records = [];
    for (const [id, item] of items) {
        let record = saved[id];
        if (!validBinding(record)) {
            const embedded = await readMetadata(item, metadataKey);
            if (typeof embedded === 'string' && embedded) {
                try { record = JSON.parse(embedded); } catch { continue; }
            }
        }
        if (validBinding(record)) records.push({ id, item, record });
    }
    return records;
}

async function readMetadata(item, key) {
    let embedded;
    try { embedded = await item.GetThirdPartyMetadata(key); } catch {}
    if (!embedded) {
        try { embedded = await item.GetThirdPartyMetadata(); } catch {}
    }
    return embedded && typeof embedded === 'object' ? embedded[key] : embedded;
}

async function saveMetadata(item, key, value) {
    try {
        if (await item.SetThirdPartyMetadata({ [key]: value })) return true;
    } catch {}
    // Older Workflow Integration builds use the two-argument setter.
    try { return await item.SetThirdPartyMetadata(key, value); }
    catch { return false; }
}

function saveBinding(item, record) {
    return saveMetadata(item, metadataKey, JSON.stringify(record));
}

function onlineFile(file) {
    return Boolean(file && fs.statSync(file, { throwIfNoEntry: false })?.isFile());
}

async function importBinding(pool, clip, source, catalogPath, remember, folder) {
    if (!clip.originalFingerprint) throw Error('Fingerprint missing. Open this library in Strada MAM and refresh.');
    if (!onlineFile(clip.proxyPath)) throw Error('Proxy is offline.');
    await selectBin(pool, folder);
    const items = await pool.ImportMedia([source]);
    if (items?.length !== 1) throw Error('Resolve could not import the selected media.');
    const item = items[0];
    const id = await item.GetUniqueId();
    if (!id) throw Error('Resolve did not return a clip ID.');
    if (!sameFile(await item.GetClipProperty('File Path'), source)) {
        throw Error('Resolve imported a different file. Inspect the Media Pool before retrying.');
    }
    const record = { assetID: clip.assetID, fingerprint: clip.originalFingerprint,
        proxyPath: clip.proxyPath, catalogPath };
    if (clip.remoteProxyID) record.remoteProxyID = clip.remoteProxyID;
    if (clip.proxyID) record.proxyID = clip.proxyID;
    if (clip.studioScope) record.studioScope = clip.studioScope;
    if (clip.samProjectID) record.samProjectID = clip.samProjectID;
    if (!sameFile(source, clip.proxyPath)) record.originalPath = source;
    remember(id, record);
    if (!await saveBinding(item, record)) {
        throw Error('Imported. The link was saved on this Mac, but Resolve could not embed it in the project.');
    }
    return { id, item, record };
}

async function importProxy(pool, clip, catalogPath, remember, folder) {
    return importBinding(pool, clip, clip.proxyPath, catalogPath, remember, folder);
}

async function attachProxy(item, proxy) {
    if (sameFile(await item.GetClipProperty('Proxy Media Path'), proxy)) return;
    if (!await item.LinkProxyMedia(proxy) || !sameFile(await item.GetClipProperty('Proxy Media Path'), proxy)) {
        throw Error('Original connected. Resolve could not confirm the proxy link. Restore access to the verified proxy and retry.');
    }
}

async function importOriginalWithProxy(pool, clip, original, catalogPath, remember, folder) {
    if (!onlineFile(original)) throw Error('Camera original is offline.');
    const binding = await importBinding(pool, clip, original, catalogPath, remember, folder);
    // Save the binding before the second operation so a failed attach is retryable on this item.
    await attachProxy(binding.item, clip.proxyPath);
    return binding;
}

function ownedReview(markers) {
    return Object.entries(markers).find(([, marker]) => marker?.customData === reviewMarkerKey);
}

async function addMarker(item, frame, marker, customData) {
    return item.AddMarker(frame, marker.color, marker.name, marker.note, marker.duration ?? 1, customData);
}

function sameMarker(actual, desired) {
    return actual.name === desired.name && (actual.note ?? '') === desired.note &&
        actual.color === desired.color && Number(actual.duration ?? 1) === (desired.duration ?? 1);
}

async function syncSummaryMarker(item, key, desired) {
    const markers = await item.GetMarkers() || {};
    const existing = Object.entries(markers).find(([, marker]) => marker?.customData === key);
    if (!desired) {
        if (existing && !await item.DeleteMarkerByCustomData(key)) {
            throw Error('Resolve could not clear a S.A.M. clip summary.');
        }
        return;
    }
    let frame = 1;
    if (existing) {
        frame = Number(existing[0]);
        const previous = existing[1];
        if (sameMarker(previous, desired)) return;
        if (!await item.DeleteMarkerByCustomData(key)) {
            throw Error('Resolve could not update a S.A.M. clip summary.');
        }
    } else {
        while (Object.hasOwn(markers, frame)) frame++;
    }
    if (!await addMarker(item, frame, desired, key)) {
        if (existing) await addMarker(item, frame, existing[1], key);
        throw Error('Resolve could not add a S.A.M. clip summary. Check for a free frame near the start of the clip.');
    }
}

async function syncReview({ item }, review) {
    if (review === undefined) return; // The selected endpoint did not supply review data.
    const labels = reviewLabels(review);
    const take = labels.length && Object.hasOwn(reviewFields.take, review.take) ? reviewFields.take[review.take] : '';
    const desired = labels.length ? { name: take ? 'S.A.M. · ' + take : 'S.A.M. review', note: labels.join(' · '),
        color: take === 'Good take' ? 'Green' : (take === 'Bad take' ? 'Red' : 'Blue') } : null;
    await syncSummaryMarker(item, reviewMarkerKey, desired);
}

function groomingText(value, limit) {
    if (typeof value !== 'string') return '';
    if (value.length > limit) throw Error('This clip has a S.A.M. text field too long for Resolve metadata.');
    return value;
}

function viewingLookName(look) {
    if (typeof look === 'string') return groomingText(look, 400);
    if (look?.name) return groomingText(look.name, 400);
    if (look?.mode === 'off') return 'No look';
    if (look?.mode === 'lut') return groomingText(look.lutName, 400);
    if (look?.mode === 'conversion' && look.conversion === 'appleLog2') return 'Apple Log 2 to Rec.709';
    if (look?.mode === 'conversion' && look.conversion === 'appleLog') return 'Apple Log to Rec.709';
    return '';
}

function sourceCues(fields, kind) {
    const inputs = fields[kind === 'marker' ? 'markers' : 'tags'];
    if (!Array.isArray(inputs)) return undefined;
    if (inputs.length > 500) throw Error('This clip exceeds the 500 cue limit for Resolve metadata.');
    const fps = fields.frameRateNum / fields.frameRateDen;
    const frames = fields.durationFrames;
    const cues = [];
    for (const input of inputs) {
        if (!input || typeof input.id !== 'string' || !/^[\w.-]{1,128}$/.test(input.id)) continue;
        if (kind === 'tag' && (!(input.userEdited === true || input.source === 'manual') ||
            typeof input.label !== 'string' || !input.label.trim() || !Number.isFinite(input.startSeconds))) continue;
        const frame = kind === 'marker' ? input.inFrame : Math.round(input.startSeconds * fps);
        if (!Number.isSafeInteger(frame) || frame < 0 || Number.isSafeInteger(frames) && frame >= frames) continue;
        const end = kind === 'marker' ? input.outFrame : Math.round(input.endSeconds * fps) - 1;
        const last = Number.isSafeInteger(end) && end >= frame ? end : frame;
        const maxFrame = Number.isSafeInteger(frames) ? frames - 1 : last;
        const requestedColor = typeof input.color === 'string' ? input.color.toLowerCase() : '';
        const color = markerColors.find(color => color.toLowerCase() === requestedColor);
        cues.push({ kind, id: input.id, frame, duration: Math.min(last, maxFrame) - frame + 1,
            color: kind === 'tag' ? 'Cyan' : (color ?? 'Blue'),
            name: groomingText(kind === 'tag' ? input.label : input.name, 400) || 'S.A.M. marker',
            note: kind === 'tag' ? 'S.A.M. manual tag' : groomingText(input.note, 4000) });
    }
    return cues;
}

function cueKey(cue) {
    return cuePrefix + cue.kind + '.' + cue.id;
}

async function syncCues(item, markers, tags) {
    const desired = new Map([...(markers ?? []), ...(tags ?? [])].map(cue => [cueKey(cue), cue]));
    const actual = { ...await item.GetMarkers() };
    for (const [frame, marker] of Object.entries(actual)) {
        const key = typeof marker?.customData === 'string' ? marker.customData : '';
        if (!(markers && key?.startsWith(cuePrefix + 'marker.') || tags && key?.startsWith(cuePrefix + 'tag.'))) continue;
        const updated = desired.get(key);
        if (updated && updated.frame === Number(frame) && sameMarker(marker, updated)) {
            desired.delete(key);
            continue;
        }
        if (!await item.DeleteMarkerByCustomData(key)) throw Error('Resolve could not update a S.A.M. cue.');
        delete actual[frame];
    }
    let conflicts = 0;
    for (const [key, cue] of desired) {
        if (Object.hasOwn(actual, cue.frame) || !await addMarker(item, cue.frame, cue, key)) {
            conflicts++;
            continue;
        }
        actual[cue.frame] = cue;
    }
    return conflicts;
}

async function syncGrooming(binding, fields) {
    if (!fields) return { conflicts: 0 };
    const { item } = binding;
    const notes = fields.notes === undefined ? undefined : groomingText(fields.notes, 16000);
    const rating = fields.rating;
    const look = viewingLookName(fields.look);
    const markers = sourceCues(fields, 'marker');
    const tags = sourceCues(fields, 'tag');
    const hasGrooming = [notes, rating, fields.look, markers, tags].some(value => value !== undefined);
    if (!hasGrooming) {
        await syncReview(binding, fields.review);
        return { conflicts: 0 };
    }
    const displayRating = Number.isInteger(rating) && rating >= 0 && rating <= 5 ? rating : undefined;
    const review = fields.review === undefined ? undefined : Object.fromEntries(Object.entries(reviewFields)
        .map(([key, options]) => [key, Object.hasOwn(options, fields.review?.[key]) ? fields.review[key] : '']));
    const payload = JSON.stringify({ version: 1, review, notes, rating: displayRating,
        look, markers, tags });
    if (Buffer.byteLength(payload) > 64 * 1024) throw Error('This clip has too much S.A.M. metadata to sync to Resolve.');
    if (await readMetadata(item, groomingKey) !== payload && !await saveMetadata(item, groomingKey, payload)) {
        throw Error('Resolve could not save the portable S.A.M. clip metadata.');
    }
    // Cue offsets remain exact. Resolve permits only one marker at a given frame.
    const conflicts = markers || tags ? await syncCues(item, markers, tags) : 0;
    await syncReview(binding, fields.review);
    const summary = [notes, displayRating > 0 ? 'S.A.M. rating ' + displayRating + '/5' : '',
        look ? 'S.A.M. viewing look reference · ' + look : ''].filter(Boolean).join('\n');
    await syncSummaryMarker(item, groomingMarkerKey, summary ? { name: 'S.A.M. clip notes', note: summary, color: 'Blue' } : null);
    return { conflicts };
}

async function reconnect(binding, original, remember, studioProxy) {
    const { id, item, record } = binding;
    const current = await item.GetClipProperty('File Path');
    let reviewMarker;
    if (!sameFile(current, original)) {
        if (![record.proxyPath, record.originalPath, record.pendingPath].some(p => sameFile(current, p))) {
            throw Error('This project clip was relinked outside Strada. Its media was left in place.');
        }
        // Persist before either host operation. If the second operation fails it can be retried.
        record.pendingPath = original;
        remember(id, record);
        if (typeof item.GetMarkers === 'function') reviewMarker = ownedReview(await item.GetMarkers() || {});
        let linked = false;
        if (sameFile(current, record.proxyPath) && typeof item.LinkFullResolutionMedia === 'function') {
            linked = await item.LinkFullResolutionMedia(original);
            if (!linked && (onlineFile(record.proxyPath) || !sameFile(await item.GetClipProperty('File Path'), current))) {
                throw Error('Resolve rejected the full-resolution link. Confirm the proxy and original match before retrying.');
            }
        }
        if (!linked) {
            // A returned remote project may have no copy of the editing proxy on this workstation.
            const replaced = typeof item.ReplaceClipPreserveSubClip === 'function'
                ? await item.ReplaceClipPreserveSubClip(original)
                : await item.ReplaceClip(original);
            if (!replaced) throw Error('Resolve could not reconnect the camera original.');
        }
    }
    const replaced = await item.GetClipProperty('File Path');
    if (!sameFile(replaced, original)) throw Error('Resolve did not confirm the original path.');
    if (typeof item.GetUniqueId === 'function' && await item.GetUniqueId() !== id) {
        throw Error('Resolve changed the Media Pool item ID. Inspect existing timeline clips before continuing.');
    }
    record.originalPath = original;
    delete record.pendingPath;
    remember(id, record);
    const metadataSaved = await saveBinding(item, record);
    if (reviewMarker) {
        const markers = await item.GetMarkers() || {};
        if (!ownedReview(markers)) {
            let frame = Number(reviewMarker[0]);
            while (Object.hasOwn(markers, frame)) frame++;
            if (!await addMarker(item, frame, reviewMarker[1], reviewMarkerKey)) {
                throw Error('Original connected. Use Sync S.A.M. Review to restore the clip review marker.');
            }
        }
    }
    const attach = studioProxy && !onlineFile(record.proxyPath) ? studioProxy : record.proxyPath;
    if (record.remoteProxyID && !onlineFile(attach)) {
        if (!metadataSaved) throw Error('Original connected. Retry to save the link in the project.');
        return; // A returned remote project can finish entirely on its verified original.
    }
    await attachProxy(item, attach);
    if (!metadataSaved) throw Error('Media connected. The project metadata needs another reconnect before sharing this project.');
}

module.exports = { selectBin, indexItems, bindingsFor, importProxy, importOriginalWithProxy,
    reconnect, syncReview, syncGrooming, reviewLabels, sameFile };
