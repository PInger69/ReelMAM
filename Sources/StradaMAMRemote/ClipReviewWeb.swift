#if canImport(CryptoKit) && canImport(Network)
extension WebApp {
    static let clipReviewJS = #"""
const reviewFields = [
  {key:'take', name:'Take', blank:'Unrated', options:{good:'Good take',bad:'Bad take'}},
  {key:'priority', name:'Priority', blank:'Unprioritised', options:{high:'High',normal:'Normal',low:'Low'}},
  {key:'usage', name:'Use decision', blank:'Undecided', options:{use:'Use',hold:'Hold',avoid:'Don’t use'}},
  {key:'footage', name:'Footage type', blank:'Unclassified', options:{principal:'Principal footage',broll:'B-roll',bts:'Behind the scenes (BTS)',interview:'Interview',reference:'Reference',vertical:'Vertical video'}}
];
const reviewFilters = {};
const compactReview = matchMedia('(max-width:640px), (max-height:500px) and (max-width:960px) and (pointer:coarse)');
let clipLayout = compactReview.matches ? 'thumbnails' : 'list';
try {
  const saved=localStorage.getItem('sam.clipLayout');
  if(saved==='list' || saved==='thumbnails')clipLayout=saved;
} catch {}
const clipLayoutSwitchLabel = () => clipLayout==='list'?'Thumbnails':'List view';
function setClipLayout(layout) {
  clipLayout=layout;
  try {localStorage.setItem('sam.clipLayout',clipLayout);} catch {}
  const button=document.querySelector('.layout-switch');
  if(button)button.textContent=clipLayoutSwitchLabel();
  if(state.page)drawClips();
}
function reviewLabels(review) {
  return reviewFields.map(f=>f.options[review?.[f.key]]).filter(Boolean);
}
function reviewToolbar() {
  const bar=h('div',{class:'review-toolbar','aria-label':'Clip filters'});
  const filters=h('div',{class:'filter-choices',id:'clip-filter-choices'});
  const toggle=h('button',{type:'button',class:'compact-filters','aria-controls':'clip-filter-choices','aria-expanded':'false',onclick:()=>{
    toggle.setAttribute('aria-expanded',String(bar.classList.toggle('filters-open')));
  }},'Filters');
  const fields=[], clear=h('button',{type:'button',onclick:()=>{
    fields.forEach(s=>{s.value='';}); for(const key of Object.keys(reviewFilters)) delete reviewFilters[key]; refresh();
  }},'Clear filters');
  function refresh() {
    const count=Object.keys(reviewFilters).length;
    clear.disabled=!count; toggle.textContent=count?'Filters ('+count+')':'Filters';
    if(!playerReturn) clearClip();
    if(castBin) {castBin.offset=0; void refreshCastBin();} else void loadClips();
  }
  const mediaKind = {key:'mediaKind',name:'Media type',options:{Video:'Video',Audio:'Audio',Image:'Image'}};
  for(const f of (state.me.projectName?[mediaKind,...reviewFields]:[mediaKind])) {
    const select=h('select',{'aria-label':'Filter by '+f.name.toLowerCase(),onchange:()=>{
      if(select.value) reviewFilters[f.key]=select.value; else delete reviewFilters[f.key]; refresh();
    }},h('option',{value:''},f.name+' · Any'),f.blank?h('option',{value:'unmarked'},f.blank):null,
      Object.entries(f.options).map(([value,title])=>h('option',{value},title)));
    fields.push(select); filters.append(select);
  }
  clear.disabled=true;
  const layout=h('button',{class:'layout-switch',onclick:()=>setClipLayout(clipLayout==='list'?'thumbnails':'list')},clipLayoutSwitchLabel());
  filters.append(clear); bar.append(toggle,filters); if(state.me.projectName)bar.append(layout); return bar;
}
const clipBatch = {scope:null, all:false, ids:new Set(), excluded:new Set(), pending:false, anchor:null};
function clipBatchParams() {
  const params=clipFilterParams();
  if(state.q)params.set('q',state.q);
  if(browsingBin())params.set('direct','1');
  return params;
}
function clipBatchCount() {
  return clipBatch.all ? Math.max(0,(state.page?.total ?? 0)-clipBatch.excluded.size) : clipBatch.ids.size;
}
function canSelectClipBatch() {
  return !!document.getElementById('clip-batch') && !castBin && !faceView && !playerReturn &&
    clipBatch.scope===queryString(clipBatchParams());
}
function renderClipBatch() {
  const toolbar=document.getElementById('clip-batch');
  if(!toolbar)return;
  const active=canSelectClipBatch();
  const count=active ? clipBatchCount() : 0;
  toolbar.querySelector('.batch-select-all').disabled=!active || !state.page?.total || clipBatch.all && !clipBatch.excluded.size;
  toolbar.querySelector('.batch-clear').disabled=!count;
  toolbar.querySelector('.batch-generate').disabled=!count || clipBatch.pending;
  for(const button of toolbar.querySelectorAll('.batch-action'))button.disabled=!count || clipBatch.pending;
  // Export and Show in Finder work on clips picked one by one, not on everything that matches.
  for(const button of toolbar.querySelectorAll('.batch-picked'))button.disabled=!count || clipBatch.pending || clipBatch.all;
  const finder=toolbar.querySelector('.batch-finder');
  if(finder) {
    const off=!count || clipBatch.pending || clipBatch.all;
    finder.classList.toggle('is-disabled',off);
    finder.querySelector('summary').setAttribute('aria-disabled',String(off));
    if(off)finder.open=false;
  }
  const countLabel=toolbar.querySelector('.batch-count');
  const label=count+' selected'+(count && clipBatch.all?' across all matching clips':'');
  if(countLabel.textContent!==label)countLabel.textContent=label;
  for(const row of document.querySelectorAll('#main [data-asset]')) {
    const selected=active && (clipBatch.all ? !clipBatch.excluded.has(row.dataset.asset) : clipBatch.ids.has(row.dataset.asset));
    row.classList.toggle('clip-batch-selected',selected);
    row.setAttribute(row.tagName==='BUTTON'?'aria-pressed':'aria-selected',String(selected));
  }
}
function clearClipBatch() {
  clipBatch.all=false; clipBatch.ids.clear(); clipBatch.excluded.clear();
  renderClipBatch();
}
function selectAllClips() {
  if(!canSelectClipBatch() || !state.page?.total)return;
  clipBatch.all=true; clipBatch.ids.clear(); clipBatch.excluded.clear();
  renderClipBatch();
}
function selectClipForBatch(id,multiple) {
  if(!canSelectClipBatch())return;
  if(!multiple) {
    clipBatch.all=false; clipBatch.excluded.clear();
    clipBatch.ids=new Set([id]);
  } else {
    const entries=clipBatch.all ? clipBatch.excluded : clipBatch.ids;
    if(entries.has(id))entries.delete(id);else entries.add(id);
  }
  renderClipBatch();
}
// Shift-click: every clip from the last one clicked to this one, in the order shown. With Command it adds to the selection.
function selectClipRange(id,additive) {
  const items=state.page?.items || [];
  const from=items.findIndex(a=>a.id===clipBatch.anchor), to=items.findIndex(a=>a.id===id);
  if(from<0 || to<0) {selectClipForBatch(id,additive);clipBatch.anchor=id;return;}
  const range=items.slice(Math.min(from,to),Math.max(from,to)+1).map(a=>a.id);
  setClipBatchIDs(range,additive);
}
function setClipBatchIDs(ids,additive) {
  if(clipBatch.all && additive) ids.forEach(id=>clipBatch.excluded.delete(id));
  else {
    if(!additive) {clipBatch.all=false;clipBatch.excluded.clear();clipBatch.ids=new Set();}
    ids.forEach(id=>clipBatch.ids.add(id));
  }
  renderClipBatch();
}
// Drag a box over the clips from empty space to select the ones it touches; Shift or Command adds to the selection.
document.addEventListener('mousedown',event=>{
  if(event.shiftKey && event.target instanceof Element && event.target.closest('#main [data-asset]'))event.preventDefault();
});
document.addEventListener('pointerdown',event=>{
  const main=document.getElementById('main');
  if(event.button!==0 || !main || !canSelectClipBatch() || clipBatch.pending || !(event.target instanceof Element))return;
  if(!main.contains(event.target) || event.target.closest('[data-asset],[data-bin],button,a,input,select,textarea,summary,details,video,.clip-batch'))return;
  if(!main.querySelector('[data-asset]'))return;
  const additive=event.shiftKey || event.metaKey || event.ctrlKey;
  const before=new Set(clipBatch.ids), startX=event.clientX, startY=event.clientY;
  let box=null;
  const move=e=>{
    if(!box && Math.hypot(e.clientX-startX,e.clientY-startY)<4)return;
    if(!box){box=h('div',{class:'clip-marquee'});document.body.append(box);}
    const left=Math.min(startX,e.clientX), top=Math.min(startY,e.clientY), right=Math.max(startX,e.clientX), bottom=Math.max(startY,e.clientY);
    Object.assign(box.style,{left:left+'px',top:top+'px',width:(right-left)+'px',height:(bottom-top)+'px'});
    const hit=[...main.querySelectorAll('[data-asset]')].filter(el=>{
      const r=el.getBoundingClientRect();
      return r.right>left && r.left<right && r.bottom>top && r.top<bottom;
    }).map(el=>el.dataset.asset);
    if(additive && !clipBatch.all) {clipBatch.ids=new Set(before);setClipBatchIDs(hit,true);}
    else setClipBatchIDs(hit,additive);
    if(hit.length)clipBatch.anchor=hit[hit.length-1];
    e.preventDefault();
  };
  const up=()=>{box?.remove();document.removeEventListener('pointermove',move);document.removeEventListener('pointerup',up);document.removeEventListener('pointercancel',up);};
  document.addEventListener('pointermove',move);
  document.addEventListener('pointerup',up);
  document.addEventListener('pointercancel',up);
});
// The selection as the project actions read it: the picked clips, or everything matching with exceptions.
function clipBatchSelection() {
  const params=clipBatch.all ? clipBatchParams() : new URLSearchParams({ids:[...clipBatch.ids].join(',')});
  if(clipBatch.all) {
    params.set('all','1');
    if(clipBatch.excluded.size)params.set('exclude',[...clipBatch.excluded].join(','));
  }
  return params;
}
function clipBatchIncludes(id) {
  return clipBatch.all ? !clipBatch.excluded.has(id) : clipBatch.ids.has(id);
}
// Show in Finder and Export to… go through the desktop app; a browser cannot reach the Mac's folders.
const nativeFiles=()=>window.webkit?.messageHandlers?.samFiles;
const plural=(n,one,many)=>n+' '+(n===1?one:many);
// Right-click (or Control-click) a sidebar folder or bin to remove it from S.A.M.
function sideItemMenu(event,bin) {
  if(!bin || !selectedProject || !state.me.canManageCurrentProject || window.samSample)return;
  event.preventDefault();
  document.querySelector('.side-menu')?.remove();
  const close=()=>{menu.remove();document.removeEventListener('pointerdown',outside,true);document.removeEventListener('keydown',escape,true);};
  const outside=e=>{if(!menu.contains(e.target))close();};
  const escape=e=>{if(e.key==='Escape'){e.stopPropagation();close();}};
  const menu=h('div',{class:'batch-menu side-menu',role:'menu'},
    h('button',{type:'button',role:'menuitem',onclick:()=>{close();removeSideItem(bin);}},'Remove from S.A.M.…'));
  document.body.append(menu);
  // The page's content security policy blocks style attributes, so place the menu through the CSSOM.
  const box=menu.getBoundingClientRect();
  menu.style.left=Math.max(4,Math.min(event.clientX,innerWidth-box.width-4))+'px';
  menu.style.top=Math.max(4,Math.min(event.clientY,innerHeight-box.height-4))+'px';
  document.addEventListener('pointerdown',outside,true);
  document.addEventListener('keydown',escape,true);
  menu.querySelector('button').focus();
}
// Asks in the page rather than through confirm(): the desktop app shows confirm() as a native alert,
// and the click that answered it reached the clip under the alert. Resolves true for the action.
function askConfirm(title,detail,action) {
  return new Promise(resolve=>{
    const back=document.activeElement;
    const ok=h('button',{class:'primary',value:'ok'},action);
    const dialog=h('dialog',{class:'workspace-app-settings',role:'alertdialog','aria-labelledby':'ask-confirm-title','aria-describedby':'ask-confirm-detail'},
      h('h2',{id:'ask-confirm-title'},title),h('p',{id:'ask-confirm-detail',class:'dim'},detail),
      h('form',{method:'dialog'},h('button',{value:'cancel'},'Cancel'),ok));
    dialog.addEventListener('close',()=>{
      dialog.remove();
      back?.focus?.();
      resolve(dialog.returnValue==='ok');
    });
    document.body.append(dialog);
    dialog.showModal();
    ok.focus();
  });
}
async function removeSideItem(bin) {
  const asked=bin.isFolder
    ? await askConfirm('Remove the folder “'+bin.name+'” from S.A.M.?','Its clips leave S.A.M. The files stay on disk and are not moved to the Trash. Later scans skip this folder until it is added to the project again. Locked clips are kept.','Remove')
    : await askConfirm('Remove the bin “'+bin.name+'”?','Its clips stay in S.A.M.','Remove');
  if(!asked)return;
  const message=document.querySelector('#clip-batch .batch-message');
  message?.classList.remove('bad');
  // The entry leaves the sidebar at once; a large folder can take a while on the host.
  const gone=new Set([bin.id]);
  for(let grew=true;grew;){grew=false;for(const b of state.bins)if(b.parentID && gone.has(b.parentID) && !gone.has(b.id)){gone.add(b.id);grew=true;}}
  state.bins=state.bins.filter(b=>!gone.has(b.id));
  if(gone.has(state.binId))state.binId='';
  drawBins();
  if(message)message.textContent='Removing “'+bin.name+'” from S.A.M.…';
  try {
    const result=await json('/v1/projects/'+encodeURIComponent(selectedProject)+'/remove-bin?'+queryString({bin:bin.id}),{method:'POST'});
    await loadBins();
    if(state.binId && !state.bins.some(b=>b.id===state.binId))state.binId='';
    drawBins(); clearClipBatch(); await loadClips();
    const text=!result.folder ? 'Bin “'+bin.name+'” removed.' :
      '“'+bin.name+'” removed from S.A.M.'+(result.removed?' '+plural(result.removed,'clip','clips')+' removed.':'')+
      (result.locked?' '+plural(result.locked,'locked clip was','locked clips were')+' kept.':'');
    const after=document.querySelector('#clip-batch .batch-message');
    if(after)after.textContent=text;
  } catch(error) {
    if(error instanceof AuthError)return signedOut();
    await loadBins(); drawBins();
    if(message){message.classList.add('bad');message.textContent=error.message;} else alert(error.message);
  }
}
function clipBatchToolbar() {
  if(!selectedProject || !state.me.canManageCurrentProject || window.samSample)return null;
  const message=h('span',{class:'batch-message',role:'status'});
  const project='/v1/projects/'+encodeURIComponent(selectedProject);
  async function act(working,run) {
    if(!canSelectClipBatch() || !clipBatchCount() || clipBatch.pending)return;
    clipBatch.pending=true; renderClipBatch();
    message.classList.remove('bad');
    message.textContent=working;
    try {message.textContent=await run();}
    catch(error) {
      if(error instanceof AuthError)return signedOut();
      message.classList.add('bad'); message.textContent=error.message;
    } finally {clipBatch.pending=false;renderClipBatch();}
  }
  const post=(action,extra={})=>{
    const params=clipBatchSelection();
    for(const [key,value] of Object.entries(extra))params.set(key,value);
    return json(project+'/'+action+'?'+queryString(params),{method:'POST'});
  };
  const setLocked=locked=>act(locked?'Locking…':'Unlocking…',async()=>{
    const result=await post('lock-clips',{locked:locked?'1':'0'});
    for(const asset of state.page?.items || []) if(clipBatchIncludes(asset.id))asset.locked=locked || undefined;
    for(const row of document.querySelectorAll('#main [data-asset]')) {
      const asset=state.page?.items.find(a=>a.id===row.dataset.asset);
      if(asset)row.querySelector('.clip-availability')?.replaceChildren(...clipAvailabilityBadges(asset).filter(Boolean));
    }
    return result.changed ? plural(result.changed,'clip','clips')+(locked?' locked.':' unlocked.') : locked ? 'Already locked.' : 'None of these clips were locked.';
  });
  const lock=h('button',{type:'button',class:'batch-action',disabled:true,onclick:()=>setLocked(true)},'Lock');
  const unlock=h('button',{type:'button',class:'batch-action',disabled:true,onclick:()=>setLocked(false)},'Unlock');
  const picked=()=>(state.page?.items || []).filter(asset=>clipBatch.ids.has(asset.id));
  const exportTo=h('button',{type:'button',class:'batch-picked',disabled:true,onclick:()=>act(nativeFiles()?'Choose a folder…':'Starting downloads…',async()=>{
    const items=picked();
    if(!items.length)return 'Select clips on this page to export.';
    const skipped=clipBatch.ids.size-items.length;
    const elsewhere=skipped ? ' '+plural(skipped,'clip','clips')+' picked on other pages '+(skipped===1?'was':'were')+' left out.' : '';
    if(!nativeFiles()) {
      // In a browser each original downloads through the browser's own downloads.
      for(const asset of items) {
        const link=h('a',{href:project+'/source-file?'+queryString({asset:asset.id}),download:asset.fileName});
        document.body.append(link); link.click(); link.remove();
      }
      return 'Downloading '+plural(items.length,'source file','source files')+' in the browser. If only one arrives, allow multiple downloads for this site.'+elsewhere;
    }
    const reply=await nativeFiles().postMessage({action:'export',items:items.map(asset=>({
      path:project+'/source-file?'+queryString({asset:asset.id}),name:asset.fileName,bytes:asset.originalBytes}))});
    return reply?.cancelled ? '' : 'Copying '+plural(reply.started,'source file','source files')+' to '+reply.folder+'. S.A.M. says when it has finished.'+elsewhere;
  })},'Export to…');
  const reveal=kind=>act('Finding files…',async()=>{
    const result=await json(project+'/clip-paths?'+queryString({ids:[...clipBatch.ids].join(','),kind}),{method:'POST'});
    const lacking=clipBatch.ids.size-result.paths.length;
    const reply=await nativeFiles().postMessage({action:'reveal',paths:result.paths});
    const notes=[];
    if(lacking)notes.push(plural(lacking,'clip has','clips have')+(kind==='proxy'?' no verified proxy':' no source file on record'));
    if(reply.missing)notes.push(plural(reply.missing,'file is','files are')+' not reachable from this Mac');
    return (reply.shown ? 'Shown in Finder: '+plural(reply.shown,'file','files')+'.' : 'Nothing to show in Finder.')+(notes.length?' '+notes.join('; ')+'.':'');
  });
  const finder=nativeFiles() ? h('details',{class:'batch-finder is-disabled'},
    h('summary',{'aria-disabled':'true'},'Show in Finder'),
    h('div',{class:'batch-menu'},
      h('button',{type:'button',onclick:e=>{e.currentTarget.closest('details').open=false;reveal('source');}},'Show Source'),
      h('button',{type:'button',onclick:e=>{e.currentTarget.closest('details').open=false;reveal('proxy');}},'Show Proxy'))) : null;
  finder?.querySelector('summary').addEventListener('click',e=>{if(finder.classList.contains('is-disabled'))e.preventDefault();});
  // Like a menu: Escape or a click elsewhere closes it.
  if(finder) {
    document.addEventListener('click',e=>{if(finder.open && !finder.contains(e.target))finder.open=false;});
    finder.addEventListener('keydown',e=>{if(e.key==='Escape' && finder.open){e.stopPropagation();finder.open=false;finder.querySelector('summary').focus();}});
  }
  const remove=h('button',{type:'button',class:'batch-action',disabled:true,onclick:async()=>{
    const count=clipBatchCount();
    if(!await askConfirm('Remove '+plural(count,'clip','clips')+' from S.A.M.?','The files stay on disk and are not moved to the Trash. Later scans leave them out until their folder is added to the project again. Locked clips are kept.','Remove'))return;
    act('Removing…',async()=>{
      const result=await post('remove-clips');
      clearClipBatch();
      await loadClips();
      return (result.removed ? plural(result.removed,'clip','clips')+' removed from S.A.M.' : 'No clips removed.')+
        (result.locked ? ' '+plural(result.locked,'locked clip was','locked clips were')+' kept.' : '');
    });
  }},'Remove from S.A.M.');
  const generate=h('button',{type:'button',class:'primary batch-generate',disabled:true,onclick:async()=>{
    if(!canSelectClipBatch() || !clipBatchCount() || clipBatch.pending)return;
    const params=clipBatchSelection();
    params.set('front','1');
    clipBatch.pending=true; renderClipBatch();
    message.classList.remove('bad');
    message.textContent='Checking which clips need proxies…';
    try {
      const result=await json('/v1/projects/'+encodeURIComponent(selectedProject)+'/generate-proxies?'+queryString(params),{method:'POST'});
      const waiting=result.alreadyQueued || 0;
      message.textContent=result.queued ? result.queued+' '+(result.queued===1?'clip':'clips')+' moved to the front of the proxy queue.'
        : waiting ? waiting+' '+(waiting===1?'clip is':'clips are')+' already queued and now at the front of the proxy queue.' : 'No selected clips need a new proxy.';
    } catch(error) {
      if(error instanceof AuthError)return signedOut();
      message.classList.add('bad'); message.textContent=error.message;
    } finally {clipBatch.pending=false;renderClipBatch();}
  }},'Generate Proxies');
  return h('div',{id:'clip-batch',class:'clip-batch',role:'group','aria-label':'Clip selection and actions'},
    h('button',{type:'button',class:'batch-select-all',disabled:true,'aria-keyshortcuts':'Meta+A Control+A',onclick:selectAllClips},'Select All'),
    h('span',{class:'batch-count',role:'status'},'0 selected'),
    h('button',{type:'button',class:'batch-clear',disabled:true,onclick:clearClipBatch},'Clear Selection'),generate,
    lock,unlock,exportTo,finder,remove,message);
}
document.addEventListener('keydown',event=>{
  if(!canSelectClipBatch() || document.querySelector('.window.clip-selected'))return;
  const target=event.target instanceof Element ? event.target : null;
  if(target?.closest('input,textarea,select,[contenteditable],.inspector,.sidebar,dialog'))return;
  if(event.key.toLowerCase()==='a' && (event.metaKey || event.ctrlKey) && !event.shiftKey && !event.altKey && state.page?.total) {
    event.preventDefault(); selectAllClips();
  } else if(event.key==='Escape' && clipBatchCount()) {
    event.preventDefault(); clearClipBatch();
  }
});
function reviewTagForm(id,video,asset) {
  const input=h('input',{type:'text',maxlength:120,required:true,placeholder:'Tag this moment','aria-label':'Tag this moment'});
  const result=h('span',{role:'status'}), save=h('button',{type:'submit'},'Add tag');
  return h('form',{class:'row moment-tag',onsubmit:async e=>{
    e.preventDefault();
    if(!input.value.trim() || save.disabled)return;
    const seconds=Number.isFinite(video.currentTime)?video.currentTime:0;
    save.disabled=true;
    try {
      const tag=await json('/v1/assets/'+encodeURIComponent(id)+'/tags?'+queryString({label:input.value.trim(),seconds}),{method:'POST'});
      input.value='';
      result.textContent='Saved '+tag.label+' at '+sourceTC(asset,tag.startSeconds);
    } catch(err){result.textContent=err.message}
    finally {save.disabled=false}
  }},input,save,result);
}
// For a camera whose clock was wrong. Only S.A.M. uses the correction; the file and exports keep their own timecode.
function clockForm(a,correction) {
  const input=h('input',{type:'text',maxlength:12,placeholder:a.startTimecode,'aria-label':'Corrected start timecode',value:correction?.startTimecode || ''});
  input.defaultValue=input.value;
  const result=h('span',{role:'status'}), save=h('button',{type:'submit'},'Save');
  const clear=correction ? h('button',{type:'button',onclick:()=>send('')},'Remove') : null;
  async function send(start) {
    save.disabled=true; if(clear)clear.disabled=true;
    result.textContent='Saving…';
    try {
      await json('/v1/assets/'+encodeURIComponent(a.id)+'/clock?'+queryString({start}),{method:'POST'});
      const latest=await json('/v1/assets/'+encodeURIComponent(a.id));
      if(result.isConnected)await openClip(a.id,null,null,{refreshedDetail:latest});
    } catch(err) {
      if(err instanceof AuthError)return signedOut();
      result.textContent=err.message;
    } finally {save.disabled=false; if(clear)clear.disabled=false;}
  }
  return h('form',{class:'row moment-tag',onsubmit:e=>{
    e.preventDefault();
    if(!save.disabled && input.value.trim())send(input.value.trim());
  }},input,save,clear,result);
}
// Playing a moment redraws the inspector, so which moment comes next is kept here.
const foundNext=new Map();
function foundInPicture(a,tags,play) {
  if(!tags.length)return null;
  const editable=state.me.canManageCurrentProject || state.me.projectRole==='editor', note=h('p',{class:'status',role:'status'});
  const list=(kind,title)=>{
    const found=new Map();
    for(const t of tags.filter(t=>t.kind===kind).sort((x,y)=>x.startSeconds-y.startSeconds)) {
      if(!found.has(t.label))found.set(t.label,[]);
      if(t.endSeconds>t.startSeconds)found.get(t.label).push(t);
    }
    if(!found.size)return null;
    return h('div',{class:'found-tags'},h('h4',{},title),h('ul',{},Array.from(found,([label,ranges])=>{
      const key=JSON.stringify([a.id,kind,label]);
      const times=ranges.map(t=>sourceTC(a,t.startSeconds)+' – '+sourceTC(a,t.endSeconds)).join(', ');
      const name=label+(ranges.length>1?' · '+ranges.length+' moments':'');
      const chip=h('li',{},
        ranges.length ? h('button',{type:'button',title:'Play '+times,'aria-label':'Play '+label+', '+times,onclick:()=>{
          const next=foundNext.get(key) || 0, t=ranges[next % ranges.length]; foundNext.set(key,next+1); play(t.startSeconds,t.endSeconds);
        }},name) : h('span',{},name),
        editable ? h('button',{type:'button',class:'found-remove','aria-label':'Remove '+label,title:'Wrong? Remove from this clip',onclick:async e=>{
          const button=e.currentTarget; button.disabled=true;
          try {
            await json('/v1/assets/'+encodeURIComponent(a.id)+'/tags?'+queryString({reject:label,kind}),{method:'POST'});
            const box=chip.closest('.found-tags');
            chip.remove(); if(!box.querySelector('li'))box.remove();
            note.textContent='Removed '+label+' from this clip.';
          } catch(err) {
            if(err instanceof AuthError)return signedOut();
            note.textContent=err.message; button.disabled=false;
          }
        }},'×') : null);
      return chip;
    })));
  };
  return h('section',{class:'group','aria-label':'Found by S.A.M.'},h('h3',{},'Found by S.A.M.'),
    h('p',{class:'dim'},'Automatic, and sometimes wrong.'+(tags.some(t=>t.endSeconds>t.startSeconds)?' Click one to play it; times are approximate.':'')),list('label','In the picture'),list('text','On-screen text'),note);
}
function reviewInspector(a) {
  const form=h('section',{class:'group clip-review','aria-label':'Clip review'});
  const editable=state.me.canManageCurrentProject || state.me.projectRole==='editor';
  const fields=h('div'), note=h('p',{class:'status',role:'status'});
  form.append(h('h3',{},'Clip review'),fields,note);
  function render(message='') {
    fields.replaceChildren();
    for(const f of reviewFields) {
      const value=a.review?.[f.key] || '';
      if(!editable) {
        fields.append(h('div',{class:'review-read'},h('span',{},f.name),h('strong',{},f.options[value] || f.blank)));
      } else if(f.key==='footage') {
        const select=h('select',{'aria-label':f.name,onchange:()=>save(f,select.value)},h('option',{value:''},f.blank),
          Object.entries(f.options).map(([k,title])=>h('option',{value:k},title)));
        select.value=value; fields.append(h('label',{class:'review-choice'},h('span',{},f.name),select));
      } else {
        const items=Object.entries(f.options).map(([k,title])=>h('button',{type:'button','aria-pressed':String(value===k),
          onclick:()=>save(f,value===k?'':k)},title));
        fields.append(h('div',{class:'review-choice',role:'group','aria-label':f.name},h('span',{},f.name),...items));
      }
    }
    note.textContent=message || (a.review?.reviewedBy?'Last marked by '+a.review.reviewedBy+' · '+new Date(a.review.reviewedAt).toLocaleString():'');
  }
  async function save(f,value) {
    const previous=a.review?.[f.key] || '';
    for(const el of fields.querySelectorAll('button,select'))el.disabled=true;
    note.textContent='Saving…';
    let message='';
    try {
      a.review=await json('/v1/assets/'+encodeURIComponent(a.id)+'/review?'+queryString({field:f.key,value,previous}),{method:'POST'});
    } catch(err) {
      if(err instanceof AuthError)return signedOut();
      message=err.message;
      try {a.review=(await json('/v1/assets/'+encodeURIComponent(a.id))).asset.review;} catch {}
    }
    if(form.isConnected)render(message);
    if(castBin) {await refreshCastBin();} else {await loadClips(state.page?.offset || 0, true);}
  }
  render(); return form;
}
function searchHitLabel(asset,hit) {
  const time=sourceTC(asset,hit.timeSeconds);
  return hit.kind==='person' ? hit.snippet+' · '+time : time;
}
const scrubCache = new Map(), scrubRequests = new Map();
const scrubKey = asset=>JSON.stringify([selectedProject,asset.id,asset.sourceRevision,asset.posterRevision,asset.hasRegisteredProxy,asset.proxy?.etag]);
function loadScrubFrames(asset) {
  const key = scrubKey(asset);
  const cached = scrubCache.get(key);
  scrubCache.delete(key);
  if(cached && cached.expires > Date.now()) {
    scrubCache.set(key,cached);
    return cached.frames;
  }
  if(scrubRequests.has(key))return scrubRequests.get(key);
  if(scrubRequests.size>=3)return {retryAfter:250};
  const request = api('/v1/assets/'+encodeURIComponent(asset.id)+'/scrub',{cache:'no-store'}).then(async response=>{
    if(response.status===202) {
      const seconds=Number(response.headers.get('Retry-After'));
      return {retryAfter:seconds>0 && Number.isFinite(seconds)?Math.min(2000,seconds*1000):750};
    }
    if(response.status!==200)return [];
    const {frames} = await response.json();
    if(!Array.isArray(frames))return [];
    const valid = frames.slice(0,12).filter(frame=>Number.isFinite(frame?.seconds) && frame.seconds>=0 &&
      typeof frame.jpeg==='string' && frame.jpeg.length>0 && frame.jpeg.length<=160000).sort((a,b)=>a.seconds-b.seconds);
    if(valid.length && scrubRequests.get(key)===request) {
      scrubCache.set(key,{frames:valid,expires:Date.now()+1800000});
      if(scrubCache.size>300)scrubCache.delete(scrubCache.keys().next().value);
    }
    return valid;
  }).finally(()=>{
    if(scrubRequests.get(key)===request)scrubRequests.delete(key);
  });
  scrubRequests.set(key,request);
  return request;
}
// Fetches the strips of the thumbnails on screen, one at a time, so a hover finds them waiting.
const scrubWarmQueue = new Map(), scrubWarmAssets = new WeakMap();
let scrubWarming = false;
async function warmScrubStrips() {
  if(scrubWarming)return;
  scrubWarming=true;
  try {
    while(scrubWarmQueue.size) {
      const [poster,asset]=scrubWarmQueue.entries().next().value;
      scrubWarmQueue.delete(poster);
      for(let tries=0;tries<20 && poster.isConnected;tries++) {
        const received=await loadScrubFrames(asset);
        if(!received.retryAfter)break;
        await sleep(received.retryAfter);
      }
    }
  } catch {
    scrubWarmQueue.clear(); // Hovering still asks, and reports a lost session.
  } finally {scrubWarming=false}
}
const scrubWarmObserver = globalThis.IntersectionObserver ? new IntersectionObserver(entries=>{
  for(const {target,isIntersecting} of entries) {
    if(isIntersecting)scrubWarmQueue.set(target,scrubWarmAssets.get(target));
    else scrubWarmQueue.delete(target);
  }
  void warmScrubStrips();
},{rootMargin:'200px'}) : null;
function addThumbnailScrubbing(poster, asset) {
  if(asset.mediaKind!=='Video' || !(asset.durationSeconds>0) || window.samSample)return;
  const audioMeter=thumbnailAudioMeter(poster,asset);
  if(scrubWarmObserver && (asset.proxy || asset.hasRegisteredProxy!==false)) {
    scrubWarmAssets.set(poster,asset); scrubWarmObserver.observe(poster);
  }
  let sequence=0, pointerX, key, timer, frames, shown, preview, label, cursor;
  function clearPreview() {
    ++sequence; clearTimeout(timer);
    frames=shown=undefined;
    delete poster.dataset.scrubSeconds;
    preview?.remove(); label?.remove(); cursor?.remove();
    audioMeter?.reset();
    preview=label=cursor=undefined;
  }
  function showFrame() {
    if(!frames?.length)return;
    const {left,width} = poster.getBoundingClientRect();
    if(!width)return;
    const seconds = Math.max(0,Math.min(1,(pointerX-left)/width))*asset.durationSeconds;
    const frame = frames.reduce((nearest,next)=>Math.abs(next.seconds-seconds)<Math.abs(nearest.seconds-seconds)?next:nearest);
    if(frame===shown)return;
    if(!preview) {
      preview=h('img',{class:'clip-scrub-preview',alt:''});
      label ??= h('span',{class:'clip-scrub-label'});
      cursor=h('span',{class:'clip-scrub-cursor','aria-hidden':'true'});
      poster.append(preview,label,cursor);
    }
    shown=frame;
    preview.src='data:image/jpeg;base64,'+frame.jpeg;
    label.removeAttribute('aria-hidden');
    label.setAttribute('role','img');
    label.textContent=sourceTC(asset,frame.seconds);
    label.setAttribute('aria-label','Source timecode '+label.textContent);
    cursor.style.left=(Math.max(0,Math.min(.995,frame.seconds/asset.durationSeconds))*100)+'%';
    poster.dataset.scrubSeconds=String(frame.seconds);
    audioMeter?.seek(frame.seconds);
  }
  async function prepare(version, deadline) {
    if(version!==sequence || !poster.isConnected)return;
    try {
      const received=await loadScrubFrames(asset);
      if(version!==sequence || !poster.isConnected)return;
      if(received.retryAfter && Date.now()<deadline) {
        if(!label) {
          label=h('span',{class:'clip-scrub-label','aria-hidden':'true'},'Preparing scrub…');
          poster.append(label);
        }
        timer=setTimeout(()=>prepare(version,deadline),received.retryAfter);
      } else if(received.length) {
        frames=received;
        showFrame();
      } else clearPreview();
    } catch(error) {
      if(version!==sequence || !poster.isConnected)return;
      clearPreview();
      if(error instanceof AuthError)signedOut();
    }
  }
  function refresh() {
    if(pointerX===undefined)return;
    const nextKey=scrubKey(asset);
    if(key===nextKey)return;
    key=nextKey;
    clearPreview();
    if(!asset.proxy && asset.hasRegisteredProxy===false)return;
    const version=sequence, deadline=Date.now()+12000;
    timer=setTimeout(()=>prepare(version,deadline),scrubCache.has(key)?0:75);
  }
  function track(event) {
    if(event.pointerType!=='mouse' || event.buttons)return;
    pointerX=event.clientX;
    refresh();
    showFrame();
  }
  function restore() {
    pointerX=key=undefined;
    clearPreview();
    audioMeter?.remove();
  }
  poster.addEventListener('pointerenter',track);
  poster.addEventListener('pointermove',track);
  poster.addEventListener('pointerleave',restore);
  poster.addEventListener('pointercancel',restore);
  poster.addEventListener('sam:poster-updated',refresh);
}
function chooseCatalogClip(event,asset,hit) {
  const multiple=event.metaKey || event.ctrlKey;
  if(event.shiftKey && canSelectClipBatch()) {
    selectClipRange(asset.id,multiple);
    return;
  }
  if(multiple && canSelectClipBatch()) {
    selectClipForBatch(asset.id,true);
    clipBatch.anchor=asset.id;
    return;
  }
  if(event.detail<2){selectClipForBatch(asset.id,false);clipBatch.anchor=asset.id;}
  const scrubSeconds=event.detail>0 ? event.target.closest('.clip-poster')?.dataset.scrubSeconds : undefined;
  if(scrubSeconds!=null) {
    if(event.detail===1)void openClip(asset.id,Number(scrubSeconds),null,{fromScrub:true});
    return;
  }
  if(state.selected!==asset.id || compactReview.matches)void openClip(asset.id,hit?.timeSeconds);
}
function thumbnailPicture(asset,compact) {
  const fallback=()=>h('span',{class:'poster-missing','aria-hidden':'true'},
    asset.mediaKind==='Audio'?'♪':compact?icon('film'):'Preview unavailable');
  return asset.hasPoster ? h('img',{loading:'lazy',alt:'',src:posterURL(asset),onerror:e=>e.currentTarget.replaceWith(fallback())}) : fallback();
}
function clipThumbnail(asset, compact=false) {
  const poster=h('span',{class:'clip-poster'+(compact?' clip-poster-compact':'')+(asset.sourceOnline===false?' source-offline':'')},
    thumbnailPicture(asset,compact));
  addThumbnailScrubbing(poster,asset);
  return poster;
}
function clipAvailabilityBadges(asset) {
  const badge=(label, status, title)=>h('span',{class:'clip-status-badge '+status,title},label);
  const source=asset.sourceOnline===false ? badge('Source offline','source-offline-badge','S.A.M. cannot read the original from its saved location.') : null;
  let proxy;
  if(!asset.proxy && asset.hasRegisteredProxy && (asset.registeredProxyUnavailable || asset.proxyOnline===false)) {
    proxy=badge('Proxy unavailable','proxy-unavailable-badge','A verified proxy is registered but cannot be read.');
  } else if(asset.proxy || asset.hasRegisteredProxy) {
    proxy=badge('Verified proxy','proxy-ready-badge',asset.proxy || asset.proxyOnline===true
      ? 'The verified proxy is available.' : 'S.A.M. has verified this proxy. Checking storage availability.');
  }
  else if(asset.mediaKind==='Video')proxy=badge('No proxy','proxy-missing-badge','No verified proxy is registered for this clip.');
  const locked=asset.locked ? badge('Locked','locked-badge','Locked: this clip cannot be removed from S.A.M. and keeps its proxy.') : null;
  return [source,proxy,locked];
}
const clipAvailabilityGroup=asset=>h('span',{class:'clip-availability'},clipAvailabilityBadges(asset));
function updateClipAvailability(items, catalog=false) {
  const cached=new Map(state.page?.items.map(asset=>[asset.id,asset]));
  const changes=new Map();
  const selection=items.find(asset=>asset.id===state.selected);
  if(selection)refreshInspectorPoster(selection);
  for(const incoming of items) {
    const asset=cached.get(incoming.id);
    if(!asset)continue;
    const posterChanged=updatePosterMetadata(asset,incoming);
    let updated=false;
    for(const field of ['sourceOnline','hasRegisteredProxy','proxyOnline','registeredProxyUnavailable']) {
      // A catalog response may intentionally omit an obsolete proxy availability snapshot.
      const supplied=incoming[field]!=null || (catalog && (field==='proxyOnline' || field==='registeredProxyUnavailable'));
      if(supplied && asset[field]!==incoming[field]) {
        asset[field]=incoming[field];
        updated=true;
      }
    }
    if(updated || posterChanged)changes.set(asset.id,{asset,posterChanged});
  }
  if(!changes.size)return;
  for(const row of document.querySelectorAll('#main [data-asset]')) {
    const change=changes.get(row.dataset.asset);
    if(!change)continue;
    const {asset,posterChanged}=change;
    const poster=row.querySelector('.clip-poster');
    if(poster) {
      if(posterChanged)poster.firstElementChild?.replaceWith(thumbnailPicture(asset,poster.classList.contains('clip-poster-compact')));
      poster.classList.toggle('source-offline',asset.sourceOnline===false);
      poster.dispatchEvent(new Event('sam:poster-updated'));
    }
    row.querySelector('.clip-availability')?.replaceChildren(...clipAvailabilityBadges(asset).filter(Boolean));
  }
}
function clipTiles(page, bins=[]) {
  return h('div',{class:'clip-tiles'},bins,page.items.map(a=>{
    const hit=page.matches?.[a.id];
    return h('button',{class:'clip-tile'+(state.selected===a.id?' on':''),'data-asset':a.id,
      onclick:event=>chooseCatalogClip(event,a,hit),ondblclick:event=>{if(!event.metaKey && !event.ctrlKey)expandPlayer(a.id,hit?.timeSeconds);}},
      clipThumbnail(a),
      h('strong',{},a.fileName),h('small',{},[a.mediaKind,hit?searchHitLabel(a,hit):a.mediaKind==='Image'?null:clock(a.durationSeconds)].filter(Boolean).join(' · ')),
      clipAvailabilityGroup(a),
      reviewLabels(a.review).map(label=>h('span',{class:'tile-mark'},label)));
  }));
}
"""#
}
#endif
