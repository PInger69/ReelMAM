#if canImport(CryptoKit) && canImport(Network)
extension WebApp {
    static let projectDialogueJS = #"""
let dialogueRefreshTimer;

function projectClipDialogue(asset, detail, video, playable, current, line) {
  const path = '/v1/assets/' + encodeURIComponent(asset.id);
  const transcript = h('div');
  const progress = h('p',{class:'dim',role:'status'});
  const download = h('a',{href:path+'/captions.srt',download:'',hidden:true},'Download SRT');
  const section = h('section',{class:'group clip-dialogue',hidden:true,'aria-label':'Dialogue'},
    h('h3',{},'Dialogue'),progress,transcript,download);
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
  function render() {
    const rows=detail.transcript || [], job=detail.transcription;
    const message=job?.detail || states[job?.state] || '';
    progress.textContent=message;
    progress.hidden=!message;
    transcript.replaceChildren(...rows.map(line));
    section.hidden=!rows.length && !message;
    download.hidden=!rows.length;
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
    follow();
  }
  function follow() {
    if (!current()) return;
    if (['queued','running','waiting'].includes(detail.transcription?.state)) {
      dialogueRefreshTimer=setTimeout(refresh,detail.transcription.state==='waiting'?12000:5000);
    }
  }
  render();
  follow();
  return {section,toggle};
}
"""#

    static let projectDialogueCSS = """
.clip-dialogue>a {display:inline-block;margin-top:8px;}
.clip-dialogue>a[hidden],.clip-dialogue p[hidden],.caption-toggle[hidden] {display:none;}
.caption-toggle {margin-left:auto;font-weight:650;}
.caption-toggle[aria-pressed=true] {color:var(--on-accent);background:var(--accent);}
"""
}
#endif
