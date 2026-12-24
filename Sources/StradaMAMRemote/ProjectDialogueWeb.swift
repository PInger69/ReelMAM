#if canImport(CryptoKit) && canImport(Network)
extension WebApp {
    static let projectDialogueJS = #"""
let dialogueRefreshTimer;
// What was typed into a clip's transcript under the current catalogue search, and the match or line
// that was just chosen, kept while a short match reopens as the full clip.
let dialogueSearch = {id:null};

function projectClipDialogue(asset, detail, video, playable, current, line, seek) {
  const path = '/v1/assets/' + encodeURIComponent(asset.id);
  const progress = h('p',{class:'dim',role:'status'});
  const list = h('div',{class:'dialogue-list',role:'group','aria-label':'Transcript'});
  const field = h('input',{type:'search',maxlength:256,placeholder:'Search this transcript','aria-label':'Search this transcript'});
  const count = h('span',{class:'dim',role:'status'});
  const previous = h('button',{type:'button',onclick:()=>go(-1)},'Previous');
  const next = h('button',{type:'button',onclick:()=>go(1)},'Next');
  const tools = h('div',{class:'dialogue-tools'},field,previous,next,count);
  const hint = playable ? h('p',{class:'hint'},'Click a line to go there · ↑ ↓ move line by line') : null;
  const exports = h('div',{class:'row'},
    h('a',{href:path+'/transcript.pdf',download:''},'Download PDF for review'),
    h('a',{href:path+'/transcript.docx',download:''},'Download Word'),
    h('a',{href:path+'/captions.srt',download:''},'Download SRT'));
  const section = h('section',{class:'group clip-dialogue',hidden:true,'aria-label':'Dialogue'},
    h('h3',{},'Dialogue'),progress,tools,hint,list,exports);
  let track;
  const toggle = h('button',{type:'button',class:'caption-toggle',hidden:true,
    title:'Closed captions','aria-label':'Closed captions','aria-pressed':'false',onclick:()=>{
    if (!track) return;
    const enabled = track.track.mode !== 'showing';
    track.track.mode = enabled ? 'showing' : 'disabled';
    toggle.setAttribute('aria-pressed',String(enabled));
  }},'CC');
  const states = {
    queued:'Dialogue is queued for search.',
    running:'Transcribing dialogue…',
    waiting:'Waiting for on-device speech recognition.',
    noDialogue:'No dialogue found.',
    partial:'Some dialogue could not be transcribed.',
    failed:'Dialogue transcription needs attention.'
  };

  let rows=[], items=[], words='', hits=[], hit=-1, spoken=-1, touched=0, typing;
  const lineTime = seconds=>asset.mediaKind==='Video'?sourceTC(asset,seconds):clock(seconds);
  // A short match reopens as the full clip, which then takes up at the same match or line.
  function move(seconds, place) {
    dialogueSearch={...(dialogueSearch.id===asset.id?dialogueSearch:{}),id:asset.id,query:state.q,...place};
    seek(seconds);
    if (current()) { delete dialogueSearch.hit; delete dialogueSearch.line; }
  }
  const matches = i => {
    const text=rows[i].text.toLowerCase();
    if (text.includes(words)) return true;
    // A phrase can run on from one line into the next.
    const after=rows[i+1]?.text.toLowerCase();
    return after!=null && !after.includes(words) && (text+' '+after).includes(words);
  };
  const draw = i => items[i].replaceChildren(line(rows[i],words,{label:lineTime,open:seconds=>move(seconds,{line:i})}));
  // Scrolls only the transcript, so the picture stays where it is.
  function show(i) {
    const item=items[i], box=list.getBoundingClientRect(), place=item.getBoundingClientRect();
    if (place.top<box.top || place.bottom>box.bottom) list.scrollTop+=place.top-box.top-(box.height-place.height)/3;
  }
  function find(text) {
    clearTimeout(typing); typing=undefined;
    const before=hits;
    words=text.trim().toLowerCase().replace(/\s+/g,' ');
    dialogueSearch={id:asset.id,query:state.q,text};
    hits=words ? rows.map((_,i)=>i).filter(matches) : [];
    hit=-1;
    for (const i of new Set([...before,...hits])) { draw(i); items[i].classList.remove('found'); }
    label();
    if (hits.length) show(hits[0]);
  }
  function label() {
    count.textContent=!words?'':!hits.length?'No matches':hit<0?hits.length+(hits.length===1?' match':' matches'):(hit+1)+' of '+hits.length;
    previous.disabled=next.disabled=!hits.length;
  }
  function go(step) {
    if (typing) find(field.value);
    if (!hits.length) return;
    if (hit>=0) items[hits[hit]].classList.remove('found');
    hit=hit<0 ? (step>0?0:hits.length-1) : (hit+step+hits.length)%hits.length;
    items[hits[hit]].classList.add('found');
    label(); show(hits[hit]);
    move(rows[hits[hit]].startSeconds,{hit});
  }
  field.addEventListener('input',()=>{clearTimeout(typing);typing=setTimeout(()=>find(field.value),120);});
  field.addEventListener('keydown',e=>{ if(e.key==='Enter'){e.preventDefault();go(e.shiftKey?-1:1);} });
  for (const kind of ['wheel','pointerdown']) list.addEventListener(kind,()=>{touched=Date.now();},{passive:true});
  // Safari and the desktop app do not focus a clicked button, and the arrow keys start from the focused line.
  list.addEventListener('click',e=>e.target.closest('.line-text')?.focus({preventScroll:true}));
  list.addEventListener('keydown',e=>{
    if (!e.target.classList.contains('line-text')) return;
    if (e.key===' ' && playable) { e.preventDefault(); e.stopPropagation(); keys.toggle?.(); return; }
    if (e.key!=='ArrowDown' && e.key!=='ArrowUp') return;
    const i=items.findIndex(item=>item.contains(e.target))+(e.key==='ArrowDown'?1:-1);
    e.preventDefault();
    if (!items[i]) return;
    items[i].querySelector('.line-text').focus({preventScroll:true});
    touched=Date.now(); show(i); move(rows[i].startSeconds,{line:i});
  });
  // The line being spoken is marked, and kept in view unless someone is reading elsewhere in the list.
  function follow() {
    if (!current() || !items.length) return;
    let low=0, high=rows.length;
    while (low<high) { const middle=(low+high)>>1; if (rows[middle].startSeconds<=video.currentTime+0.02) low=middle+1; else high=middle; }
    if (low-1===spoken) return;
    items[spoken]?.classList.remove('spoken'); items[spoken]?.removeAttribute('aria-current');
    spoken=low-1;
    items[spoken]?.classList.add('spoken'); items[spoken]?.setAttribute('aria-current','true');
    if (spoken>=0 && Date.now()-touched>4000) show(spoken);
  }
  if (playable) for (const kind of ['timeupdate','seeked']) video.addEventListener(kind,follow);

  function render() {
    const job=detail.transcription, message=job?.detail || states[job?.state] || '';
    progress.textContent=message;
    progress.hidden=!message;
    const latest=detail.transcript || [];
    if (JSON.stringify(latest)!==JSON.stringify(rows)) {
      rows=latest; hits=[]; spoken=-1;
      items=rows.map(()=>h('div',{class:'dialogue-row'}));
      words='';
      items.forEach((_,i)=>draw(i));
      list.replaceChildren(...items);
      if (field.value.trim()) find(field.value); else label();
    }
    section.hidden=!rows.length && !message;
    for (const part of [tools,hint,list,exports]) if (part) part.hidden=!rows.length;
    toggle.hidden=!playable || !rows.length;
    if (playable && rows.length && !track) {
      track=h('track',{kind:'captions',label:'Dialogue',src:path+'/captions.vtt'});
      video.append(track);
    } else if (!rows.length && track) {
      track.remove();
      track=undefined;
      toggle.setAttribute('aria-pressed','false');
    }
  }
  async function refresh() {
    if (!current()) return;
    try {
      const update=await json(path+'/transcription');
      if (!current()) return;
      detail.transcript=update.transcript;
      detail.transcription=update;
      render();
    } catch(error) {
      if (error instanceof AuthError && current()) return signedOut('Your session ended. Sign in again.');
    }
    poll();
  }
  function poll() {
    if (!current()) return;
    if (['queued','running','waiting'].includes(detail.transcription?.state)) {
      dialogueRefreshTimer=setTimeout(refresh,detail.transcription.state==='waiting'?12000:5000);
    }
  }
  // A search that led here carries on inside the clip when its words were spoken.
  const kept=dialogueSearch.id===asset.id && dialogueSearch.query===state.q ? dialogueSearch : {};
  const wanted=kept.text ?? state.q;
  if (wanted && (kept.text!=null || (detail.transcript || []).some(s=>s.text.toLowerCase().includes(wanted.trim().toLowerCase())))) field.value=wanted;
  render();
  poll();
  // Once the panel is on the page it can be scrolled and focused.
  function shown() {
    if (section.hidden || !rows.length) return;
    const chosen=kept.line!=null ? kept.line : hits[kept.hit];
    if (chosen==null) { if (hits.length) show(hits[0]); return; }
    section.scrollIntoView({block:'end'});
    show(chosen);
    if (kept.line!=null) items[chosen].querySelector('.line-text').focus({preventScroll:true});
    else { hit=kept.hit; items[chosen].classList.add('found'); label(); field.focus({preventScroll:true}); }
    delete dialogueSearch.hit; delete dialogueSearch.line;
  }
  return {section,toggle,shown};
}
"""#

    static let projectDialogueCSS = """
.clip-dialogue [hidden],.caption-toggle[hidden] {display:none;}
/* The picture stays in sight while its transcript is read. */
.inspector:not(.full-player):has(.clip-dialogue:not([hidden]))>.viewer {position:sticky;top:var(--viewer-top,0px);z-index:2;}
.dialogue-tools {display:flex;align-items:center;gap:7px;flex-wrap:wrap;margin:7px 0;}
.dialogue-tools input {flex:1 1 150px;min-width:0;}
.dialogue-list {max-height:min(46vh,420px);overflow:auto;overscroll-behavior:contain;margin:6px 0;border:1px solid var(--separator);border-radius:6px;}
.dialogue-row {padding:0 6px;border-left:3px solid transparent;content-visibility:auto;contain-intrinsic-size:auto 36px;}
.dialogue-list .dialogue-line {flex-wrap:nowrap;align-items:baseline;padding:1px 0;}
.dialogue-list .line-text {flex:1 1 0;min-width:0;border:0;background:none;box-shadow:none;padding:4px 2px;overflow-wrap:anywhere;}
.dialogue-row:hover {background:var(--hover);}
.dialogue-row.spoken {border-left-color:var(--accent);background:var(--hover);}
.dialogue-row.found {background:var(--hover);}
.dialogue-row mark {background:var(--mark);color:inherit;border-radius:2px;}
.caption-toggle {margin-left:auto;font-weight:650;}
.caption-toggle[aria-pressed=true] {color:var(--on-accent);background:var(--accent);}
"""
}
#endif
