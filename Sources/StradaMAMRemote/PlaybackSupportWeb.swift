#if os(macOS) || os(iOS)
extension WebApp {
    static let localCopiesJS = #"""
// Per-origin, per-account read cache. The host remains authoritative for edits and access.
class SAMLocalCache {
  constructor(storage, origin, account, limit = 20 * 1024 ** 3) {
    this.storage=storage;this.origin=origin;this.account=account;this.limit=limit;
    this.name='sam-local-v1-'+encodeURIComponent(account);this.queue=Promise.resolve();this.generation=0;
  }
  key(path) { return this.origin+'/__sam_local/'+encodeURIComponent(path); }
  async entries() {
    const cache=await this.storage.open(this.name), keys=await cache.keys();
    return (await Promise.all(keys.map(async key=>({key,response:await cache.match(key)})))).filter(entry=>entry.response);
  }
  async usage() { return (await this.entries()).reduce((n,e)=>n+Number(e.response.headers.get('x-sam-size') || 0),0); }
  async clear() { this.generation++;await this.queue;await this.storage.delete(this.name); }
  async put(path, response, size) {
    const generation=this.generation;
    const operation=async()=>{
      if(generation!==this.generation || !Number.isSafeInteger(size) || size<0 || size>this.limit)return false;
      const cache=await this.storage.open(this.name),key=this.key(path);
      await cache.delete(key);
      let entries=await this.entries(),used=entries.reduce((n,e)=>n+Number(e.response.headers.get('x-sam-size') || 0),0);
      entries.sort((a,b)=>Number(a.response.headers.get('x-sam-time'))-Number(b.response.headers.get('x-sam-time')));
      for(const entry of entries){if(used+size<=this.limit)break;await cache.delete(entry.key);used-=Number(entry.response.headers.get('x-sam-size') || 0);}
      const headers=new Headers(response.headers);headers.set('x-sam-size',String(size));headers.set('x-sam-time',String(Date.now()));
      await cache.put(key,new Response(response.body,{status:200,headers}));return true;
    };
    const pending=this.queue.then(operation);this.queue=pending.catch(()=>{});return pending;
  }
  async metadata(path, value) {
    const text=JSON.stringify(value),size=new TextEncoder().encode(text).length;
    return this.put('meta:'+path,new Response(text,{headers:{'Content-Type':'application/json'}}),size);
  }
  async proxy(path, request, signal) {
    // Revalidate identity AND authorization before reusing any local media.
    const generation=this.generation;
    const head=await request(path,{method:'HEAD',cache:'no-store',signal});
    if(head.status!==200)throw new Error('Proxy unavailable ('+head.status+').');
    const etag=head.headers.get('etag'),size=Number(head.headers.get('content-length'));
    if(!etag || !Number.isSafeInteger(size) || size<=0 || size>this.limit) return null;
    const key='proxy:'+path+':'+etag,cache=await this.storage.open(this.name);
    let saved=await cache.match(this.key(key));
    if(!saved) {
      const response=await request(path,{cache:'no-store',signal,headers:{'If-Match':etag}});
      if(response.status!==200 || response.headers.get('etag')!==etag || Number(response.headers.get('content-length'))!==size)throw new Error('Proxy changed during download; retry.');
      if(generation!==this.generation)return null;
      if(await this.put(key,response,size))saved=await cache.match(this.key(key));
    }
    return saved;
  }
}
let localCopies=null, localMediaURL=null, backgroundCopy=null;
async function setupLocalCopies() {
  if(!state.me?.accountID || !globalThis.caches || window.samSample)return;
  const account=state.me.accountID;
  for(const name of await caches.keys())if(name.startsWith('sam-local-v1-') && name!=='sam-local-v1-'+encodeURIComponent(account))await caches.delete(name);
  let limit=20;
  try{limit=Number(localStorage.getItem('sam.cacheGB.'+account)) || 20;}catch{}
  localCopies=new SAMLocalCache(caches,location.origin,account,Math.max(1,Math.min(200,limit))*1024**3);
}
async function clearLocalCopies() {
  backgroundCopy?.abort();
  if(localMediaURL){URL.revokeObjectURL(localMediaURL);localMediaURL=null;}
  const cache=localCopies;localCopies=null;if(cache)await cache.clear();
  if(globalThis.caches)for(const name of await caches.keys())if(name.startsWith('sam-local-v1-'))await caches.delete(name);
}
// Keeps one local copy downloading while the same media streams. A newer clip replaces it.
function saveCopyInBackground(cache,path) {
  backgroundCopy?.abort();
  const controller=backgroundCopy=new AbortController();
  cache.proxy(path,(p,o)=>api(p,o),controller.signal).catch(()=>{});
}
// Has the host make the compact review while the proxy plays, then keeps a local copy of it.
async function makeReviewBehind(path,current) {
  try {
    for(let tries=0;tries<300 && current();tries++) {
      const res=await api(path,{method:'POST'});
      if(res.status===202){await sleep(2000);continue;}
      if(res.ok && localCopies)saveCopyInBackground(localCopies,scopedURL(path));
      return;
    }
  } catch {} // The proxy is already playing.
}
async function cachedPlayback(path, save=false) {
  if(!localCopies)return scopedURL(path);
  // Only already downloaded proxies block playback for a local lookup. First views stream normally.
  const scoped=scopedURL(path),cache=localCopies;
  const head=await api(path,{method:'HEAD',cache:'no-store'});
  if(head.status!==200)throw new Error('Proxy access unavailable.');
  const etag=head.headers.get('etag');
  const store=await caches.open(cache.name),saved=etag?await store.match(cache.key('proxy:'+scoped+':'+etag)):null;
  if(!saved){if(save)saveCopyInBackground(cache,scoped);return scoped;}
  return URL.createObjectURL(await saved.blob());
}
async function localCopiesPage() {
  const feedback=h('p',{role:'status'}),list=h('div');
  if(!localCopies){projectFrame('Local copies',h('p',{},'Local storage requires a signed-in account and a supported HTTPS browser.'));return;}
  const cache=localCopies;
  const limit=h('input',{type:'number',min:1,max:200,value:cache.limit/1024**3,'aria-label':'Local cache limit in GB'});
  const save=h('button',{onclick:async()=>{
    const value=Number(limit.value);if(!Number.isInteger(value)||value<1||value>200){feedback.textContent='Choose 1–200 GB.';return;}
    backgroundCopy?.abort();await cache.clear();cache.limit=value*1024**3;
    try{localStorage.setItem('sam.cacheGB.'+cache.account,String(value));}catch{}
    feedback.textContent='Limit saved; previous copies cleared.';
  }},'Save limit and clear copies');
  let controller=null;
  const cancel=h('button',{hidden:true,onclick:()=>controller?.abort()},'Stop download');
  const clear=h('button',{onclick:async()=>{controller?.abort();backgroundCopy?.abort();await cache.clear();feedback.textContent='Local copies cleared.';}},'Clear local copies');
  projectFrame('Local copies',h('p',{},'Metadata you browse is saved on this Mac. Video playback saves compact 720p review copies (H.264, up to 0.6 Mb/s, 64 kb/s stereo) once SAM HOST has made them. Download a project below to prepare its review copies in advance. Host access is checked before playback; this version still requires a connection. Edits are saved to SAM HOST.'),
    h('label',{},'Cache limit (GB)',limit),save,clear,cancel,feedback,list);
  try {
    feedback.textContent=bytes(await cache.usage())+' stored on this device.';
    const projects=await json('/v1/projects');
    for(const project of projects) {
      const button=h('button',{onclick:async()=>{
        if(controller)return;controller=new AbortController();cancel.hidden=false;
        list.querySelectorAll('button').forEach(b=>b.disabled=true);save.disabled=clear.disabled=true;
        let count=0,offset=0,tooLarge=0;
        const base='/v1/p/'+encodeURIComponent(project.id);
        const request=(path,options)=>api(path,options);
        try {
          await json(base+'/bins',{signal:controller.signal});
          while(true){
            const page=await json(base+'/assets?limit=500&offset='+offset,{signal:controller.signal});
            for(const asset of page.items){
              await json(base+'/assets/'+encodeURIComponent(asset.id),{signal:controller.signal});
              if(asset.proxy && asset.mediaKind==='Video'){
                const path=base+'/assets/'+encodeURIComponent(asset.id)+'/playback?input=proxy&profile=compact-v1';
                while(true){
                  const prepared=await request(path,{method:'POST',signal:controller.signal});
                  if(prepared.status===202){await new Promise((resolve,reject)=>{
                    const signal=controller.signal;
                    const abort=()=>{clearTimeout(timer);reject(new DOMException('Stopped','AbortError'));};
                    const timer=setTimeout(()=>{signal.removeEventListener('abort',abort);resolve();},2000);
                    if(signal.aborted)abort();else signal.addEventListener('abort',abort,{once:true});
                  });continue;}
                  if(!prepared.ok)throw new Error((await prepared.json().catch(()=>({}))).error || 'Could not prepare compact review.');
                  break;
                }
                const result=await cache.proxy(path,request,controller.signal);
                if(result)count++;else tooLarge++;
                feedback.textContent=project.name+': '+count+' compact reviews downloaded; '+bytes(await cache.usage())+' stored.';
              }
            }
            offset+=page.items.length;if(offset>=page.total || !page.items.length)break;
          }
          feedback.textContent='Download complete: '+count+' compact reviews processed. '+tooLarge+' exceeded the limit or lacked a validator. Oldest copies are evicted when the cache fills.';
        }catch(error){feedback.textContent=error.name==='AbortError'?'Download stopped. Completed copies remain.':error.message;}
        finally{controller=null;cancel.hidden=true;list.querySelectorAll('button').forEach(b=>b.disabled=false);save.disabled=clear.disabled=false;}
      }},'Download metadata and compact reviews');
      list.append(h('section',{class:'project-card'},h('h2',{},project.name),button));
    }
  }catch(error){feedback.textContent=error.message;}
}

"""#

    static let playbackSupportJS = #"""
// The studio checks the proxy before its first delivery.
async function ready(proxyId, status, active = () => status.isConnected) {
  for (let tries = 0; tries < 360 && active(); tries++) {
    let res;
    try { res = await api('/v1/proxies/' + proxyId, { method: 'HEAD' }); } catch (e) { status.textContent = 'Your session ended. Open your invite link again.'; return false; }
    if (!active()) return false;
    if (res.status === 200) return true;
    if (res.status === 202) { status.textContent = 'Preparing your copy… this takes a moment the first time.'; await sleep(5000); continue; }
    if (res.status === 428) { await askInitials(); continue; }
    status.textContent = res.status === 503 ? 'Could not prepare this copy. Try again in a minute.' : 'This proxy is not available (' + res.status + ').';
    return false;
  }
  status.textContent = 'Still preparing. Check back shortly.'; return false;
}

// ---- keys: space, J K L, frame step ----------------------------------------
const keys = { video: null, asset: null, rate: 1 };
document.addEventListener('keydown', e => {
  const v = keys.video, a = keys.asset;
  if (!v || !a || e.target.matches('input, textarea, select, button, summary') || e.metaKey || e.ctrlKey || e.altKey) return;
  const frame = a.frameRateDen / a.frameRateNum;
  if (e.key === ' ' || e.key === 'k') { e.preventDefault(); if (e.key === ' ') keys.toggle?.(); else v.pause(); keys.rate = 1; v.playbackRate = 1; }
  else if (e.key === 'l') { keys.rate = v.paused ? 1 : Math.min(keys.rate * 2, 8); v.playbackRate = keys.rate; if (v.paused) keys.toggle?.(); }
  else if (e.key === 'j') { keys.step?.(-10); }
  else if (e.key === 'ArrowRight') { e.preventDefault(); keys.step?.(e.shiftKey ? 10 : 1); }
  else if (e.key === 'ArrowLeft') { e.preventDefault(); keys.step?.(e.shiftKey ? -10 : -1); }
});
"""#
}
#endif
