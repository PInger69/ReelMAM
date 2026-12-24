#if canImport(CryptoKit) && canImport(Network)
extension WebApp {
    static let castBinJS = #"""
let castBin = null, castVersion = 0, castPoll, castTyping;
function closeCastBin() {
  if (!castBin) return;
  castBin = null; ++castVersion; clearInterval(castPoll); clearTimeout(castTyping);
  document.querySelector('.window')?.classList.remove('cast-bin-open');
  document.getElementById('cast-bin')?.replaceChildren();
}
function clearClip() {
  ++detailVersion; releasePlayer(); state.selected = null; state.detail = null;
  document.querySelector('.window')?.classList.remove('clip-selected');
  document.getElementById('detail').replaceChildren(nothingChosen());
}
function castName(person, people) {
  return people.some(p => p.id !== person.id && p.name === person.name) ? person.name+' ('+person.id.slice(0,6)+')' : person.name;
}
async function enterCastBin(saved = null, requestedNames = null) {
  if (!state.me.initials) await askInitials();
  closeCastBin();
  if (faceView) setFaceView(false);
  clearTimeout(searchTimer); ++searchVersion; state.q = ''; state.binId = saved?.id || '';
  document.querySelector('.toolbar input[type=search]').value='';
  const view = {ids:[...(saved?.castPeople || [])], saved, offset:0, mode:'Thumbnails', options:[], spoken:'', speaker:'', metadata:''};
  castBin = view; clearClip();
  document.querySelector('.window').classList.add('cast-bin-open');
  drawBins();
  document.getElementById('title').textContent = saved?.name || 'Cast bin';
  document.getElementById('subtitle').textContent = '';
  const panel = document.getElementById('cast-bin');
  panel.replaceChildren(h('p',{class:'more'},'Loading cast…'));
  try {
    const options = await json('/v1/cast-bins/options');
    if (castBin !== view) return;
    view.options = options.people;
    if (requestedNames) {
      const resolved = requestedNames.map(name=>options.people.filter(p=>p.name.toLowerCase()===name.toLowerCase()));
      view.ids = [...new Set(resolved.filter(matches=>matches.length===1).map(matches=>matches[0].id))];
      if (resolved.some(matches=>matches.length!==1)) {
        view.unresolved = requestedNames.filter((_,i)=>resolved[i].length!==1);
      }
    }
    const select = h('select',{'aria-label':'Add person to cast bin'});
    const chips = h('div',{class:'row'});
    function peopleControls() {
      select.replaceChildren(h('option',{value:''},'Add a person…'), ...view.options.filter(p=>!view.ids.includes(p.id)).map(p=>h('option',{value:p.id},castName(p,view.options))));
      chips.replaceChildren(...view.ids.map(id=>{
        const name = view.options.find(p=>p.id===id)?.name || 'Unavailable person';
        return h('button',{title:'Remove '+name,'aria-label':'Remove '+name,onclick:()=>{view.ids=view.ids.filter(v=>v!==id); changedPeople();}},name+' ×');
      }));
    }
    const speaker = h('select',{'aria-label':'Transcript speaker'}, h('option',{value:''},'Any speaker'),
      ...view.options.map(p=>h('option',{value:p.id},castName(p,view.options))));
    const spoken = h('input',{type:'text',maxlength:256,placeholder:'Spoken word or phrase','aria-label':'Spoken word or phrase'});
    const metadata = h('input',{type:'text',maxlength:256,placeholder:'Filename, reel or notes','aria-label':'Filter clip metadata'});
    const picker = h('div',{class:'cast-filters'}, h('strong',{},'People in clip'),select,chips);
    const saveName = h('input',{type:'text',maxlength:160,'aria-label':'Cast bin name',placeholder:'Bin name'});
    const saveMessage = h('span',{role:'status'});
    const save = h('button',{onclick:async()=>{
      const name=saveName.value.trim(); if (!name || !view.ids.length || view.unresolved?.length) return;
      save.disabled=true;
      try {
        const r=await json('/v1/cast-bins/save?'+queryString({people:view.ids.join(','),name}),{method:'POST'});
        if(castBin!==view) return;
        await loadBins(); if(castBin!==view) return;
        view.saved=state.bins.find(b=>b.id===r.id); state.binId=r.id; drawBins();
        document.getElementById('title').textContent=name; saveMessage.textContent='Saved in Bins.';
      } catch(e) { if(e instanceof AuthError) return signedOut(); saveMessage.textContent=e.message; }
      finally {save.disabled=!view.ids.length || !!view.unresolved?.length;}
    }},'Save bin');
    function changedPeople() {
      view.unresolved=null; view.saved=null; state.binId=''; view.offset=0;
      saveName.value=view.ids.map(id=>view.options.find(p=>p.id===id)?.name).filter(Boolean).join(' + ');
      saveMessage.textContent=''; save.disabled=!view.ids.length || !!view.unresolved?.length;
      document.getElementById('title').textContent='Cast bin'; peopleControls(); drawBins(); clearClip(); refreshCastBin();
    }
    select.onchange=()=>{ if(select.value){view.ids.push(select.value);changedPeople();} };
    saveName.value=saved?.name || view.ids.map(id=>view.options.find(p=>p.id===id)?.name).filter(Boolean).join(' + ');
    save.disabled=!view.ids.length || !!view.unresolved?.length;
    function refine() {
      view.offset=0; view.spoken=spoken.value.trim(); view.metadata=metadata.value.trim(); view.speaker=speaker.value;
      ++castVersion; clearTimeout(castTyping); clearClip();
      castTyping=setTimeout(refreshCastBin,180);
    }
    spoken.oninput=metadata.oninput=speaker.onchange=refine;
    const modeButtons=['Thumbnails','Metadata'].map(mode=>h('button',{'aria-pressed':String(view.mode===mode),onclick:()=>{
      view.mode=mode; for(const b of modeButtons)b.setAttribute('aria-pressed',String(b.textContent===mode)); if(view.page) drawCastResults(view);
    }},mode));
    const scan=h('small',{class:'dim',id:'cast-scan'},scanSummary(options));
    const saveRow=(state.me.canNameFaces || state.me.projectRole==='editor' || state.me.canManageProjects)?h('div',{class:'row'},saveName,save,saveMessage):null;
    panel.replaceChildren(h('section',{class:'cast-tools'},picker,h('div',{class:'cast-filters'},spoken,speaker,metadata),saveRow,
      h('div',{class:'cast-filters'},...modeButtons,h('button',{onclick:()=>refreshCastBin()},'Refresh'),scan)),
      h('section',{id:'cast-results','aria-live':'polite'}));
    view.syncOptions=async()=>{
      const latest=await json('/v1/cast-bins/options');
      if(castBin!==view)return;
      scan.textContent=scanSummary(latest);
      if(JSON.stringify(latest.people)!==JSON.stringify(view.options)){
        view.options=latest.people; peopleControls();
        speaker.replaceChildren(h('option',{value:''},'Any speaker'), ...view.options.map(p=>h('option',{value:p.id},castName(p,view.options))));
        speaker.value=view.speaker;
      }
    };
    castPoll=setInterval(async()=>{
      if(document.hidden || castBin!==view)return;
      try {await view.syncOptions(); if(castBin===view)await refreshCastBin();}
      catch(e){ if(e instanceof AuthError)signedOut(); }
    },30000);
    peopleControls(); await refreshCastBin();
  } catch(e) {
    if(castBin!==view)return;
    if(e instanceof AuthError) return signedOut();
    panel.replaceChildren(h('div',{class:'more bad'},e.message),h('button',{onclick:()=>enterCastBin(saved,requestedNames)},'Retry'));
  }
}
function scanSummary(options) { return options.completed+' of '+options.catalogued+' catalogued clips have a completed face scan on record.'; }
async function refreshCastBin() {
  clearTimeout(castTyping);
  const view=castBin, version=++castVersion;
  if(!view)return;
  const results=document.getElementById('cast-results');
  if(!results)return;
  if(!view.ids.length || view.unresolved?.length) {
    const messages=(view.unresolved || []).map(name=>view.options.some(p=>p.name.toLowerCase()===name.toLowerCase())
      ? 'Choose which '+name+' you mean from Add a person.'
      : 'No named cast entry for '+name+'. Name their face in Find faces on the studio Mac.');
    view.page=null; results.replaceChildren(h('p',{class:'more'},messages.length ? messages.join(' ') :
      view.options.length ? 'Choose everyone who must appear in each clip.' : 'Name a face in Find faces on the studio Mac to build your first cast bin.'));
    document.getElementById('subtitle').textContent=''; return;
  }
  try {
    const params={...reviewFilters,people:view.ids.join(','),offset:view.offset,limit:48,spoken:view.spoken,speaker:view.speaker,metadata:view.metadata};
    const page=await json('/v1/cast-bins?'+queryString(params));
    if(castBin!==view || castVersion!==version)return;
    if(view.offset>0 && view.offset>=page.total){view.offset=Math.floor(Math.max(0,page.total-1)/48)*48; return refreshCastBin();}
    view.page=page;
    const selection=page.items.find(asset=>asset.id===state.selected);
    if(selection)refreshInspectorPoster(selection);
    drawCastResults(view);
  } catch(e) {
    if(castBin!==view || castVersion!==version)return;
    if(e instanceof AuthError) return signedOut();
    results.replaceChildren(h('p',{class:'more bad'},e.message));

  }
}
function drawCastResults(view) {
  const page=view.page, results=document.getElementById('cast-results');
  document.getElementById('subtitle').textContent=clipCountText(page.total)+' · '+page.transcribed+' of '+page.castTotal+' cast clips have transcript text';
  if(!page.items.length) {
    results.replaceChildren(h('p',{class:'more'},view.speaker?'No matching transcript lines with that speaker label.':view.spoken && page.castTotal && !page.transcribed?'These clips have no transcript text yet. On the studio Mac, select a clip and choose Dialogue → Analyse with A.I.':view.spoken?'No matching indexed dialogue in this bin.':'No clips match every filter.')); return;
  }
  const choose=a=>openClip(a.id,a.seconds);
  let rows;
  if(view.mode==='Thumbnails') {
    rows=h('div',{class:'cast-grid'},page.items.map(a=>{
      const params={asset:a.id};
      if(a.posterRevision)params.poster=a.posterRevision;
      const poster=h('img',{loading:'lazy',alt:'',src:'/v1/cast-bins/poster?'+queryString(params)});
      poster.addEventListener('error',()=>poster.replaceWith(h('span',{class:'poster-missing'},'Preview unavailable')));
      return h('button',{class:'cast-tile',onclick:()=>choose(a),ondblclick:()=>expandPlayer(a.id,a.seconds)},poster,h('strong',{},a.fileName),h('small',{},a.matchTimecode+' · '+clock(a.durationSeconds)), a.snippet?h('span',{},a.snippet):null);
    }));
  } else {
    rows=h('div',{class:'cast-table'},h('table',{},h('thead',{},h('tr',{},['Clip','Reel','Picture','Duration','Match timecode','Dialogue'].map(k=>h('th',{},k)))),
      h('tbody',{},page.items.map(a=>h('tr',{onclick:()=>choose(a),ondblclick:()=>expandPlayer(a.id,a.seconds)},h('td',{},h('button',{},a.fileName)),[a.reelName || '—',a.formatName,clock(a.durationSeconds),a.matchTimecode,a.snippet || '—'].map(k=>h('td',{title:k},k)))))));
  }
  const navigate=offset=>{view.offset=offset; refreshCastBin();};
  const pages=h('div',{class:'cast-filters pages'},h('span',{},(page.offset+1)+'–'+(page.offset+page.items.length)+' of '+page.total),
    h('button',{disabled:page.offset===0,onclick:()=>navigate(Math.max(0,page.offset-48))},'Previous'),
    h('button',{disabled:page.offset+page.items.length>=page.total,onclick:()=>navigate(page.offset+48)},'Next'));
  results.replaceChildren(rows,pages);
}
// Lines under a clip say how to show their time and where a click goes; elsewhere a click opens the clip there.
function dialogueLine(s, asset, query, studio, castNames, at={label:clock,open:seconds=>openClip(asset,seconds)}) {
  const speakerName=castNames.get(s.speakerPersonID) || s.speaker;
  const line=h('div',{class:'dialogue-line'},h('button',{class:'line-text',onclick:()=>at.open(s.startSeconds)},
    at.label(s.startSeconds)+'  ', speakerName?speakerName+' · ':'',highlight(s.text,query)));
  if(studio) {
    const edit=h('button',{onclick:async()=>{
      edit.disabled=true;
      try {
        const options=await json('/v1/cast-bins/options'); if(!line.isConnected)return;
        const choice=h('select',{'aria-label':'Assign transcript speaker'},h('option',{value:''},'Unlabelled'),
          options.people.map(p=>h('option',{value:p.id},castName(p,options.people))));
        choice.value=s.speakerPersonID || '';
        const confirm=h('button',{onclick:async()=>{
          confirm.disabled=true;
          try {
            await json('/v1/cast-bins/speaker?'+queryString({asset:s.assetID || asset,segment:s.id,previous:s.speakerPersonID || '',previousLabel:s.speaker || '',person:choice.value}),{method:'POST'});
            if(!line.isConnected)return;
            s.speakerPersonID=choice.value || null; s.speaker=null;
            for(const p of options.people)castNames.set(p.id,p.name);
            line.replaceWith(dialogueLine(s,asset,query,studio,castNames,at));
            if(castBin)refreshCastBin();
          } catch(e){if(e instanceof AuthError)return signedOut(); msg.textContent=e.message;confirm.disabled=false;}
        }},'Save speaker');
        const msg=h('small',{role:'status'});
        edit.replaceWith(choice,confirm,h('button',{onclick:()=>line.replaceWith(dialogueLine(s,asset,query,studio,castNames,at))},'Cancel'),msg);
      } catch(e){if(e instanceof AuthError)return signedOut();edit.disabled=false;edit.textContent='Retry speaker label';}
    }},'Label speaker');
    line.append(edit);
  }
  return line;
}
"""#
}
#endif
