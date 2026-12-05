#if os(macOS) || os(iOS)
extension WebApp {
    static let faceDetectionJS = #"""
// Unknown people appear in the library as their portraits are committed, even during a scan.
let faceView = false, faceNamed = false, faceOffset = 0, faceVersion = 0, faceTimer;
function ensureFaceGallery(panel) {
  if (!panel.querySelector(':scope > .face-grid')) panel.append(h('header',{}),
    h('p',{class:'face-guide dim',hidden:true},'Name a face to teach S.A.M. who it is. Strong matches are added to that person’s clips as S.A.M. scans.'),
    h('p',{class:'face-feedback',role:'status'}),
    h('div',{class:'face-grid'}),h('footer',{}));
}
function setFaceView(open) {
  document.getElementById('face-matches')?.remove();
  document.querySelector('#faces > .face-feedback')?.replaceChildren();
  if(open)closeCastBin();
  faceView = open; faceNamed = false; faceOffset = 0;
  const layout = document.querySelector('.window');
  layout.classList.toggle('people-open', open);
  if (open) {
    const panel=document.getElementById('faces');
    ensureFaceGallery(panel);
    panel.hidden=false;
    clearTimeout(searchTimer); ++searchVersion;
    state.q = ''; layout.querySelector('input[type=search]').value = '';
    ++detailVersion; releasePlayer(); state.selected = null;
    document.getElementById('detail').replaceChildren(nothingChosen());
    document.getElementById('title').textContent = state.me.projectName ? 'Face Detection' : 'Find faces';
    document.getElementById('subtitle').textContent = '';
  } else if (state.page) drawClips();
  drawBins(); refreshFaces();
}
const clipCountText = count => count + (count === 1 ? ' clip' : ' clips');
function faceCard(person) {
  const previous = person.name || '';
  const img = h('img', {loading:'lazy', alt:previous || 'Unknown face', src:'/v1/cast/portrait?' + queryString({id:person.portrait})});
  const name = h('input', {maxlength:'100', value:previous, placeholder:'Enter name', 'aria-label':'Name this face'});
  const save = h('button', {type:'submit', disabled:true}, previous?'Save':'Save name');
  const message = h('small', {role:'status'});
  const choices = h('div', {class:'row'});
  function clearChoices() { choices.replaceChildren(); message.textContent = ''; }
  name.addEventListener('input', () => { clearChoices(); save.disabled = name.value.trim() === previous; });
  async function submit(choice = {}) {
    if (name.disabled || name.value.trim() === previous) return;
    const faces = card.closest('#faces');
    name.disabled = true; save.disabled = true; clearChoices();
    try {
      if (!state.me.initials) await askInitials();
      const params = {asset:card.dataset.asset,portrait:card.dataset.portrait,person:person.person,previous,name:name.value.trim(),...choice};
      const res = await api('/v1/cast/name?'+queryString(params), {method:'POST'});
      const result = await res.json();
      if (!faces?.isConnected) return;
      if (res.status === 409 && result.existingPerson) {
        message.textContent = result.error+' Same person adds these clips to the existing name.';
        choices.append(h('button',{type:'button',onclick:()=>submit({link:result.existingPerson})},'Same person'),
          h('button',{type:'button',onclick:()=>submit({separate:'1'})},'Different person'));
      } else if (!res.ok) throw new Error(result.error || 'Could not save this name.');
      else {
        card.remove();
        if (faceView && state.me.projectName) faces.querySelector(':scope > .face-feedback').textContent = result.name ? 'Saved as '+result.name+'.' : 'Name cleared.';
        refreshFaces();
        if (!faceView) loadClips();
      }
    } catch (e) { if (e instanceof AuthError) return signedOut(); message.textContent = e.message; }
    finally { name.disabled = false; save.disabled = choices.childElementCount > 0 || name.value.trim() === previous; }
  }
  const form = h('form', {onsubmit:e=>{e.preventDefault(); if (!save.disabled) submit();}}, name, save);
  const card = h('article', {class:'face-card'}, img, h('strong', {}, previous || 'Unknown'),
    h('small', {class:'face-clip-count dim'}, clipCountText(person.clipCount)),
    previous && state.me.projectName ? h('details',{},h('summary',{},'Rename or merge'),form,message,choices) : [form,message,choices]);
  if (state.me.projectName) card.append(h('button',{onclick:()=>reviewAppearances(person.person,previous)},'Review clips'));
  if (previous && state.me.projectName) card.append(h('button',{type:'button',onclick:()=>reviewFaceMatches(person.person,previous)},'Review possible matches'));
  card.dataset.person = person.person; card.dataset.name = previous; card.dataset.asset = person.asset; card.dataset.portrait = person.portrait;
  return card;
}
function faceEmptyMessage(page) {
  if (faceNamed) return 'Names you save will appear here.';
  if (!state.me.projectName) return 'New faces will appear here automatically.';
  if (page.scanning) return 'New faces appear here as the scan runs.';
  if (!page.registeredClips) return 'Add verified proxies to scan this project.';
  if (page.completedClips) return 'No unnamed faces in the scanned clips.';
  return 'Scan project proxies to find faces.';
}
async function refreshFaces() {
  clearTimeout(faceTimer);
  const version = ++faceVersion, panel = document.getElementById('faces');
  if (!panel || !state.me?.canNameFaces || castBin || (state.me.projectName && !faceView)) { if (panel) panel.hidden = true; return; }
  const limit = faceView ? 36 : 4;
  try {
    const page = await json('/v1/cast/people?' + queryString({named:faceNamed ? '1':'0',offset:faceOffset,limit}));
    if (version !== faceVersion || !panel.isConnected) return;
    const total = faceNamed ? page.namedCount : page.unknownCount;
    if (faceOffset && faceOffset >= total) { faceOffset = Math.max(0,faceOffset-limit); return refreshFaces(); }
    panel.querySelector('[data-face-error]')?.remove();
    ensureFaceGallery(panel);
    const head = panel.querySelector(':scope > header'), grid = panel.querySelector(':scope > .face-grid'), foot = panel.querySelector(':scope > footer');
    panel.querySelector(':scope > .face-guide').hidden = !faceView || !state.me.projectName || faceNamed;
    panel.hidden = !faceView && !page.unknownCount;
    const switchTo = named => { document.getElementById('face-matches')?.remove(); faceNamed = named; faceOffset = 0; refreshFaces(); };
    const navKey = [faceView,faceNamed,page.unknownCount,page.namedCount,page.scanning,page.retryCount,page.registeredClips,page.completedClips,page.automaticIndexing].join('/');
    if (head.dataset.key !== navKey) {
      head.dataset.key = navKey;
      if (faceView) head.replaceChildren(h('button',{class:!faceNamed?'primary':'',onclick:()=>switchTo(false)},'Unknown ('+page.unknownCount+')'),
        h('button',{class:faceNamed?'primary':'',onclick:()=>switchTo(true)},'Named ('+page.namedCount+')'),
        ...(state.me.projectName ? [
          h('button',{onclick:()=>reviewFaceMatches(null,'')},'Review cast labels'),
          h('button',{disabled:page.scanning || !page.registeredClips,onclick:async e=>{
            const button=e.currentTarget;button.disabled=true;
            try {
              if (!state.me.initials) await askInitials();
              await json('/v1/cast/scan-project',{method:'POST'});
              delete head.dataset.key;
              await refreshFaces();
            } catch(error) { button.disabled=false;head.append(h('span',{role:'alert'},error.message)); }
          }},'Scan project proxies'),
          h('span',{class:'dim'},page.completedClips+' of '+page.registeredClips+' proxy clips scanned'),
          page.automaticIndexing ? h('span',{class:'dim'},'New proxies scan automatically') : null
        ] : []),
        h('span',{class:'dim',role:'status'},page.scanning ? 'Finding faces…' : page.retryCount ? 'Some proxies could not be scanned. Check the proxy volume and retry.' : ''));
      else head.replaceChildren(h('h2',{},'Unknown faces ('+page.unknownCount+')'),
        ...(page.unknownCount>limit ? [h('button',{onclick:()=>setFaceView(true)},'View all')] : []));
    }
    const wanted = new Set(page.people.map(p => p.person));
    for (const card of [...grid.children]) if (!wanted.has(card.dataset.person) && !card.contains(document.activeElement)) card.remove();
    for (const p of page.people) {
      let card = [...grid.children].find(el=>el.dataset.person===p.person);
      if (card && card.dataset.name !== (p.name || '')) { card.remove(); card = null; }
      if (!card) grid.append(faceCard(p));
      else {
        const field = card.querySelector('input');
        if (field && (field.disabled || field.value.trim() !== card.dataset.name || card.contains(document.activeElement))) continue;
        card.dataset.asset = p.asset;
        card.querySelector('.face-clip-count').textContent = clipCountText(p.clipCount);
        if (card.dataset.portrait === p.portrait) continue;
        card.dataset.portrait = p.portrait;
        card.querySelector('img').src = scopedURL('/v1/cast/portrait?' + queryString({id:p.portrait}));
      }
    }
    const footerKey = [faceView,faceOffset,total,faceNamed,page.scanning,page.completedClips,page.registeredClips].join('/');
    if (foot.dataset.key !== footerKey) {
      foot.dataset.key = footerKey; foot.replaceChildren();
      if (faceView && !total) foot.append(faceEmptyMessage(page));
      if (faceView && total>limit) foot.append(h('button',{disabled:!faceOffset,onclick:()=>{faceOffset-=limit; refreshFaces();}},'Previous'),
        h('span',{},(faceOffset+1)+'–'+Math.min(faceOffset+limit,total)+' of '+total),
        h('button',{disabled:faceOffset+limit>=total,onclick:()=>{faceOffset+=limit; refreshFaces();}},'Next'));
    }
  } catch (e) {
    if (version !== faceVersion || !panel.isConnected) return;
    if (e instanceof AuthError) return signedOut();
    if (faceView) {
      panel.hidden = false;
      let warning = panel.querySelector('[data-face-error]');
      if (!warning) { warning = h('p', {role:'status',class:'bad','data-face-error':''}); panel.append(warning); }
      warning.textContent = 'Could not load faces. Retrying…';
    }
  } finally {
    if (version === faceVersion && panel.isConnected) faceTimer = setTimeout(refreshFaces, document.hidden ? 30000 : 4000);
  }
}
"""#
}
#endif
