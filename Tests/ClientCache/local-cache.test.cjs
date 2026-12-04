const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');const vm=require('node:vm');const path=require('node:path');
const source=fs.readFileSync(path.join(__dirname,'../../Sources/StradaMAMRemote/PlaybackSupportWeb.swift'),'utf8').split('static let localCopiesJS = #"""')[1].split('"""#')[0];
const context=vm.createContext({Response,Headers,TextEncoder,URL,console});
vm.runInContext(source+'\nglobalThis.CacheClass=SAMLocalCache;',context);
const SAMLocalCache=context.CacheClass;
class Storage {
 constructor(){this.stores=new Map();}
 async open(name){if(!this.stores.has(name))this.stores.set(name,new Map());const entries=this.stores.get(name);return {
   keys:async()=>[...entries.keys()],match:async key=>entries.get(key)?.clone(),delete:async key=>entries.delete(key),put:async(key,response)=>{const bytes=await response.arrayBuffer();entries.set(key,new Response(bytes,{headers:response.headers}));}
 };}
 async delete(name){return this.stores.delete(name);}
}
const reply=(text,etag='"v1"')=>new Response(text,{headers:{etag,'content-length':String(text.length)}});
test('account namespaces are isolated and cache evicts oldest bytes at the bound',async()=>{
 const storage=new Storage(),a=new SAMLocalCache(storage,'https://sam.test','a',8),b=new SAMLocalCache(storage,'https://sam.test','b',8);
 await a.put('one',reply('12345'),5);await a.put('two',reply('67890'),5);
 assert.equal(await a.usage(),5);assert.equal((await a.entries()).length,1);assert.equal(await b.usage(),0);
 assert.equal(await a.put('huge',reply('123456789'),9),false);
});
test('cached proxy revalidates access; changed ETag fetches new bytes',async()=>{
 const cache=new SAMLocalCache(new Storage(),'https://sam.test','a',100);let tag='"v1"',denied=false,gets=0;
 const request=async(_,opts)=>{if(denied)return new Response('',{status:403});if(opts.method==='HEAD')return reply('abc',tag);gets++;return reply('abc',tag);};
 assert.equal(await (await cache.proxy('/proxy',request)).text(),'abc');
 await cache.proxy('/proxy',request);assert.equal(gets,1);
 tag='"v2"';await cache.proxy('/proxy',request);assert.equal(gets,2);
 denied=true;await assert.rejects(cache.proxy('/proxy',request),/403/);
});
test('changed response identity and cleared in-flight downloads are not cached',async()=>{
 const cache=new SAMLocalCache(new Storage(),'https://sam.test','a',100);
 await assert.rejects(cache.proxy('/p',async(_,o)=>reply('abc',o.method==='HEAD'?'"v1"':'"v2"')),/changed/);
 let finish;const waiting=new Promise(r=>finish=r);
 const task=cache.proxy('/p',async(_,o)=>{if(o.method==='HEAD')return reply('abc');await waiting;return reply('abc');});
 await new Promise(r=>setImmediate(r));await cache.clear();finish();assert.equal(await task,null);assert.equal(await cache.usage(),0);
});
test('all Swift-embedded JavaScript parses, including account setup with optional controls',()=>{
 const file=fs.readFileSync(path.join(__dirname,'../../Sources/StradaMAMRemote/AccountWeb.swift'),'utf8');
 new vm.Script(file.split('#"""')[1].split('"""#')[0]);
 new vm.Script(source);
});

test('cache entries evicted between keys and match do not break usage',async()=>{
 const storage={open:async()=>({keys:async()=>['gone'],match:async()=>undefined})};
 const cache=new SAMLocalCache(storage,'https://sam.test','a',100);
 assert.equal(await cache.usage(),0);
});

test('an uncached proxy streams at once while its copy downloads in the background',async()=>{
 const storage=new Storage();let release;const waiting=new Promise(r=>release=r);
 const api=async(_,o)=>{if(o.method!=='HEAD')await waiting;return reply('abc');};
 const scope=vm.createContext({Response,Headers,TextEncoder,URL,AbortController,console,caches:storage,api,scopedURL:p=>p});
 vm.runInContext(source+'\nlocalCopies=new SAMLocalCache(caches,"https://sam.test","a",100);globalThis.play=cachedPlayback;globalThis.cache=localCopies;',scope);
 assert.equal(await scope.play('/proxy',true),'/proxy');
 assert.equal(await scope.cache.usage(),0);
 release();
 for(let i=0;i<50 && !(await scope.cache.usage());i++)await new Promise(r=>setImmediate(r));
 assert.equal(await scope.cache.usage(),3);
});
