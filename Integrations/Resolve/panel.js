'use strict';

const $ = id => document.getElementById(id);
let state = null;
let pending = false;
let chosen = new Set();
let previewID;
const actions = ['import', 'preview', 'syncReview', 'verifyOriginal', 'reconnect', 'buildCut', 'preferProxies', 'preferOriginals', 'exportCut'];

function visibleRows() {
    const term = $('search').value.trim().toLowerCase();
    return (state?.rows || []).filter(row => [row.name, row.detail, ...(row.review || [])].join(' ').toLowerCase().includes(term));
}

function selectedRows() {
    return (state?.rows || []).filter(row => chosen.has(row.id));
}

function updateControls() {
    document.querySelectorAll('button,input,select').forEach(control => { control.disabled = pending; });
    const projectReady = !!state?.samProjectID;
    const editReady = projectReady && !!state.projectID;
    const selected = selectedRows();
    const imported = selected.some(row => row.imported);
    $('samProject').disabled = pending || $('samProject').options.length < 2;
    $('import').disabled = pending || !editReady || !selected.some(row => row.proxyReady);
    $('syncReview').disabled = pending || !editReady || !imported;
    $('verifyOriginal').disabled = $('reconnect').disabled = pending || !editReady || !state.canResolveOriginal || !imported;
    $('buildCut').disabled = pending || !editReady || !$('savedCut').value;
    for (const id of ['preferProxies', 'preferOriginals', 'exportCut']) $(id).disabled = pending || !editReady;
    $('preview').disabled = pending || !projectReady || selected.length !== 1 || !selected[0].proxyReady;
    const shown = visibleRows();
    const selectedCount = shown.filter(row => chosen.has(row.id)).length;
    $('select').disabled = pending || !shown.length;
    $('select').checked = shown.length > 0 && selectedCount === shown.length;
    $('select').indeterminate = selectedCount > 0 && selectedCount < shown.length;
}

function renderClips() {
    const clips = document.createDocumentFragment();
    for (const row of visibleRows()) {
        const label = document.createElement('label');
        label.className = 'row';
        const box = document.createElement('input');
        box.type = 'checkbox';
        box.checked = chosen.has(row.id);
        box.onchange = () => {
            if (box.checked) chosen.add(row.id);
            else chosen.delete(row.id);
            updateControls();
        };
        const name = document.createElement('strong');
        name.textContent = row.name;
        const availability = document.createElement('span');
        availability.textContent = [row.imported ? 'In Resolve project' : '', row.proxyReady ? '' : 'Proxy offline'].filter(Boolean).join(' · ');
        label.append(box, name, availability);
        if (row.detail) {
            const detail = document.createElement('small');
            detail.textContent = row.detail;
            label.append(detail);
        }
        if (row.review?.length) {
            const review = document.createElement('small');
            review.className = 'review';
            review.textContent = row.review.join(' · ');
            label.append(review);
        }
        clips.append(label);
    }
    if (!clips.childNodes.length && state?.samProjectID) {
        const empty = document.createElement('p');
        empty.className = 'empty';
        empty.textContent = state.rows.length ? 'No matching clips.' : 'This S.A.M. project has no verified proxies yet.';
        clips.append(empty);
    }
    $('clips').replaceChildren(clips);
    updateControls();
}

function stopPreview() {
    const player = $('player');
    previewID = undefined;
    if (!player.hasAttribute('src')) return;
    player.pause();
    player.removeAttribute('src');
    player.load();
    player.hidden = true;
}

