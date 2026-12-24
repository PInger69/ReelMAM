// This catalogue exists exclusively in the offline sample web view.
(() => {
  'use strict';
  const data = window.sampleProjectData;
  delete window.sampleProjectData;
  const clips = new Map();
  const media = new Map();
  const edits = data.edits;
  function blobURL(base64, type) {
    const bytes = Uint8Array.from(atob(base64), byte => byte.charCodeAt(0));
    return URL.createObjectURL(new Blob([bytes], {type}));
  }
  for (const item of data.media) {
    media.set('/v1/assets/'+item.id+'/poster', blobURL(item.poster,'image/jpeg'));
    media.set('/v1/proxies/'+item.id, blobURL(item.movie,'video/mp4'));
    clips.set(item.id, {id:item.id,fileName:item.title+'.mp4',formatName:'H.264',mediaKind:'Video',
      hasPoster:true,sourceRevision:'1',width:640,height:360,frameRateNum:24,frameRateDen:1,
      durationFrames:240,durationSeconds:10,startTimecodeFrames:0,startTimecode:'00:00:00:00',
      dropFrame:false,audioChannels:0,notes:'',originalBytes:item.bytes,
      proxy:{id:item.id,fileName:item.title+'.mp4',bytes:item.bytes}});
  }
  const user = {initials:'SR',name:'Sample reviewer',projectName:'Camera tests',projectRole:'editor'};
  const json = (obj,status=200) => new Response(JSON.stringify(obj),{status,headers:{'Content-Type':'application/json'}});
  const fields = ['priority','take','usage','footage'];
  function row(clip) { return {...clip,review:edits[clip.id]?.review || {}}; }
  function page(params) {
    const q=(params.get('q') || '').trim().toLowerCase(), matches={};
    const items=[];
    for(const clip of clips.values()) {
      const asset=row(clip);
      if(params.has('mediaKind') && params.get('mediaKind')!==asset.mediaKind)continue;
      if(fields.some(k=>params.has(k) && params.get(k)!==(asset.review[k] || 'unmarked')))continue;
      if(q && !asset.fileName.toLowerCase().includes(q)) {
        const tag=edits[clip.id]?.tags?.find(t=>t.label.toLowerCase().includes(q));
        if(!tag)continue;
        matches[clip.id]={kind:'tag',snippet:tag.label,timeSeconds:tag.startSeconds};
      }
      items.push(asset);
    }
    return {items,matches,total:items.length,offset:0};
  }
  async function handle(raw, options) {
    const url=new URL(raw,location.href);
    const params=url.searchParams, path=url.pathname;
    if(path==='/v1/me')return json(user);
    if(path==='/v1/bins')return json([]);
    if(path==='/v1/assets')return json(page(params));
    if(options.method==='HEAD' && media.has(path))return new Response(null,{status:200});
    const match=path.match(/^\/v1\/assets\/(cam-[1-3])(?:\/(review|tags))?$/);
    if(!match || !clips.has(match[1]))return json({error:'This control needs a connected studio.'},404);
    const [,id,action]=match, clip=clips.get(id);
    const current=edits[id] || {review:{},tags:[]};
    if(!action)return json({asset:row(clip),markers:[],transcript:[],tags:current.tags,cast:[],binIDs:[]});
    if(options.method!=='POST')return json({error:'Method unavailable.'},405);
    const next={review:{...current.review},tags:[...current.tags]};
    let result;
    if(action==='review') {
      const field=params.get('field');
      if(!fields.includes(field))return json({error:'Unknown review field.'},400);
      next.review[field]=params.get('value') || '';
      next.review.reviewedBy=user.name;
      next.review.reviewedAt=new Date().toISOString();
      result=next.review;
    } else {
      const label=(params.get('label') || '').trim(),time=Number(params.get('seconds'));
      if(!label || label.length>120 || !Number.isFinite(time))return json({error:'Enter a valid tag.'},400);
      const seconds=Math.max(0,Math.min(239,Math.round(time*24)))/24;
      result=next.tags.find(t=>t.label===label && t.startSeconds===seconds);
      if(!result) {
        result={kind:'human',label,startSeconds:seconds,endSeconds:seconds};
        next.tags.push(result);
      }
    }
    try {await window.webkit.messageHandlers.saveSample.postMessage({...edits,[id]:next});}
    catch {return json({error:'The device could not save this edit.'},500);}
    edits[id]=next;
    return json(result);
  }
  let writes=Promise.resolve();
  function request(path,options={}) {
    if(options.method!=='POST')return handle(path,options);
    const next=writes.then(()=>handle(path,options));
    writes=next.catch(()=>{});
    return next;
  }
  window.samSample={request,mediaURL(raw){return media.get(raw.split('?')[0]);}};
})();
