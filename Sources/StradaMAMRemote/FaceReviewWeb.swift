#if os(macOS) || os(iOS)
extension WebApp {
    static let faceReviewJS = #"""
function faceReviewPanel(title) {
  if (!faceView || !state.me.projectName) return;
  const faces = document.getElementById('faces'), gallery = faces?.querySelector(':scope > .face-grid');
  if (!gallery) return;
  document.getElementById('face-matches')?.remove();
  const heading=h('h2',{},title), status=h('p',{role:'status'}), grid=h('div',{class:'face-grid'});
  const tools=h('div',{class:'row'}), footer=h('div',{class:'row'});
  const panel=h('section',{id:'face-matches'},h('header',{},heading,h('button',{onclick:()=>panel.remove()},'Done')),tools,status,grid,footer);
  faces.insertBefore(panel,gallery); panel.scrollIntoView({block:'nearest'});
  return {panel,heading,status,grid,tools,footer};
}
function appearanceCard(item, actions) {
  return h('article',{class:'face-card'},h('img',{loading:'lazy',alt:'Appearance in '+item.clip,
    src:'/v1/cast/portrait?'+queryString({id:item.portrait})}),h('strong',{},item.clip),
    h('small',{class:'dim'},clock(item.seconds)+(item.confirmed?' · Confirmed reference':'')),actions);
}
async function reviewFaceMatches(target, label, notice='', asset=null) {
  const ui=faceReviewPanel(target?'Possible matches for '+label:asset?'Cast label review for this clip':'Review cast labels');
  if (!ui) return;
  let version=0, timer;
  const retry=h('button',{onclick:()=>read(true)},'Retry recognition');
  const see=h('button',{onclick:()=>reviewAppearances(target,label)},'Review clips');
  const benchmark=h('button',{onclick:async()=>{
    try {
      const res=await json('/v1/cast/trial');
      if (!ui.panel.isConnected) return;
      trial.replaceChildren(h('p',{},'Tested each example with its entire clip left out.'),
        ...res.people.map(p=>h('div',{class:'row'},h('strong',{},p.person.name),
          h('span',{},clipCountText(p.clips)+' sampled · '+p.correct+' correct · '+p.wrong+' wrong · '+p.missed+' undecided · '+p.insufficient+' untestable'),
          h('button',{onclick:()=>reviewAppearances(p.person.id,p.person.name,true)},'Find reference clips'))));
    } catch(e) { trial.textContent=e.message; }
  }},'Test confirmed examples');
  const trial=h('div',{role:'status'});
  if (target) ui.tools.append(see);
  ui.tools.append(benchmark,trial);
  function failure(e) {
    if (e instanceof AuthError) return signedOut();
    if (!ui.panel.isConnected) return;
    ui.status.textContent=e.message; ui.footer.replaceChildren(retry);
  }
  async function decide(item, decision, person) {
    clearTimeout(timer); ++version;
    ui.grid.querySelectorAll('button').forEach(b=>b.disabled=true);
    try {
      if (!state.me.initials) await askInitials();
      await json('/v1/cast/review-match?'+queryString({target:person.id,name:person.name,candidate:item.candidate,portrait:item.portrait,previousName:item.currentName || '',decision}),{method:'POST'});
      if (!ui.panel.isConnected) return;
      notice=decision==='confirm'?'Saved a reference for '+person.name+'.':'Suggestion dismissed.';
      refreshFaces(); await read(false);
    } catch(e) { failure(e); }
  }
  async function read(start) {
    if (!ui.panel.isConnected) return;
    const current=++version;
    clearTimeout(timer); ui.footer.replaceChildren();
    try {
      if (!ui.panel.isConnected) return;
      if (start) await json('/v1/cast/prepare-identities',{method:'POST'});
      const page=target ? await json('/v1/cast/matches?'+queryString({target})) :
        await json('/v1/cast/conflicts'+(asset?'?'+queryString({asset}):''));
      if (!ui.panel.isConnected || version!==current) return;
      const worker=page.worker;
      const suggestions=target ? page.matches.map(appearance=>({appearance,target:{id:target,name:page.name}})) : page.review.suggestions;
      let tip;
      if (!worker) tip='Recognition worker unavailable.';
      else if (worker.error) tip=worker.error;
      else if (worker.busy || worker.pending) tip='Preparing faces · '+worker.ready+' ready · '+worker.pending+' remaining.';
      else if (target && !page.references) tip='Save a clear reference for '+page.name+' to find matches.';
      else if (!suggestions.length) tip=target?'No likely matches among the indexed appearances.':'No suggested changes among the labels S.A.M. could compare.';
      else if (target) tip='Review possible matches for '+page.name+' by clip.';
      else tip=clipCountText(page.review.clips)+' with suggested label changes.';
      const coverage=page.review?.missingReferences || [];
      ui.status.textContent=[notice,tip,coverage.length?'A confirmed reference is needed for '+coverage.join(', ')+'.':'',
        worker?.skipped ? worker.skipped+' portraits lack usable landmarks.':''].filter(Boolean).join(' ');
      ui.grid.replaceChildren(...suggestions.map(({appearance:item,target:person})=>appearanceCard(item,h('div',{class:'appearance-action'},
        h('span',{},'Current label · '+(item.currentName || 'Unknown')),h('strong',{},'Suggested · '+person.name),
        h('div',{class:'row'},h('button',{class:'primary',onclick:()=>decide(item,'confirm',person)},'Confirm '+person.name),
        h('button',{onclick:()=>decide(item,'dismiss',person)},'Dismiss suggestion'))))));
      if (worker?.busy) timer=setTimeout(()=>read(false),2500);
      else if (worker?.error) ui.footer.replaceChildren(retry);
      else if (worker?.pending) timer=setTimeout(()=>read(true),1000);
    } catch(e) { failure(e); }
  }
  ui.status.textContent='Comparing appearances with confirmed cast references…';
  await read(true);
}
async function reviewAppearances(person, label, newClips=false) {
  const title=label?'Clips with '+label:'Clips with this face';
  const ui=faceReviewPanel(title);
  if (!ui) return;
  const filter=h('input',{placeholder:'Filter by clip filename','aria-label':'Filter by clip filename'});
  let clip='',offset=0,version=0,notice='',selectedClip=null,clipOffset=0;
  const mode=h('button',{type:'button','aria-pressed':String(newClips),onclick:()=>{
    newClips=!newClips; mode.setAttribute('aria-pressed',String(newClips));offset=0;notice='';load();
  }},'New reference clips');
  const find=h('form',{onsubmit:e=>{e.preventDefault();clip=filter.value.trim();offset=0;load();}},filter,h('button',{type:'submit'},'Find clips'));
  const back=h('button',{type:'button',hidden:true,onclick:()=>showSightings(null)},'Back to clips');
  if (label) ui.tools.append(mode);
  ui.tools.append(find,back);
  function showSightings(item) {
    if (item) { clipOffset=offset; offset=0; } else offset=clipOffset;
    selectedClip=item;
    notice='';
    ui.heading.textContent=item?'Individual sightings in '+item.clip:title;
    find.hidden=mode.hidden=!!item;
    back.hidden=!item;
    load();
  }
  async function load() {
    const current=++version;
    try {
      const page=await json('/v1/cast/appearances?'+queryString({person,clip,offset,newClips:newClips?1:0,
        ...(selectedClip?{asset:selectedClip.asset,samples:1}:{})}));
      if (!ui.panel.isConnected || current!==version) return;
      if (!page.items.length && offset) { offset=0; return load(); }
      const coverage=newClips?page.referenceCount+' usable '+(page.referenceCount===1?'reference':'references')+' across '+clipCountText(page.referenceClips)+'.':'';
      const hint=newClips ? (page.items.length?'Choose a person to save a reference from that clip.':'No new reference clips match this filter.') :
        selectedClip ? (page.items.length?'Change a label on one sighting.':'No remaining sightings for this face in the clip.') :
        (page.items.length?'Each clip appears once. Open individual sightings to correct a label.':'No clips match this filter.');
      ui.status.textContent=[notice,coverage,hint].filter(Boolean).join(' ');
      ui.grid.replaceChildren(...page.items.map(item=>{
        const play=h('button',{type:'button',onclick:()=>{setFaceView(false);openClip(item.asset,item.seconds);}},'Open clip');
        if (!newClips && !selectedClip) return appearanceCard(item,h('div',{class:'row'},play,
          h('button',{type:'button',onclick:()=>showSightings(item)},'Review sightings')));
        const pick=h('select',{'aria-label':'Cast member'},...(newClips?[h('option',{value:'',disabled:true},'Choose cast member…')]:[]),...page.people.map(p=>h('option',{value:p.id},p.name)),h('option',{value:'__new__'},'New name…'));
        pick.value=newClips?'':(label?person:'__new__');
        const name=h('input',{maxlength:100,placeholder:'Enter name','aria-label':'New cast name',hidden:pick.value!=='__new__'});
        const save=h('button',{type:'submit',disabled:newClips},newClips?'Save reference':'Save sighting');
        pick.onchange=()=>{name.hidden=pick.value!=='__new__';save.disabled=!pick.value;};
        const msg=h('small',{role:'status'});
        const form=h('form',{onsubmit:async e=>{
          e.preventDefault(); const existing=page.people.find(p=>p.id===pick.value);
          const chosen=existing?.name || name.value.trim();
          if (!chosen) { name.focus(); return; }
          save.disabled=true;
          try {
            if (!state.me.initials) await askInitials();
            const saved=await json('/v1/cast/label-appearance?'+queryString({portrait:item.portrait,previous:person,previousName:label,confirmed:item.confirmed?1:0,
              name:chosen,...(existing?{target:existing.id}:{})}),{method:'POST'});
            if (!ui.panel.isConnected) return;
            refreshFaces();
            notice=newClips?'Saved a reference for '+saved.name+'.':'Saved this sighting as '+saved.name+'.';
            await load();
          } catch(error) { if(error instanceof AuthError)return signedOut();msg.textContent=error.message;save.disabled=false; }
        }},pick,name,save);
        return appearanceCard(item,h('div',{class:'appearance-action'},form,msg,play));
      }));
      ui.footer.replaceChildren(h('button',{disabled:!offset,onclick:()=>{offset-=24;load();}},'Previous'),
        h('span',{},page.items.length?(offset+1)+'–'+(offset+page.items.length):'0'),
        h('button',{disabled:!page.more,onclick:()=>{offset+=24;load();}},'Next'));
    } catch(e) {
      if (e instanceof AuthError) return signedOut();
      if (ui.panel.isConnected) ui.status.textContent=e.message;
    }
  }
  await load();
}
"""#
}
#endif