function setState(data) {
    const next = data?.hosted === true ? data : null;
    if (!next || next.projectID !== state?.projectID || next.samProjectID !== state?.samProjectID) {
        stopPreview();
        chosen.clear();
        $('search').value = '';
    }
    state = next ? { ...next, rows: next.samProjectID && Array.isArray(next.rows) ? next.rows : [] } : null;
    if (previewID && !state?.rows.some(row => row.id === previewID && row.proxyReady)) stopPreview();
    chosen = new Set((state?.rows || []).filter(row => chosen.has(row.id)).map(row => row.id));
    const projects = Array.isArray(state?.projects) ? state.projects : [];
    const picker = $('samProject');
    picker.replaceChildren(...projects.map(project => {
        const option = document.createElement('option');
        option.value = project.id;
        option.textContent = project.name;
        return option;
    }));
    picker.value = state?.samProjectID || '';
    $('projectPicker').hidden = !projects.length;
    $('connect').hidden = !!state;
    $('disconnect').hidden = !state;
    $('library').hidden = !state?.samProjectID;
    $('connectionHint').hidden = !!state?.samProjectID;
    $('connectionHint').textContent = state ? 'Your account has no accessible S.A.M. projects.' : 'Connect to a S.A.M. project to view its verified proxies.';
    $('resolveProject').textContent = state?.project || '';
    $('verifyOriginal').hidden = $('reconnect').hidden = !state?.canResolveOriginal;

    const savedCut = $('savedCut');
    const previousCut = savedCut.value;
    const cuts = (state?.sequences || []).filter(cut => cut.cutCount > 0);
    savedCut.replaceChildren(...cuts.map(cut => {
        const option = document.createElement('option');
        option.value = cut.id;
        option.textContent = cut.name;
        return option;
    }));
    if (cuts.some(cut => cut.id === previousCut)) savedCut.value = previousCut;
    $('savedCutPicker').hidden = $('buildCut').hidden = !cuts.length;
}

async function run(action, value) {
    if (pending) return;
    const api = window.strada;
    let report = '';
    pending = true;
    updateControls();
    $('status').textContent = action === 'import' ? 'Downloading and importing proxies…' : 'Working…';
    try {
        let data;
        switch (action) {
        case 'list':
            data = await api.list();
            break;
        case 'join':
            data = await api.join($('invite').value.trim(), $('initials').value.trim());
            $('joinForm').reset();
            $('joinForm').hidden = true;
            break;
        case 'selectProject':
            stopPreview();
            data = await api.selectProject(value);
            break;
        case 'disconnect':
            setState(null);
            data = await api.leave();
            break;
        case 'preview': {
            stopPreview();
            const player = $('player');
            const id = [...chosen][0];
            player.src = await api.preview(id);
            previewID = id;
            player.hidden = false;
            await player.play();
            return;
        }
        case 'import':
            report = await api.import(selectedRows().filter(row => row.proxyReady).map(row => row.id));
            data = await api.list();
            break;
        case 'syncReview':
        case 'verifyOriginal':
        case 'reconnect':
            report = await api[action](selectedRows().filter(row => row.imported).map(row => row.id));
            data = await api.list();
            break;
        case 'buildCut':
            report = await api.buildCut($('savedCut').value);
            data = await api.list();
            break;
        case 'exportCut':
            report = await api.exportCut();
            return;
        case 'preferProxies':
        case 'preferOriginals':
            report = await api.preferMedia(action === 'preferProxies' ? '1' : '0');
            return;
        }
        setState(data);
    } catch (error) {
        if (action === 'list' || action === 'disconnect') setState(null);
        else if (action !== 'join') {
            try { setState(await api.list()); } catch { setState(null); }
        }
        const message = error.message.replace(/^Error invoking remote method '[^']+': Error:\s*/, '');
        report = [report, message].filter(Boolean).join('\n');
    } finally {
        const count = state?.rows.length;
        $('status').textContent = report || (state?.samProjectID ? `${count} ${count === 1 ? 'clip' : 'clips'}` : '');
        pending = false;
        renderClips();
    }
}

for (const id of [...actions, 'list', 'disconnect']) $(id).onclick = () => run(id);
$('samProject').onchange = event => run('selectProject', event.currentTarget.value);
$('savedCut').onchange = updateControls;
$('connect').onclick = () => {
    $('joinForm').hidden = false;
    $('invite').focus();
};
$('cancelJoin').onclick = () => {
    $('joinForm').reset();
    $('joinForm').hidden = true;
    $('connect').focus();
};
$('joinForm').onsubmit = event => { event.preventDefault(); run('join'); };
$('search').oninput = renderClips;
$('select').onchange = () => {
    for (const row of visibleRows()) {
        if ($('select').checked) chosen.add(row.id);
        else chosen.delete(row.id);
    }
    renderClips();
};
window.addEventListener('focus', () => { if (state) run('list'); });
run('list');
