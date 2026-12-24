// Apple platforms only: this code is built on CryptoKit, Network and Security.
#if canImport(CryptoKit) && canImport(Network)
import Foundation

/// The editors' browser app: one small page served by the mini itself, with no outside
/// libraries and nothing to install. It only ever builds the page with `textContent`, never
/// as HTML, because clip names, notes and dialogue are data from the library, not trusted markup.
public enum WebApp {
    public struct Asset: Sendable {
        public var path: String
        public var contentType: String
        public var body: String
    }

    /// Everything a signed-out visitor can fetch: the app itself, which holds no library data.
    public static let assets: [String: Asset] = [
        "/": Asset(path: "/", contentType: "text/html; charset=utf-8", body: html),
        "/join": Asset(path: "/join", contentType: "text/html; charset=utf-8", body: html),
        "/app.css": Asset(path: "/app.css", contentType: "text/css; charset=utf-8", body: css + projectCSS + audioMeterCSS + projectDialogueCSS),
        "/app.js": Asset(path: "/app.js", contentType: "text/javascript; charset=utf-8", body: js),
    ]

    /// Only this origin's own files, no framing, no referrer: a stolen page cannot load anything else.
    public static let securityHeaders: [(String, String)] = [
        ("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; media-src 'self' blob:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"),
        ("X-Frame-Options", "DENY"),
        ("Referrer-Policy", "no-referrer"),
        ("X-Content-Type-Options", "nosniff"),
        ("Cache-Control", "no-cache"),
    ]

    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>S.A.M. · StradaXR</title>
<link rel="stylesheet" href="/app.css">
</head>
<body>
<div id="app"></div>
<script src="/app.js"></script>
</body>
</html>
"""#

    static let js = #"""
(() => {
'use strict';
const app = document.getElementById('app');

// ---- small helpers -------------------------------------------------------
function h(tag, props, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(props || {})) {
    if (k === 'class') e.className = v;
    else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
    else if (v !== false && v != null) e.setAttribute(k, (k === 'src' || k === 'href') ? scopedURL(String(v)) : v);
  }
  for (const kid of kids.flat(Infinity)) if (kid != null && kid !== false) e.append(kid instanceof Node ? kid : document.createTextNode(String(kid)));
  return e;
}
const icon = name => h('span', { class: 'icon ' + name, 'aria-hidden': 'true' });
// URLComponents on the studio host expects RFC 3986 query encoding, including %20 for a space.
const queryString = params => new URLSearchParams(params).toString().replace(/\+/g, '%20');
const pad = n => String(n).padStart(2, '0');
const sleep = ms => new Promise(r => setTimeout(r, ms));
function bytes(n) { const u = ['B','KB','MB','GB','TB']; let i = 0; while (n >= 1000 && i < 4) { n /= 1000; i++; } return (i ? n.toFixed(n < 10 ? 1 : 0) : n) + ' ' + u[i]; }
function clock(s) { s = Math.max(0, s); return pad(Math.floor(s / 3600)) + ':' + pad(Math.floor(s / 60) % 60) + ':' + pad(Math.floor(s) % 60); }
class AuthError extends Error {}

// Frame count to SMPTE timecode, with drop-frame for 29.97 / 59.94 (the same arithmetic the app uses).
function timecode(frames, num, den, drop) {
  const fps = Math.round(num / den);
  let n = Math.max(0, Math.round(frames));
  if (drop && (fps === 30 || fps === 60)) {
    const d = fps === 30 ? 2 : 4, per10 = fps * 600 - d * 9, perMin = fps * 60 - d;
    const tens = Math.floor(n / per10), rest = n % per10;
    n += 9 * d * tens + (rest > d ? d * Math.floor((rest - d) / perMin) : 0);
  }
  const f = n % fps, s = Math.floor(n / fps) % 60, m = Math.floor(n / fps / 60) % 60, hr = Math.floor(n / fps / 3600) % 24;
  return pad(hr) + ':' + pad(m) + ':' + pad(s) + (drop ? ';' : ':') + pad(f);
}
window.__stradaxrTimecode = timecode;

async function api(path, options = {}) {
  const res = window.samSample ? await window.samSample.request(path, options) : await fetch(scopedURL(path), { credentials: 'same-origin', ...options, headers: { 'X-StradaXR': '1', ...(options.headers || {}) } });
  if (res.status === 401 && !path.startsWith('/v1/auth/')) throw new AuthError();
  return res;
}
async function json(path, options) {
  const res = await api(path, options);
  if (!res.ok) throw new Error((await res.json().catch(() => ({}))).error || ('Error ' + res.status));
  const value=await res.json();
  if(localCopies && (!options?.method || options.method==='GET')) {
    const full=scopedURL(path);
    if(/^\/v1\/(projects$|p\/[^/]+\/(bins$|assets(\?|$|\/[^/?]+$)))/.test(full)) {
      // Not awaited: writes queue behind a video copy. Disk quotas must not break online use.
      localCopies.metadata(full,value).catch(()=>{});
    }
  }
  return value;
}

// ---- state ---------------------------------------------------------------
const state = { me: null, bins: [], binId: '', day: '', q: '', page: null, selected: null, detail: null, sortDown: false };

// ---- sign in -------------------------------------------------------------
async function start() {
  let token = location.hash.length > 1 ? decodeURIComponent(location.hash.slice(1)) : '';
  if(token.startsWith('invite=')){pendingAccountInvite=token.slice(7);token='';history.replaceState(null,'','/?view=invite');}
  if (token) {
    // The invite's token travels in the part of the address that is never sent to the server.
    // Swap it for a cookie the page cannot read, and take it out of the address bar.
    try {
      const res = await fetch('/v1/session', { method: 'POST', headers: { Authorization: 'Bearer ' + token, 'X-StradaXR': '1' }, credentials: 'same-origin' });
      history.replaceState(null, '', '/'+location.search);
      if (!res.ok) return signedOut(res.status === 401 ? 'This invite is not valid any more. Ask for a new one.' : 'Could not sign in.');
    } catch (e) { return signedOut('Could not reach the server.'); }
  }
  try { state.me = await json('/v1/me'); } catch (e) { return signedOut(); }
  try{await setupLocalCopies();}catch{}
  if(pendingAccountInvite)return showAccountInvitation();
  if (state.me.canManageProjects) {
    if(state.me.accountID && !selectedProject && !studioPage.get('view'))return projectDirectory();
    if(selectedProject) {
      try { state.me=await json('/v1/p/'+encodeURIComponent(selectedProject)+'/me'); }
      catch(err){return projectFrame('Project unavailable',h('p',{},err.message));}
    }
    switch(studioPage.get('view')) {
      case 'new': return newProject();
      case 'projects': return projectDirectory();
      case 'local-copies': return localCopiesPage();
      case 'media-status': return mediaStatusPage();
      case 'accounts': if(state.me.canApproveAccounts)return accountApprovalPage();return projectDirectory();
      case 'settings': if(selectedProject && state.me.canManageCurrentProject) return projectSettings(); return projectDirectory();
      case 'ingest': if(selectedProject && state.me.canManageCurrentProject) return projectIngest(); return projectDirectory();
    }

  }
  if (!state.me.initials && !(state.me.canManageProjects && state.me.projectName)) await askInitials();
  await loadBins();
  buildLayout();
  if(studioPage.get('view')==='faces' && state.me.canNameFaces) {
    setFaceView(true);
    if(studioPage.get('review')==='labels') reviewFaceMatches(null,'','',studioPage.get('asset'));
  }
  else await loadClips();
  if(studioPage.get('view')==='cast')await enterCastBin();
  if(compactReview.matches && history.state?.samClip && document.getElementById('detail'))await openClip(history.state.samClip);
  if (state.me?.projectName && !window.samSample) followProjectScan();
}

async function signedOut(message) {
  await clearLocalCopies();
  collapsePlayer();closeCastBin();clearTimeout(searchTimer);clearTimeout(faceTimer);
  ++faceVersion;++searchVersion;++detailVersion;releasePlayer();
  scrubCache.clear();scrubRequests.clear();
  clearAudioPeakCache();
  return openAccountAccess(message);
}

let pendingInitials;
function askInitials() {
  if (pendingInitials) return pendingInitials;
  pendingInitials = new Promise(resolve => {
    const input = h('input', { maxlength: '4', placeholder: 'e.g. MR', autocomplete: 'off', class: 'initials', 'aria-label': 'Initials' });
    const error = h('div', { class: 'bad' });
    const go = h('button', { class: 'primary', onclick: async () => {
      try {
        const updated = await json('/v1/me/initials?value=' + encodeURIComponent(input.value), { method: 'POST' });
        state.me.initials = updated.initials;
        modal.remove(); pendingInitials = null; resolve();
      } catch (e) { error.textContent = e.message; }
    } }, 'Lock In Initials');
    const modal = h('div', { class: 'modal' }, h('div', { class: 'card' },
      h('h2', {}, 'Choose your initials'),
      h('p', { class: 'dim' }, 'Two to four letters. They are locked to you now and name you in the activity log. Only the owner can change them.'),
      error, h('div', { class: 'row' }, input, go)));
    input.addEventListener('keydown', e => { if (e.key === 'Enter') go.click(); });
    document.body.append(modal); input.focus();
  });
  return pendingInitials;
}

// ---- layout --------------------------------------------------------------
let searchTimer;
const nothingChosen = () => h('div', { class: 'empty' }, icon('film'), h('strong', {}, 'No Clip Selected'), 'Select a clip to preview it. Double-click to open the player.');
function buildLayout() {
  const search = h('input', { type: 'search', placeholder: 'Search footage or dialogue', 'aria-label': 'Search footage, dialogue and visual moments', oninput: e => {
    if(e.target.value.trim()!==state.q && clipBatch.scope!=null) {
      clipBatch.scope=null; clearClipBatch();
    }
    clearTimeout(searchTimer); searchTimer = setTimeout(() => {
      const query=e.target.value.trim();
      if (query !== state.q) { if (state.selected) clearClip(); document.querySelector('.list').scrollTop = 0; }
      state.q=query;
      if (faceView) setFaceView(false);
      loadClips();
    },250);
  } });
  search.addEventListener('keydown',e=>{
    if(e.key!=='Enter') return;
    const m=search.value.trim().match(/^(?:find(?: me)? |show(?: me)? )?(?:all )?clips (?:with|containing) (?:both )?(.+?)[.?!]?$/i);
    if(m) {e.preventDefault(); clearTimeout(searchTimer); enterCastBin(null,m[1].split(/\s+and\s+|\s*,\s*/i).map(n=>n.trim()));}
  });
  const day = h('input', { hidden:!!window.samSample, type: 'date', title: 'Shoot day', 'aria-label': 'Shoot day', onchange: e => { state.day = e.target.value; loadClips(); } });
  const me = state.me;
  app.replaceChildren(h('div', { class: 'window' },
    workspaceSidebar({active:['cast','faces'].includes(studioPage.get('view'))?studioPage.get('view'):'clips',projectName:me.projectName,libraryNav:h('nav',{id:'side','aria-label':'Clip collections'})}),
    h('section', { class: 'content' },
      h('header', { class: 'toolbar' },
        h('div', { class: 'titles' }, h('h1', { id: 'title' }, 'All Clips'), h('div', { class: 'sub', id: 'subtitle' }, ''),
          me.projectName ? h('div',{class:'sub',id:'project-scan-status',role:'status'}) : null),
        day, h('div', { class: 'search' }, search)),
      reviewToolbar(),clipBatchToolbar(),
      h('div', { class: 'list' }, h('section',{id:'cast-bin'}), h('section', {class:'faces', id:'faces', hidden:''}), h('div', { id: 'main' }), h('div', { id: 'visual', tabindex: '-1' })),
      paneDivider('detail')),
    h('aside', { class: 'inspector', id: 'detail', 'aria-label': 'Clip' }, nothingChosen())));
  drawBins();
  if (me.canNameFaces) refreshFaces();
}

async function signOut() {
  try {
    const res = await api('/v1/session/end', { method: 'POST', cache: 'no-store' });
    if (!res.ok) throw new Error();
  } catch {
    const who = document.querySelector('.account .who');
    if (who) who.textContent = 'Could not sign out. Try again.';
    return;
  }
  await clearLocalCopies();
  state.me = null; signedOut('You are signed out.');
}

// ---- bins ----------------------------------------------------------------
async function loadBins() { try { state.bins = await json('/v1/bins'); } catch (e) { state.bins = []; } }
// Folders that hold folders start closed; which ones are open is kept for this session.
const openFolders = (() => { try { return new Set(JSON.parse(sessionStorage.getItem('sam.openFolders') || '[]')); } catch { return new Set(); } })();
let pickedBin = '';
// A finger has no double-click, so a tap opens the bin there.
const opensOnTap = event => compactReview.matches || event.pointerType === 'touch' || matchMedia('(pointer:coarse)').matches;
function setFolderOpen(id, open) {
  if (open) openFolders.add(id); else openFolders.delete(id);
  try { sessionStorage.setItem('sam.openFolders', JSON.stringify([...openFolders])); } catch {}
}
function twirlBin(id) {
  setFolderOpen(id, !openFolders.has(id)); drawBins();
  document.querySelector('.sidebar .item[data-bin="' + CSS.escape(id) + '"]')?.focus({ preventScroll: true });
}
// Marks the bin without redrawing: a redraw between two clicks would swallow the double-click.
function pickBin(id) {
  pickedBin = id;
  for (const el of document.querySelectorAll('[data-bin]')) el.classList.toggle('picked', !!id && el.dataset.bin === id);
}
const childBins = id => state.bins.filter(b => (b.parentID || '') === id);
function binPath(id) {
  const path = [];
  for (let b = state.bins.find(x => x.id === id); b && !path.includes(b); b = state.bins.find(x => x.id === b.parentID)) path.unshift(b);
  return path;
}
// Opens a bin one level down in the tree and shows its contents in the clip area.
// Opening the bin already on show closes it in the tree again.
function openBin(id) {
  const bin = state.bins.find(b => b.id === id);
  const showing = !!id && state.binId === id && !faceView && !castBin && !state.q && !state.day;
  pickedBin = id;
  binPath(id).slice(0, -1).forEach(b => setFolderOpen(b.id, true));
  if (id && childBins(id).length) setFolderOpen(id, !(showing && openFolders.has(id)));
  if (bin?.castPeople) { enterCastBin(bin); return; }
  if (showing) { drawBins(); return; }
  if (castBin) { closeCastBin(); clearClip(); if (state.me.canNameFaces) refreshFaces(); }
  if (faceView) setFaceView(false);
  clearTimeout(searchTimer); state.q = ''; state.day = '';
  document.querySelector('.toolbar input[type=search]').value = '';
  document.querySelector('.toolbar input[type=date]').value = '';
  state.binId = id; drawBins();
  document.querySelector('.list').scrollTop = 0;
  void loadClips();
}
// An open bin lists its own clips and the bins inside it. A search or filter looks through every level below.
const browsingBin = () => !!state.binId && !state.q && !state.day && !Object.keys(reviewFilters).length;
function binTrail() {
  const path = binPath(state.binId), parent = path.at(-2)?.id || '';
  return h('nav', { class: 'bin-trail', 'aria-label': 'Bin path' },
    h('button', { type: 'button', class: 'bin-up', title: 'Up one level', 'aria-label': 'Up one level', onclick: () => openBin(parent) }, '↑'),
    h('button', { type: 'button', onclick: () => openBin('') }, state.me.projectName || 'All Clips'),
    path.map((b, i) => [h('span', { 'aria-hidden': 'true' }, '›'),
      i === path.length - 1 ? h('strong', {}, b.name) : h('button', { type: 'button', onclick: () => openBin(b.id) }, b.name)]));
}
const binEvents = b => ({ 'data-bin': b.id, title: b.name + ' — double-click to open',
  onclick: e => { if (e.detail === 0 || opensOnTap(e)) openBin(b.id); else pickBin(b.id); },
  ondblclick: e => { if (!opensOnTap(e)) openBin(b.id); },
  oncontextmenu: e => sideItemMenu(e, b) });
const binSize = b => [childBins(b.id).length ? plural(childBins(b.id).length, 'folder', 'folders') : null, b.count == null ? null : plural(b.count, 'clip', 'clips')].filter(Boolean).join(' · ');
const binTiles = bins => bins.map(b => h('button', { type: 'button', class: 'clip-tile bin-tile' + (pickedBin === b.id ? ' picked' : ''), ...binEvents(b) },
  h('span', { class: 'clip-poster' }, icon(b.isSmart ? 'smart' : 'folder')), h('strong', {}, b.name), h('small', {}, binSize(b))));
const binRows = (bins, columns) => bins.map(b => h('tr', { class: 'bin-row' + (pickedBin === b.id ? ' picked' : ''), tabindex: '0', ...binEvents(b),
    onkeydown: e => { if (e.key === 'Enter') { e.preventDefault(); openBin(b.id); } } },
  h('td', { class: 'name' }, icon(b.isSmart ? 'smart' : 'folder'), h('span', { class: 'clip-filename' }, b.name)), h('td', {}, b.isFolder ? 'Folder' : 'Bin'),
  h('td', { colspan: String(columns - 2), class: 'num' }, binSize(b))));
function drawBins() {
  const side = document.getElementById('side');
  const children = id => state.bins.filter(b => (b.parentID || '') === id);
  const rows = [];
  // As in Premiere: a click selects a bin, the arrow opens or closes it in the tree, and a double-click opens its contents.
  const item = (label, kind, id, count, depth) => {
    const nested = !!id && children(id).length > 0, bin = id && state.bins.find(b => b.id === id);
    return h('div', { class: 'item d' + Math.min(depth, 4) + (!faceView && (!castBin || castBin.saved?.id===id) && state.binId === id ? ' on' : '') + (id && pickedBin === id ? ' picked' : ''),
      role: 'button', tabindex: '0', 'data-bin': id, 'aria-expanded': nested ? String(openFolders.has(id)) : null,
      onclick: e => { if (!id || opensOnTap(e)) openBin(id); else pickBin(id); },
      ondblclick: e => { if (id && !opensOnTap(e)) openBin(id); },
      onkeydown: e => {
        const rows = [...document.querySelectorAll('.sidebar .item[data-bin]')], at = rows.indexOf(e.currentTarget);
        if (e.key === 'Enter') openBin(id);
        else if (nested && (e.key === 'ArrowRight' && !openFolders.has(id) || e.key === 'ArrowLeft' && openFolders.has(id))) twirlBin(id);
        else if (e.key === 'ArrowDown') rows[at + 1]?.focus();
        else if (e.key === 'ArrowUp') rows[at - 1]?.focus();
        else return;
        e.preventDefault();
      },
      oncontextmenu: e => { if (bin) sideItemMenu(e, bin); },
      title: bin?.location ? label + ' — in ' + bin.location : label },
      h('span', { class: 'twirl' + (nested ? '' : ' leaf'), 'aria-hidden': 'true',
        onclick: nested ? e => { e.stopPropagation(); twirlBin(id); } : () => {}, ondblclick: nested ? e => e.stopPropagation() : () => {} }),
      icon(kind), h('span', { class: 'name' }, label), count == null ? '' : h('span', { class: 'count' }, count));
  };
  updateWorkspaceNavigation(faceView?'faces':castBin?'cast':'clips');
  if(!state.me.projectName){
    rows.push(h('h3', {}, 'Library'), item('All Clips', 'film', '', null, 0));
    if(!state.me.canManageProjects)rows.push(h('button',{class:'item'+(castBin && !castBin.saved?' on':''),onclick:()=>enterCastBin()},icon('smart'),'Cast bins'));
  }
  if (!state.me.projectName && !state.me.canManageProjects && state.me.canNameFaces) rows.push(h('button', {class:'item' + (faceView ? ' on' : ''), onclick: () => setFaceView(true)}, 'Find faces'));
  const walk = (parent, depth) => children(parent).forEach(b => { rows.push(item(b.name, b.isSmart ? 'smart' : 'folder', b.id, b.count, depth)); if (openFolders.has(b.id)) walk(b.id, depth + 1); });
  const tops = children('');
  // Folders mirror the project's source folders on disk and are kept up to date by each scan;
  // Bins are the ones people make.
  const section = (title, list) => {
    if (!list.length) return;
    rows.push(h('h3', {}, title));
    list.forEach(b => { rows.push(item(b.name, b.isSmart ? 'smart' : 'folder', b.id, b.count, 0)); if (openFolders.has(b.id)) walk(b.id, 1); });
  };
  // The folder tree sits directly under the open project's name and follows the disk. A project with
  // one root folder shows that folder's contents, so the project name is not repeated beneath itself.
  const walkInto = (list, parent, depth) => children(parent).forEach(b => { list.push(item(b.name, b.isSmart ? 'smart' : 'folder', b.id, b.count, depth)); if (openFolders.has(b.id)) walkInto(list, b.id, depth + 1); });
  const topFolders = tops.filter(b => b.isFolder), folderRows = [];
  if (topFolders.length === 1 && children(topFolders[0].id).length) walkInto(folderRows, topFolders[0].id, 1);
  else topFolders.forEach(b => { folderRows.push(item(b.name, 'folder', b.id, b.count, 1)); if (openFolders.has(b.id)) walkInto(folderRows, b.id, 2); });
  const currentProject = document.querySelector('.workspace-project.is-current');
  let projectFolders = document.getElementById('project-folders');
  if (currentProject) {
    if (!projectFolders || projectFolders.previousElementSibling !== currentProject) {
      projectFolders?.remove();
      projectFolders = h('div', { id: 'project-folders', 'aria-label': 'Project folders' });
      currentProject.after(projectFolders);
    }
    projectFolders.replaceChildren(...folderRows);
  } else {
    // The project list has not loaded yet, or this page has none: keep the folders in the lower list.
    projectFolders?.remove();
    if (folderRows.length) rows.push(h('h3', {}, 'Folders'), ...folderRows);
  }
  section('Bins', tops.filter(b => !b.isFolder));
  side.replaceChildren(...rows);
}

// ---- clip table ----------------------------------------------------------
let searchVersion = 0, detailVersion = 0, upgradeIdleInspector;
function visualMatches(result, title, select = m => openClip(m.assetID, m.seconds)) {
  const buttons = result.moments.map(m => h('button', { class: 'moment', onclick: () => select(m) },
    h('img', { src: 'data:image/jpeg;base64,' + m.thumbnail, alt: '', loading: 'lazy' }),
    h('span', {}, h('strong', {}, m.fileName), h('small', {}, m.timecode))));
  return [h('h3', {}, buttons.length ? title + ' (' + buttons.length + ')' : title),
    result.message ? h('p', { class: 'dim', role: 'status' }, result.message) : h('div', { class: 'moments' }, buttons)];
}
// Visual matches arrive seconds after the catalog matches, so they go below them and never move a clip
// under the pointer. The heading above says how the search is going and jumps down to them.
let visualProgress = { text: '', count: 0 };
function visualJump() {
  const { text, count } = visualProgress;
  return h('span', { id: 'visual-jump', role: 'status' }, count ? h('button', { type: 'button', onclick: () => {
    const box = document.getElementById('visual');
    box.scrollIntoView({ block: 'start' }); box.focus({ preventScroll: true });
  } }, text) : text);
}
function showVisualProgress(text, count = 0) {
  visualProgress = { text, count };
  document.getElementById('visual-jump')?.replaceWith(visualJump());
}
async function loadVisual(params, version) {
  const box = document.getElementById('visual');
  box.replaceChildren(); showVisualProgress('');
  if (!state.q || (state.me?.projectName && !state.me.initials)) return;
  box.textContent = 'Searching visual moments…'; showVisualProgress(box.textContent);
  try {
    const result = await json('/v1/visual-search?' + queryString(params));
    if (version !== searchVersion || !box.isConnected) return;
    box.replaceChildren(...visualMatches(result, 'Visual matches'));
    const found = result.moments.length;
    showVisualProgress(found ? 'Visual matches (' + found + ')' : result.message || 'No visual matches', found);
  } catch (e) {
    if (version !== searchVersion || !box.isConnected) return;
    if (e instanceof AuthError) return signedOut();
    box.textContent = 'Visual search unavailable.'; showVisualProgress(box.textContent);
  }
}
// Poll the current project without fetching proxy files or resetting the player.
function followProjectScan() {
  const status = document.getElementById('project-scan-status');
  if (!status) return;
  let timer, checking = false, lastPosterRevision, lastRemoval, lastAvailabilityCheck = 0;
  async function update() {
    clearTimeout(timer);
    if (!status.isConnected) { document.removeEventListener('visibilitychange', update); return; }
    if (checking || document.hidden) return;
    checking = true;
    let delay = 15000;
    try {
      const info = await json('/v1/info');
      if (!status.isConnected) return;
      if (info.scanning) delay = 2500;
      status.textContent = info.scanning ? 'Scanning subfolders · '+clipCountText(info.assetCount)+' catalogued' : '';
      const posterRevision = info.posterRevision ?? info.posterCount;
      const thumbnailsChanged = lastPosterRevision != null && lastPosterRevision !== posterRevision;
      lastPosterRevision = posterRevision;
      const removal = info.sourceRemovalRevision || '';
      const removed = lastRemoval !== undefined && removal !== lastRemoval;
      if (removed) {
        const selected = state.selected;
        if (selected && (await api('/v1/assets/'+encodeURIComponent(selected))).status === 404 && state.selected === selected) {
          if (playerReturn) returnToBin();
          clearClip();
        }
        await loadBins(); drawBins();
        if (castBin) await refreshCastBin();
        if (faceView) await refreshFaces();
      }
      lastRemoval = removal;
      if (!faceView && !castBin && !playerReturn && (removed || (state.page && !state.q && !state.binId && !state.day && !Object.keys(reviewFilters).length && state.page.total !== info.assetCount))) {
        await loadClips(state.page?.offset || 0);
      } else if (castBin && thumbnailsChanged && !removed) {
        await refreshCastBin();
      } else if (!faceView && !castBin && state.page?.items.length && (thumbnailsChanged || Date.now() - lastAvailabilityCheck >= 12000)) {
        lastAvailabilityCheck = Date.now();
        await refreshVisibleClipAvailability();
      }
      const selected = state.selected, page = castBin ? castBin.page : state.page;
      if (thumbnailsChanged && !faceView && selected && state.detail?.asset.id === selected && !page?.items.some(a => a.id === selected)) {
        const version = detailVersion;
        const detail = await json('/v1/assets/'+encodeURIComponent(selected));
        if (version === detailVersion) refreshInspectorPoster(detail.asset, detail);
      }
    } catch (error) {
      if (error instanceof AuthError && status.isConnected) signedOut('Your session ended. Open your invite link again.');
    } finally {
      checking = false;
      if (status.isConnected) timer = setTimeout(update, delay);
      else document.removeEventListener('visibilitychange', update);
    }
  }
  document.addEventListener('visibilitychange', update);
  void update();
}

function clipFilterParams() {
  const params = new URLSearchParams(reviewFilters);
  if (state.binId) params.set('bin', state.binId);
  if (state.day) { params.set('day', state.day); params.set('utcOffset', String(-new Date().getTimezoneOffset())); }
  return params;
}
function clipPageParams(offset) {
  const params = clipFilterParams();
  params.set('limit', '500');
  params.set('offset', String(offset));
  if (state.me.projectName) params.set('view','catalog');
  if (state.q) params.set('q', state.q);
  if (browsingBin()) params.set('direct', '1');
  return params;
}
async function refreshVisibleClipAvailability() {
  const page = state.page, version = searchVersion;
  const updated = await json('/v1/assets?' + queryString(clipPageParams(page.offset)));
  if (version === searchVersion && state.page === page && !faceView && !castBin) updateClipAvailability(updated.items,true);
}
// keepVisual: the search is the same and only a clip's marks changed, so its visual matches stay in place.
async function loadClips(offset = 0, keepVisual = false) {
  keepVisual = keepVisual && visualProgress.count > 0 && !Object.keys(reviewFilters).length;
  const version = ++searchVersion;
  const main = document.getElementById('main');
  const params = clipPageParams(offset);
  const scope = queryString(clipBatchParams());
  if(clipBatch.scope!==scope) {
    clipBatch.scope=null;
    clearClipBatch();
  }
  const similar = document.getElementById('similar-shots');
  if (similar?.hasAttribute('data-scope') && similar.dataset.scope !== queryString(clipFilterParams())) {
    similar.hidden = true;
    similar.removeAttribute('data-scope');
    similar.replaceChildren();
  }
  if (!state.page) main.replaceChildren(h('div',{class:'empty',role:'status'},'Loading clips…'));
  if (!keepVisual) { document.getElementById('visual').replaceChildren(); showVisualProgress(''); }
  try {
    const page = await json('/v1/assets?' + queryString(params));
    if (version !== searchVersion || !main.isConnected) return;
    if(offset && page.total<=offset) return loadClips(Math.floor(Math.max(0,page.total-1)/500)*500);
    state.page = page;
    clipBatch.scope = scope;
    const selection = page.items.find(a => a.id === state.selected);
    if (selection) refreshInspectorPoster(selection);
    if (state.q && !page.castName && !window.samSample && !keepVisual) void loadVisual(params, version);
  }
  catch (e) { if (version !== searchVersion || !main.isConnected) return; if (e instanceof AuthError) return signedOut('Your session ended. Open your invite link again.'); main.replaceChildren(h('div', { class: 'empty bad' }, e.message)); return; }
  drawClips();
}

// Left out of the list while its pane is narrow.
const minorColumns = new Set(['Review', 'Reel', 'Picture', 'Start']);
function drawClips() {
  const main = document.getElementById('main');
  const page = state.page;
  const bin = state.bins.find(b => b.id === state.binId);
  const inside = browsingBin() && !page.offset ? childBins(state.binId) : [];
  const trail = state.binId ? [binTrail()] : [];
  if (faceView || castBin) return;
  document.getElementById('title').textContent = page.castName ? 'Cast · '+page.castName : state.q ? 'Search results' : bin ? bin.name : 'All Clips';
  document.getElementById('subtitle').textContent = state.q && !page.castName ? (bin ? bin.name : 'All clips') : (inside.length ? plural(inside.length, 'folder', 'folders') + ' · ' : '') + plural(page.total, 'clip', 'clips');
  if (state.q && !page.items.length) {
    main.replaceChildren(...trail, h('p', { class: 'catalog-note' }, page.castName ? 'No appearances match the current filters.' : 'No matching names, dialogue or tags.'));
    renderClipBatch();
    return;
  }
  if (!page.items.length && !inside.length) {
    const filtered = state.q || state.day || state.binId || Object.keys(reviewFilters).length;
    main.replaceChildren(...trail, h('div', { class: 'empty' }, icon('film'), h('strong', {}, state.q ? 'No catalog text matches' : filtered ? 'No Results' : 'No Clips Yet'),
      state.q ? '' : browsingBin() ? 'This bin is empty.' : filtered ? 'No clips match the current filters.' : (state.me.projectName ? 'Clips appear here as the project scan catalogues files in the selected folder and its subfolders.' : 'Add media to the studio catalog to see it here.')));
    renderClipBatch();
    return;
  }
  const hasHits = !!Object.keys(page.matches || {}).length;
  const showProxySize = page.items.some(a => a.proxy);
  const head = ['Name', 'Media type', ...(hasHits ? ['Match'] : []), ...(state.me.projectName?['Review']:[]), 'Reel', 'Picture', 'Duration', 'Start', ...(showProxySize ? ['Proxy size'] : [])];
  const tiles = state.me.projectName && clipLayout==='thumbnails';
  const rows = tiles ? [] : page.items.map(a => {
    const hit = page.matches?.[a.id];
    return h('tr', { class: state.selected === a.id ? 'on' : '', 'data-asset':a.id, tabindex:'0',
      onclick: event => chooseCatalogClip(event,a,hit),
      ondblclick: event => { if(!event.metaKey && !event.ctrlKey)expandPlayer(a.id,hit?.timeSeconds); },
      onkeydown:e=>{ if(e.key==='Enter'){e.preventDefault();expandPlayer(a.id,hit?.timeSeconds);} } },
    h('td', { class: 'name', title: a.notes ? a.fileName + ' — ' + a.notes : a.fileName },
      clipThumbnail(a,true),h('span',{class:'clip-name-info'},h('span',{class:'clip-filename'},a.fileName),clipAvailabilityGroup(a))),
    h('td',{},a.mediaKind),
    hasHits ? h('td', {}, hit ? searchHitLabel(a,hit) : '—') : null,
    state.me.projectName ? h('td',{class:'minor'},reviewLabels(a.review).join(' · ') || '—') : null,
    h('td', {class:'minor'}, a.reelName || '—'),
    h('td', {class:'minor'}, a.mediaKind==='Audio'?'—':a.mediaKind==='Image'?pictureSize(a):pictureSize(a) + ' · ' + fps(a)), h('td', { class: 'num' }, a.isImage?'—':clock(a.durationSeconds)), h('td', { class: 'num minor' }, a.mediaKind==='Video'?a.startTimecode:'—'),
    showProxySize ? h('td', { class: 'num' }, a.proxy ? bytes(a.proxy.bytes) : '—') : null);
  });
  main.replaceChildren(...trail, ...(state.q ? [h('div', { class: 'catalog-note catalog-heading' }, h('h3', {}, 'Catalog matches (' + page.total + ')'), visualJump())] : []), tiles ? clipTiles(page, binTiles(inside)) : h('table', {}, h('thead', {}, h('tr', {}, head.map(t => h('th', { class: minorColumns.has(t) ? 'minor' : '' }, t)))), h('tbody', {}, binRows(inside, head.length), rows)),
    page.total > page.items.length ? h('div', { class: 'more bin-pages' },
      h('button',{disabled:!page.offset,onclick:()=>changePage(Math.max(0,page.offset-500))},'Previous'),
      (page.offset+1)+'–'+(page.offset+page.items.length)+' of '+page.total,
      h('button',{disabled:page.offset+page.items.length>=page.total,onclick:()=>changePage(page.offset+500)},'Next')) : '');
  renderClipBatch();
}
async function changePage(offset) { await loadClips(offset); document.querySelector('.list').scrollTop=0; }
function posterURL(a) {
  const params = { revision: a.sourceRevision || a.originalBytes };
  if (a.posterRevision) params.poster = a.posterRevision;
  return '/v1/assets/'+encodeURIComponent(a.id)+'/poster?'+queryString(params);
}
const fps = a => { const v = a.frameRateNum / a.frameRateDen; return (Math.abs(v - Math.round(v)) < 0.001 ? Math.round(v) : v.toFixed(3)) + 'p'; };
const pictureSize = a => a.width > 0 && a.height > 0 ? a.width + '×' + a.height : 'Size unknown';

// ---- clip detail and player ----------------------------------------------
const sourceTC = (a, s) => timecode(a.startTimecodeFrames + Math.round(s * a.frameRateNum / a.frameRateDen), a.frameRateNum, a.frameRateDen, a.dropFrame);
const unavailableClip = (a, detail) => detail.sourceOnline===false?'Source offline.':a.isImage?'Still image.':'Playback needs a compatible original or a verified proxy.';
function stillClipPreview(a, detail) {
  return a.hasPoster ? h('img',{class:'still-preview',src:posterURL(a),alt:'Clip thumbnail'}) : h('div',{class:'unavailable'},unavailableClip(a, detail));
}
function updatePosterMetadata(asset, incoming) {
  const hasPoster = incoming.hasPoster ?? (incoming.posterRevision ? true : undefined);
  if (hasPoster == null || (asset.hasPoster === hasPoster && asset.posterRevision === incoming.posterRevision)) return false;
  asset.hasPoster = hasPoster;
  asset.posterRevision = incoming.posterRevision;
  return true;
}
function refreshInspectorPoster(incoming, latestDetail = null) {
  const detail = state.detail;
  const asset = detail?.asset;
  if (asset?.id !== incoming.id || state.selected !== incoming.id) return;
  const viewer = document.querySelector('#detail .viewer');
  if (!viewer) return;
  const changed = updatePosterMetadata(asset, incoming);
  if (changed) {
    const video = viewer.querySelector('video');
    if (!video) viewer.replaceChildren(stillClipPreview(asset, detail));
    else if (asset.hasPoster) video.poster = scopedURL(posterURL(asset));
    else video.removeAttribute('poster');
  }
  if (changed || incoming.proxyOnline === true || incoming.proxy) void upgradeIdleInspector?.(latestDetail);
}

function releasePlayer() {
  clearTimeout(dialogueRefreshTimer);
  upgradeIdleInspector = null;
  const old = keys.video;
  keys.video = null; keys.toggle = null; keys.step = null;
  if (old) { old.pause(); old.removeAttribute('src'); old.load(); }
}

let playerReturn;
function expandPlayer(id, moment) {
  const box=document.getElementById('detail');
  if (!box || playerReturn) return;
  playerReturn={trigger:document.activeElement, scroll:document.querySelector('.list').scrollTop};
  history.pushState({...history.state,samPlayer:true},'');
  box.classList.add('full-player');
  box.setAttribute('role','dialog'); box.setAttribute('aria-modal','true'); box.tabIndex=-1;
  for (const el of document.querySelectorAll('.window > .sidebar,.window > .content')) el.inert=true;
  if (state.selected!==id) void openClip(id,moment);
  const back=box.querySelector('.player-back');
  (back || box).focus({preventScroll:true});
  const video=box.querySelector('video');
  if (video?.currentSrc && video.readyState>=2) void video.play().catch(()=>{});
}
function collapsePlayer() {
  if (!playerReturn) return;
  const saved=playerReturn; playerReturn=null;
  const box=document.getElementById('detail');
  box?.classList.remove('full-player'); box?.removeAttribute('role'); box?.removeAttribute('aria-modal');
  box?.querySelector('video')?.pause();
  for (const el of document.querySelectorAll('.window > .sidebar,.window > .content')) el.inert=false;
  const list=document.querySelector('.list');
  if(list) list.scrollTop=saved.scroll;
  if(saved.trigger?.isConnected) saved.trigger.focus({preventScroll:true});
}
function returnToBin() { if(history.state?.samPlayer) history.back(); else collapsePlayer(); }
window.addEventListener('popstate',e=>{
  collapsePlayer();
  if(e.state?.samClip) {
    if(e.state.samClip!==state.selected)void openClip(e.state.samClip);
  } else if(document.querySelector('.window.clip-selected')) {
    const id=state.selected;
    clearClip();
    document.querySelector('[data-asset="'+CSS.escape(id)+'"]')?.focus({preventScroll:true});
  }
});
document.addEventListener('keydown',e=>{ if(e.key==='Escape' && playerReturn){e.preventDefault();returnToBin();} });

// Camera RAW that only Resolve decodes; keep in step with FormatIdentity.resolveRenderedRAW.
const resolveRenderedRAW = a => ['Sony X-OCN','ARRIRAW'].some(p => (a.formatName || '').startsWith(p));
async function openClip(id, moment = null, rangeEnd = null, options = {}) {
  const {similarResults, refreshedDetail, fromScrub = false} = options;
  const version = ++detailVersion;
  const enteringDetail=compactReview.matches && !playerReturn && !document.querySelector('.window.clip-selected');
  releasePlayer();
  state.selected = id;
  document.querySelectorAll('#main [data-asset]').forEach(row=>row.classList.toggle('on',row.dataset.asset===id));
  const box = document.getElementById('detail');
  const compactBack=h('button',{type:'button',class:'compact-back',onclick:()=>{
    if(history.state?.samClip)history.back();else clearClip();
  }},'‹ Back to clips');
  if(compactReview.matches && !playerReturn) {
    box.closest('.window').classList.add('clip-selected');
    if(!history.state?.samClip)history.pushState({samClip:id},'');
    else if(history.state.samClip!==id)history.replaceState({samClip:id},'');
  }
  const previousScroll = refreshedDetail ? box.scrollTop : 0;
  const restoreCompactBack = refreshedDetail && document.activeElement?.classList.contains('compact-back') && box.contains(document.activeElement);
  if (!refreshedDetail) {
    box.replaceChildren(compactBack,h('div', { class: 'empty' }, 'Loading…'));
    box.scrollTop = 0;
  }
  let d = refreshedDetail;
  try { d ??= await json('/v1/assets/' + encodeURIComponent(id)); } catch (e) { if (version === detailVersion) box.replaceChildren(compactBack,h('div', { class: 'empty bad' }, e.message)); return; }
  if (version !== detailVersion || !box.isConnected) return;
  state.detail = d;
  if (d.recoveredClip) {
    const recovered = d.recoveredClip;
    const back=h('button',{class:'player-back',onclick:returnToBin},'← Back to clips');
    box.replaceChildren(compactBack,back,h('div',{class:'empty'},icon('film'),
      h('strong',{},'Complete clip available'),
      'S.A.M. verified this incomplete copy against '+recovered.fileName+'.',
      h('button',{type:'button',onclick:()=>openClip(recovered.id)},'Open complete clip')));
    if(enteringDetail)compactBack.focus({preventScroll:true});
    if(playerReturn)back.focus({preventScroll:true});
    return;
  }
  const a = d.asset;
  if(state.me.projectName)updateClipAvailability([{id:a.id,sourceOnline:d.sourceOnline ?? a.sourceOnline,
    hasRegisteredProxy:a.hasRegisteredProxy ?? (a.proxy || d.registeredProxyUnavailable ? true : undefined),
    proxyOnline:a.proxy ? true : d.registeredProxyUnavailable ? false : a.proxyOnline,
    registeredProxyUnavailable:d.registeredProxyUnavailable ?? a.registeredProxyUnavailable,
    hasPoster:a.hasPoster,posterRevision:a.posterRevision}]);
  const frame = a.frameRateDen / a.frameRateNum;
  const start = Number.isFinite(moment) ? Math.max(0, Math.min(moment, Math.max(0, a.durationSeconds - frame))) : null;
  const preview = start != null && !fromScrub;
  const end = preview ? Math.min(a.durationSeconds, start + 2, rangeEnd > start ? rangeEnd : Infinity) : a.durationSeconds;
  const video = h('video', { controls: !preview, preload: 'metadata', playsinline: '' });
  if (a.hasPoster) video.poster=scopedURL(posterURL(a));
  const original=!a.proxy && d.sourceOnline!==false && d.originalPlaybackType;
  const daily=!a.proxy && d.dailyPreviewName;
  const reviewOnly=d.canPrepareBrowserPlayback && !a.proxy && !original && !daily && d.sourceOnline!==false;
  const playable=!!a.proxy || !!original || !!daily || reviewOnly;
  const input = a.proxy ? 'proxy' : daily ? 'daily' : 'original';
  const playbackLabel=h('div',{class:'dim'},a.proxy?'Verified proxy':daily?'Daily preview · '+daily:original?'Source · full resolution':'Source · browser preview');
  const back=h('button',{class:'player-back',onclick:returnToBin},'← Back to '+(castBin?.saved?.name || (castBin?'Cast bin':state.bins.find(b=>b.id===state.binId)?.name) || 'All Clips'));
  // Separately recorded sound for this clip. It plays unless camera sound is chosen.
  const masters = a.proxy && !window.samSample ? d.masterAudio || [] : [];
  let master = state.cameraSound ? null : masters[0] || null;
  // Until the player is ready a choice only decides what it will open with.
  let chooseSound = sound => { master = sound; showSound(); };
  const soundNote = h('div',{class:'dim',role:'status'});
  const soundSelect = masters.length ? h('select',{onchange:()=>{
    state.cameraSound = !soundSelect.value;
    chooseSound(masters.find(m=>m.id===soundSelect.value) || null);
  }},...masters.map(m=>h('option',{value:m.id},'Master · '+m.fileName)),h('option',{value:''},'Camera sound')) : null;
  const showSound = note => {
    if (!soundSelect) return;
    soundSelect.value = master?.id || '';
    soundNote.textContent = note || (!master || master.covered >= 0.995 ? '' :
      'Master audio covers '+Math.max(1,Math.floor(master.covered*100))+'% of this clip'+(master.startsAt >= 1 ? ', from '+sourceTC(a,master.startsAt) : '')+'.');
    soundNote.hidden = !soundNote.textContent;
  };
  showSound();
  const tc = h('div', { class: 'tc' }, start != null ? sourceTC(a, start) : a.startTimecode);
  const status = h('div', { class: 'status', role: 'status' });
  const play = h('button', { class: 'primary', disabled: true, onclick: () => toggle() }, 'Play match');
  const current = () => version === detailVersion && box.isConnected;
  const audioMeter = playable && (a.audioChannels > 0 || a.proxy && d.masterAudio?.length) && !window.samSample ? makeAudioMeter(a.audioChannels || 2) : null;
  const meterInput = audioMeter ? videoAudioMeter(video,audioMeter,a,input,current) : null;
  let usedPlayer = false;
  if (start == null && !a.proxy && a.mediaKind === 'Video') {
    let checkingProxy = false;
    video.addEventListener('play', () => { usedPlayer = true; });
    video.addEventListener('seeking', () => { if (video.currentTime !== 0) usedPlayer = true; });
    // WebKit can keep the decoded original frame after the poster changes.
    const idle = () => {
      const focus = document.activeElement;
      return current() && !playerReturn && !usedPlayer && video.paused && !video.seeking &&
        video.currentTime === 0 && !video.played.length &&
        (!box.contains(focus) || focus.classList.contains('compact-back')) &&
        ![...box.querySelectorAll('.moment-tag input')].some(i => i.value.trim() !== i.defaultValue);
    };
    upgradeIdleInspector = async latest => {
      if (checkingProxy || !idle()) return;
      checkingProxy = true;
      try {
        const detail = latest ?? await json('/v1/assets/' + encodeURIComponent(id));
        if (detail.asset.id === id && detail.asset.proxy && idle()) void openClip(id, null, null, {refreshedDetail:detail});
      } catch {
        // A later availability check can retry a transient lookup failure.
      } finally { checkingProxy = false; }
    };
  }
  const canFindSimilar = !window.samSample && a.mediaKind === 'Video' && !!a.proxy;
  const similar = similarResults || (canFindSimilar ? h('section', { id: 'similar-shots', class: 'group', 'aria-label': 'Similar shots', hidden: '' }) : null);
  const findSimilar = canFindSimilar ? h('button', { type: 'button', 'aria-controls': 'similar-shots',
    onclick: async e => {
      const button = e.currentTarget;
      const at = start ?? (Number.isFinite(video.currentTime) ? Math.max(0, video.currentTime) : 0);
      const params = clipFilterParams(), scope = queryString(params);
      params.set('similar', a.id);
      params.set('at', String(at));
      const responseIsCurrent = () => current() && similar.dataset.scope === scope && scope === queryString(clipFilterParams());
      button.disabled = true;
      similar.dataset.scope = scope;
      similar.hidden = false;
      similar.replaceChildren(h('p', { class: 'dim', role: 'status' }, 'Finding similar shots…'));
      similar.scrollIntoView({ block: 'nearest' });
      try {
        if (!state.me.initials) await askInitials();
        if (!responseIsCurrent()) return;
        const result = await json('/v1/visual-search?' + queryString(params));
        if (!responseIsCurrent()) return;
        const [heading, matches] = visualMatches(result, 'Similar shots', m => openClip(m.assetID, m.seconds, null, {similarResults:similar}));
        similar.replaceChildren(heading, h('p', { class: 'similar-reference dim' }, a.fileName + ' · ' + sourceTC(a, at)), matches);
      } catch (error) {
        if (!responseIsCurrent()) return;
        if (error instanceof AuthError) return signedOut();
        similar.replaceChildren(h('p', { class: 'dim', role: 'status' }, 'Similar shots are unavailable. Try again.'));
      } finally {
        if (current()) button.disabled = false;
      }
    }
  }, 'Find Similar') : null;
  let cued = false, finished = false, waitingSeek = null;
  const stop = () => {
    if (!current() || !preview || finished) return;
    finished = true; video.pause();
    video.currentTime = Math.max(start, end - frame);
    play.textContent = 'Replay match';
  };
  const monitor = () => {
    if (!current() || video.paused || !preview) return;
    if (video.currentTime >= end - 0.005) stop();
    else requestAnimationFrame(monitor);
  };
  const tryPlay = () => {
    if (!current()) return;
    video.play().catch(() => {
      if (current() && preview && video.paused) status.textContent = 'Press Play match to preview.';
    });
  };
  const toggle = () => {
    if (!cued) return;
    if (!video.paused) { video.pause(); return; }
    if (preview && (finished || video.currentTime >= end - frame || video.currentTime < start)) {
      finished = false; video.currentTime = start;
    }
    tryPlay();
  };
  video.addEventListener('playing', () => {
    if (!current()) return;
    if (preview) { status.textContent = ''; play.textContent = 'Pause match'; monitor(); }
  });
  video.addEventListener('pause', () => {
    if (!current() || !preview) return;
    if (video.currentTime >= end - frame && !finished) stop();
    play.textContent = finished ? 'Replay match' : 'Play match';
  });
  video.addEventListener('ended', stop);
  const update = () => {
    if (!current() || !cued) return;
    tc.textContent = sourceTC(a, video.currentTime);
    if (preview && !video.paused && video.currentTime >= end) stop();
  };
  video.addEventListener('timeupdate', update); video.addEventListener('seeked', update);
  const query = state.q.toLowerCase();
  // Moves the open clip without starting or stopping it. A short match opens in full there; a clip still loading goes there once it can.
  const seekTo = seconds => {
    if (!current() || !playable) return;
    if (preview) { void openClip(id, seconds, null, {fromScrub:true}); return; }
    if (!cued) { waitingSeek = seconds; return; }
    usedPlayer = true; finished = false;
    video.currentTime = Math.max(0, Math.min(end - frame, seconds));
  };

  const names = new Map((d.cast || []).filter(p=>p.name).map(p=>[p.personID,p.name]));
  const dialogue = state.me.projectName && !window.samSample
    ? projectClipDialogue(a,d,video,playable,current,(s,words,at)=>dialogueLine(s,id,words,!!d.canManageCast,names,at),seekTo) : null;
  const transcript = dialogue ? [] : d.transcript.map(s=>dialogueLine(s,id,query,!!d.canManageCast,names));
  const markers = d.markers.map(m => h('div', { class: 'seg', onclick: () => openClip(id, m.inFrame * frame) },
    h('span', { class: 't' }, timecode(a.startTimecodeFrames + m.inFrame, a.frameRateNum, a.frameRateDen, a.dropFrame)), h('span', {}, [m.name, m.note].filter(Boolean).join(' — '))));
  const rangesByTag = new Map();
  // What S.A.M. found by itself is listed apart from tags people wrote.
  const isFound = t => !!state.me.projectName && !t.userEdited && ['label','text'].includes(t.kind);
  for (const t of d.tags.filter(t => t.kind !== 'shot' && !isFound(t)).sort((x,y) => x.startSeconds - y.startSeconds)) {
    const key = JSON.stringify([t.kind, t.label]);
    if (!rangesByTag.has(key)) rangesByTag.set(key, {label:t.label, ranges:[]});
    const ranges = rangesByTag.get(key).ranges, last = ranges[ranges.length - 1];
    if (last && t.startSeconds <= last.end) last.end = Math.max(last.end, t.endSeconds);
    else ranges.push({start:t.startSeconds, end:t.endSeconds});
  }
  const tagRows = Array.from(rangesByTag.values(), ({label, ranges}) => {
    const buttons = ranges.map(({start, end}) => h('button', {onclick: () => openClip(id, start, end)},
      sourceTC(a, start) + (end > start ? ' – ' + sourceTC(a, end) : '')));
    if (ranges.length === 1) return h('div', {class:'tag-entry'}, label, buttons);
    return h('details', {class:'tag-ranges'}, h('summary', {}, label + ' · ' + ranges.length + ' moments'), h('div', {class:'row'}, buttons));
  });

  const foundGroup = foundInPicture(a, d.tags.filter(isFound), (start, end) => openClip(id, start, end));
  const tagForm=state.me.projectName && (state.me.canManageCurrentProject || state.me.projectRole==='editor') ? reviewTagForm(id,video,a) : null;
  const dl = h('button', { disabled: !a.proxy, onclick: async () => {
    status.textContent = 'Preparing your copy…';
    if (await ready(a.proxy.id, status)) { const link = h('a', { href: '/v1/proxies/' + a.proxy.id, download: a.proxy.fileName }); document.body.append(link); link.click(); link.remove(); status.textContent = 'Downloading ' + a.proxy.fileName; }
  } }, a.proxy ? 'Download Proxy (' + bytes(a.proxy.bytes) + ')' : (d.registeredProxyUnavailable ? 'Proxy unavailable' : 'No Proxy Yet'));

  const castBox = h('div', { class: 'group' });
  const group = (title, ...kids) => h('div', { class: 'group' }, title ? h('h3', {}, title) : null, kids);
  box.replaceChildren(...[
    compactBack,back,
    h('div', { class: 'viewer' }, playable ? video : stillClipPreview(a, d), audioMeter?.element),
    h('div', { class: 'transport' }, tc, h('span', { class: preview ? 'hint' : 'hint keyboard-hint' }, preview ? 'Match preview · ends at ' + sourceTC(a, end) : 'Space plays · J K L · ← → step a frame'),dialogue?.toggle),
    preview ? group(null, h('div', { class: 'row' }, play, h('button', { onclick: () => openClip(id) }, 'Open full clip'))) : null,
    h('div', { class: 'head' }, h('h2', {}, a.fileName),
      h('div', { class: 'dim' }, ['Source', a.formatName, a.mediaKind==='Audio'?null:pictureSize(a), a.mediaKind==='Video'?fps(a):null, a.isImage?null:clock(a.durationSeconds)].filter(Boolean).join(' · ')),
      d.sourceOnline != null ? h('div',{class:d.sourceOnline?'dim':'bad'}, d.sourceOnline ? 'Source online' : 'Source offline') : null,
      playable ? playbackLabel : null,
      soundSelect ? h('label',{class:'review-choice'},h('span',{},'Sound'),soundSelect) : null, soundSelect ? soundNote : null,
      h('div',{class:'row'}, h('button',{class:'expand-player',onclick:()=>expandPlayer(id,start)},'Open player'), findSimilar),
      d.registeredProxyUnavailable ? h('div',{class:'bad'},'Proxy unavailable · check managed storage') : null,
      !playable && !d.registeredProxyUnavailable && resolveRenderedRAW(a) ?
        h('p',{class:'dim'},a.formatName.startsWith('Sony X-OCN') ?
          'This X-OCN clip needs a matched daily or a registered proxy for browser playback.' :
          'This camera RAW clip needs a registered proxy for browser playback.') : null,
      selectedProject && state.me.canManageProjects && !a.proxy && resolveRenderedRAW(a) ?
        h('button',{onclick:async e=>{
          const button=e.currentTarget; button.disabled=true;
          try {
            const r=await json('/v1/projects/'+encodeURIComponent(selectedProject)+'/previews?'+queryString({asset:a.id}),{method:'POST'});
            status.textContent=r.queued?'Queued in Resolve.':'Checking preview…';
            while (current()) {
              await sleep(3000);
              if (!current()) break;
              const latest=await json('/v1/assets/'+encodeURIComponent(a.id));
              if (!current()) break;
              if (latest.asset.proxy) { await openClip(a.id,moment,rangeEnd); break; }
              const jobs=(await json('/v1/projects/'+encodeURIComponent(selectedProject))).previews;
              if (!current()) break;
              status.textContent=jobs.detail || 'Waiting for Resolve…';
              if (!jobs.queued && !jobs.running) {button.disabled=false;break;}
            }
          } catch(err){status.textContent=err.message;button.disabled=false;}
        }},daily?'Generate preview for this clip':'Prepare playback with Resolve') : null,
      status, !window.samSample && state.me.projectRole !== 'viewer' ? h('div', { class: 'row' }, dl) : null),
    similar,
    state.me.projectName ? reviewInspector(a) : null,
    (tagRows.length || tagForm) ? group('Tags',tagForm,...tagRows) : null,
    foundGroup,
    dialogue?.section,
    group('Information', h('dl', {}, dt('Media type',a.mediaKind), dt('Reel', a.reelName || '—'), dt('Start timecode', a.mediaKind==='Video'?a.startTimecode + (a.dropFrame ? ' DF' : ''):'—'), dt('Audio', a.audioChannels + ' channels'),
      d.sourceOnline===false && d.lastKnownSourcePath ? dt('Last known source path',d.lastKnownSourcePath) : null,
      dt('Source size', bytes(a.originalBytes)), a.proxy && a.proxy.megabitsPerSecond ? dt('Proxy', a.proxy.megabitsPerSecond.toFixed(1) + ' Mbps') : '')),
    d.usesClock && (tagForm || d.clockCorrection) ? group('Corrected start timecode',
      h('p',{class:'dim'},d.clockCorrection ? (tagForm?'':d.clockCorrection.startTimecode+'. ')+'Set by '+d.clockCorrection.setBy+' to match the other cameras. Exports keep '+a.startTimecode+'.' :
        'If this camera was not in sync, enter the start time it should have had. Exports keep the recorded timecode.'),
      tagForm ? clockForm(a,d.clockCorrection) : null) : null,
    a.mediaKind==='Video' && d.canManageCast && d.faceStatus ? group('Face scan',h('p',{class:'dim'},d.faceStatus)) : null,
    castBox,
    a.notes ? group('Notes', h('p', {}, a.notes)) : null,
    markers.length ? group('Markers', markers) : null,
    transcript.length ? group('Dialogue', transcript) : null].filter(Boolean));

  if(enteringDetail || restoreCompactBack)compactBack.focus({preventScroll:true});
  if(refreshedDetail)box.scrollTop = previousScroll;
  else dialogue?.shown();
  const cast = (d.cast || []).filter(p => p.name);
  castBox.hidden = !cast.length;
  castBox.replaceChildren(h('h3', {}, 'Cast'), ...cast.map(p => h('div', {class:'cast-entry'}, p.name,
    h('button', {title:'Play first appearance', onclick: () => openClip(id, p.seconds)}, sourceTC(a,p.seconds)))));
  if (cast.length && state.me.projectName && state.me.canNameFaces) {
    castBox.append(h('a',{href:projectLink('faces',selectedProject)+'&review=labels&asset='+encodeURIComponent(id)},'Check cast labels in this clip'));
  }
  if (playerReturn) back.focus({preventScroll:true});
  if (playable) {
    keys.video = video; keys.asset = a; keys.toggle = toggle;
    keys.step = delta => {
      if (!cued) return;
      usedPlayer = true;
      video.pause(); finished = false;
      video.currentTime = Math.max(preview ? start : 0, Math.min(end - frame, video.currentTime + delta * frame));
    };
    status.textContent = 'Preparing your copy…';
    const assetPath = '/v1/assets/'+encodeURIComponent(a.id);
    const cameraPath = assetPath+'/playback?input='+input+'&profile=compact-v1';
    const soundPath = sound => cameraPath+(sound ? '&master='+encodeURIComponent(sound.id) : '');
    let path = cameraPath;
    // A review copy that is already made plays at once, with no editorial copy to wait for.
    let made = false;
    if (!reviewOnly && a.mediaKind==='Video' && input==='proxy') {
      try {
        const isMade = async wanted => {
          const found = (await api(wanted,{method:'HEAD',cache:'no-store'})).status;
          if (found===428 && current()) await askInitials();
          return found===200;
        };
        const wanted = master;
        if (wanted && await isMade(soundPath(wanted))) { made = true; path = soundPath(wanted); }
        else made = await isMade(cameraPath);
      } catch {}
      if (!current()) return;
    }
    if (reviewOnly || made || daily || original || await ready(a.proxy.id, status, current)) {
      if (!current()) return;
      // The sound may have been changed while those checks ran.
      if (path!==cameraPath && path!==soundPath(master)) { path = cameraPath; made = false; }
      let target = start ?? 0, preparing = false, usingReview = false, resumePlay = !!(preview || playerReturn);
      async function prepareReview() {
        if (preparing || usingReview || !current()) return;
        preparing = true;
        const wanted = path, live = () => current() && wanted===path, playing = masters.find(m=>soundPath(m)===wanted);
        if (cued) { resumePlay = !video.paused; target = video.currentTime; }
        cued = false; play.disabled = true;
        video.pause();
        status.textContent = input==='proxy'?'Preparing compact review copy on SAM HOST…':'Preparing browser playback on the studio host…';
        try {
          while (live()) {
            const res = await api(wanted,{method:'POST'});
            if (!live()) return;
            if (res.status===202) { await sleep(2000); continue; }
            if (res.status===428) { await askInitials(); continue; }
            if (!res.ok) throw new Error((await res.json().catch(()=>({}))).error || 'Could not prepare browser playback.');
            usingReview = true; preparing = false;
            playbackLabel.textContent = {proxy:'Compact review · 720p'+(wanted!==cameraPath?' · master audio':masters.length?' · camera sound':''),daily:'Daily · browser preview',original:'Source · browser preview'}[input];
            // The compact review copy carries the proxy's own audio, so the meter keeps reading the proxy.
            // Asking for the review copy's levels looked for a standard copy that was never made.
            meterInput?.(wanted!==cameraPath?'master:'+playing.id:'review-'+input);
            const playbackURL=input==='proxy'?await cachedPlayback(wanted,true):scopedURL(wanted);
            if(!live()){if(playbackURL.startsWith('blob:'))URL.revokeObjectURL(playbackURL);return;}
            if(localMediaURL)URL.revokeObjectURL(localMediaURL);
            localMediaURL=playbackURL.startsWith('blob:')?playbackURL:null;
            video.src = playbackURL;
            return;
          }
        } catch(err) {
          if (live() && wanted!==cameraPath) {
            // The picture and the camera's own sound still play without the recording.
            const next = master===playing ? null : master, note = 'Master audio could not be prepared. Playing camera sound.';
            preparing = false;
            switchSound(null,note);
            // Another recording was already chosen; it still gets its turn.
            if (next) void changeToMaster(next);
          } else if (live()) {
            status.textContent = err.message+' ';
            status.append(h('button',{onclick:()=>openClip(id,moment,rangeEnd,options)},'Retry playback'));
          }
        }
      }
      function switchSound(sound,note) {
        if (!current()) return;
        master = sound; showSound(note);
        if (path===soundPath(sound)) return;
        path = soundPath(sound); preparing = usingReview = false;
        void prepareReview();
      }
      // What is playing carries on until the host has put the recording under the picture.
      async function changeToMaster(wanted) {
        master = wanted; showSound('Preparing master audio…');
        const waiting = () => current() && master===wanted && path!==soundPath(wanted);
        try {
          await makeReviewBehind(cameraPath,waiting);
          while (waiting()) {
            const res = await api(soundPath(wanted),{method:'POST'});
            if (res.status===202) { await sleep(2000); continue; }
            if (res.status===428) { await askInitials(); continue; }
            if (!res.ok) throw new Error();
            while (waiting() && (preparing || !cued)) await sleep(200);
            if (waiting()) switchSound(wanted);
          }
        } catch {
          if (waiting()) { master = masters.find(m=>path===soundPath(m)) || null; showSound('That master audio could not be prepared.'); }
        }
      }
      chooseSound = sound => sound && path!==soundPath(sound) ? void changeToMaster(sound) : switchSound(sound);
      function onCue() {
        if (!current() || preparing || cued || video.seeking || video.readyState < 2) return;
        if (a.mediaKind==='Video' && !video.videoWidth && !usingReview && d.canPrepareBrowserPlayback) { void prepareReview(); return; }
        if (Math.abs(video.currentTime - target) > Math.max(frame, 0.04)) return;
        cued = true; play.disabled = false; status.textContent=''; update();
        if (waitingSeek != null) { const seconds = waitingSeek; waitingSeek = null; seekTo(seconds); }
        if (resumePlay) tryPlay();
      }
      video.addEventListener('loadedmetadata', () => { if (!current() || preparing) return;
        // Copies can differ by a few frames at the end; waiting for a time past it would never finish.
        if (Number.isFinite(video.duration)) target = Math.min(target, video.duration);
        video.currentTime = target; });
      video.addEventListener('loadeddata', onCue);
      video.addEventListener('seeked', onCue);
      video.addEventListener('error', () => {
        if (!current()) return;
        if (!usingReview && d.canPrepareBrowserPlayback) { void prepareReview(); return; }
        status.textContent = usingReview ? 'The prepared H.264 preview could not play in this browser.' : 'This media could not play. Check its availability or prepare a compatible proxy.';
      });
      // Otherwise the proxy itself streams now and the review copy is made behind it; a proxy
      // this browser cannot play falls back above.
      if (master && path===cameraPath) {
        // A short match is over before a mix could be made, so it plays what there is.
        if (preview) { master = null; showSound(); }
        else void changeToMaster(master);
      }
      const reviewFirst = reviewOnly || made || (a.mediaKind==='Video' && input!=='proxy');
      if (reviewFirst) { await prepareReview(); return; }
      const directPath = input === 'proxy' ? '/v1/proxies/'+a.proxy.id : assetPath+'/'+input;
      let playbackURL;
      try{playbackURL=input==='proxy'?await cachedPlayback(directPath):scopedURL(directPath);}
      catch(error){status.textContent=error.message;return;}
      if(!current())return;
      video.src = playbackURL + (preview ? '#t=' + start + ',' + end : '');
      status.textContent = '';
      if (a.mediaKind==='Video' && d.canPrepareBrowserPlayback) void makeReviewBehind(cameraPath,()=>current() && !preparing && !usingReview);
    }
  } else status.textContent = a.hasPoster ? unavailableClip(a, d) : '';
}
const dt = (k, v) => [h('dt', {}, k), h('dd', {}, v)];
function highlight(text, q) {
  if (!q) return text;
  const i = text.toLowerCase().indexOf(q); if (i < 0) return text;
  return [text.slice(0, i), h('mark', {}, text.slice(i, i + q.length)), text.slice(i + q.length)];
}

"""# + faceDetectionJS + faceReviewJS + playbackSupportJS + castBinJS + projectJS + clipReviewJS + accountJS + localCopiesJS + audioMeterJS + projectDialogueJS + #"""

start();
})();
"""#
}
#endif
