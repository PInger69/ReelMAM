const {chromium}=require('playwright');
const fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict');
const dir=process.argv[2];
if (!dir) throw new Error('Pass the directory containing test.invite');
(async()=>{
 const link=fs.readFileSync(path.join(dir,'test.invite'),'utf8').trim();
 const base=new URL(link).origin;
 const browser=await chromium.launch({executablePath:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:false,args:['--window-position=-2400,0']});
 let page; const errors=[], requests=[];
 try {
  page=await browser.newPage({viewport:{width:1440,height:850}});
  page.on('pageerror',e=>errors.push(String(e)));
  page.on('response',r=>{if(r.status()>=400)requests.push([r.status(),new URL(r.url()).pathname]);});
  page.on('requestfailed',r=>requests.push([r.failure()?.errorText,new URL(r.url()).pathname]));
  const guest=await page.request.get(base+'/v1/visual-search?q=yellow%20hats');assert.equal(guest.status(),401);
  await page.goto(link);
  await page.getByRole('textbox',{name:'Initials'}).fill('QA');
  await page.getByRole('button',{name:'Lock In Initials'}).click();
  const search=page.getByRole('searchbox');
  await search.fill('yellow hats');
  const hit=page.locator('button.moment').first();await hit.waitFor({timeout:35000});
  const label=await hit.innerText();
  assert.match(label,/C0001.mov/);assert.match(label,/01:00:(06|08|10):00/);
  const startFrom = label => {
    const [hh,mm,ss,ff] = label.match(/\d{2}:\d{2}:\d{2}:\d{2}/)[0].split(':').map(Number);
    return (hh-1)*3600+mm*60+ss+ff/24;
  };
  const start = startFrom(label);
  await hit.click();
  await page.waitForFunction(()=>{const v=document.querySelector('video');return v && v.readyState>=2&&!v.seeking&&v.currentTime>=6&&v.currentTime<12},null,{timeout:30000});
  await page.waitForFunction(start=>{const v=document.querySelector('video');return v && !v.paused && v.currentTime>=start && v.currentTime<start+2},start);
  const at=await page.locator('video').evaluate(v=>v.currentTime);
  const waitForStop = async (begin, end) => {
    try { await page.getByRole('button',{name:'Replay match'}).waitFor({timeout:10000}); }
    catch (e) {
      const status = await page.locator('#detail').evaluate(d => {
        const v=d.querySelector('video'); return {buttons:[...d.querySelectorAll('button')].slice(0,3).map(b=>[b.textContent,b.disabled]),
          status:d.querySelector('.status')?.textContent, t:v?.currentTime, ready:v?.readyState, seeking:v?.seeking, paused:v?.paused, mediaError:v?.error?.code};
      });
      throw new Error('Preview at '+begin+' did not finish: '+JSON.stringify(status));
    }
    await page.waitForFunction(([begin,end])=>{const v=document.querySelector('video');return v.paused&&!v.seeking&&v.currentTime>=begin&&v.currentTime<=end+0.02},[begin,end]);
    return page.locator('video').evaluate(v=>v.currentTime);
  };
  const stoppedAt=await waitForStop(start+2-0.1,start+2);
  await page.getByRole('button',{name:'Replay match'}).click();
  await page.waitForFunction(start=>{const v=document.querySelector('video');return !v.paused&&v.currentTime>=start&&v.currentTime<start+0.8}, start);
  await waitForStop(start+2-0.1,start+2);
  assert.equal(await page.title(),'S.A.M. · StradaXR');
  await page.screenshot({path:path.join(dir,'sam-browser.png')});
  await page.getByRole('button',{name:'Open full clip'}).click();
  await page.waitForFunction(()=>{const v=document.querySelector('video');return v?.controls&&v.readyState>=2&&!v.seeking&&v.currentTime===0});
  const guitar = page.locator('details.tag-ranges').filter({hasText:'guitar · 2 moments'});
  await guitar.locator('summary').click();
  assert.equal(await guitar.getByRole('button').count(),2);
  await guitar.getByRole('button',{name:'01:00:11:00 – 01:00:13:00'}).click();
  await waitForStop(12.9,13);
  const filtered=await page.request.get(base+'/v1/visual-search?q=yellow%20hats&day=1970-01-01');
  assert.equal((await filtered.json()).moments.length,0);
  await search.fill('a tree');
  await page.waitForFunction(()=>document.querySelector('button.moment')?.textContent.match(/01:00:(12|14|16):00/));
  await page.locator('button.moment').first().click();await page.waitForFunction(()=>document.querySelector('video')?.currentTime>=12);
  await search.fill('yellow hats');await search.fill('a red car');
  await page.waitForFunction(()=>document.querySelector('button.moment')?.textContent.match(/01:00:0[024]:00/));
  if (process.env.SAM_TEST_FACE_MEDIA) {
    await search.fill('');
    const pane=page.locator('#faces');
    await page.getByRole('button',{name:'Find faces',exact:true}).click();
    const assets = (await (await page.request.get(base+'/v1/assets')).json()).items;
    const castAsset = assets.find(a=>a.fileName===path.basename(process.env.SAM_TEST_FACE_MEDIA));
    const faces = (await (await page.request.get(base+'/v1/assets/'+castAsset.id)).json()).cast;
    const person = faces.find(f=>f.seconds===4).personID;
    const card = pane.locator('[data-person="'+person+'"]');
    await card.getByRole('textbox',{name:'Name this face'}).waitFor({timeout:45000});
    await page.waitForFunction(()=>document.querySelector('.face-card img')?.naturalWidth>0);
    assert.equal(await card.locator('strong').innerText(),'Unknown');
    await card.getByRole('textbox').fill('Test Cast + A');
    await card.getByRole('textbox').press('Enter');
    await pane.getByRole('button',{name:'Named (1)'}).waitFor();
    fs.writeFileSync(path.join(dir,'test.invite.named'),'');
    if (process.env.SAM_TEST_UNKNOWN) {
      await page.waitForFunction(()=>document.querySelector('#faces header')?.textContent.includes('Unknown (2)'),null,{timeout:60000});
      await page.waitForFunction(()=>document.querySelector('.face-card img')?.naturalWidth>0);
      await page.screenshot({path:path.join(dir,'sam-unknown.png')});
      await page.screenshot({path:path.join(dir,'sam-people-detail.png'),clip:{x:200,y:52,width:720,height:350}});
    }
    await pane.getByRole('button',{name:'Named (1)'}).click();
    await pane.getByText('Test Cast + A',{exact:true}).waitFor();
    if (process.env.SAM_TEST_FACE_TAKE) {
      await pane.locator('.face-card').filter({hasText:'Test Cast + A'}).getByText('2 clips',{exact:true}).waitFor({timeout:30000});
    }
    await page.screenshot({path:path.join(dir,'sam-cast.png')});
    await search.fill('Test Cast + A');
    const named=page.locator('tr').filter({hasText:path.basename(process.env.SAM_TEST_FACE_MEDIA)}).filter({hasText:'Cast · 02:00:04:00'});
    if (process.env.SAM_TEST_FACE_TAKE) {
      const second=page.locator('tr').filter({hasText:path.basename(process.env.SAM_TEST_FACE_TAKE)}).filter({hasText:'Cast · 03:00:00:00'});
      // The new proxy can still be queued immediately after the other new person is published.
      for (let i=0; i<15 && await second.count()===0; i++) {
        await search.fill('Test Cast'); await page.waitForTimeout(400); await search.fill('Test Cast + A'); await page.waitForTimeout(600);
      }
      await second.waitFor({timeout:5000});
    }
    await named.click();
    await page.waitForFunction(()=>{const v=document.querySelector('video');return v&&!v.paused&&v.currentTime>=4&&v.currentTime<6});
    await waitForStop(5.9,6);
    assert.equal(await page.locator('.cast-entry').filter({hasText:'Test Cast + A'}).count(),1);
    if (process.env.SAM_TEST_UNKNOWN) {
      await page.getByRole('button',{name:'Find faces',exact:true}).click();
      const extra = pane.locator('.face-card').first();
      await extra.getByRole('textbox').fill('Second view');
      await extra.getByRole('textbox').press('Enter');
      await pane.getByRole('button',{name:'Named (2)'}).click();
      const rename = pane.locator('.face-card').filter({hasText:'Second view'});
      await rename.getByRole('textbox').fill('Test Cast + A');
      await rename.getByRole('textbox').press('Enter');
      await rename.getByRole('button',{name:'Same person',exact:true}).click();
      await pane.getByRole('button',{name:'Named (1)'}).waitFor();
      assert.equal(await pane.locator('.face-card strong').allTextContents().then(x=>x.join(',')),'Test Cast + A');
    }
  }
  if(process.env.SAM_TEST_UNKNOWN) {
    fs.writeFileSync(path.join(dir,'test.invite.cast-bin'),'');
    for(let i=0;i<100&&!fs.existsSync(path.join(dir,'test.invite.cast-ready'));i++)await page.waitForTimeout(100);
    assert(fs.existsSync(path.join(dir,'test.invite.cast-ready')));
    await page.getByRole('button',{name:'All Clips'}).click();
    await search.fill('Find me all clips with both Neil and MissingName'); await search.press('Enter');
    await page.getByText(/No named cast entry for MissingName/).waitFor();
    assert.equal(await page.locator('#cast-bin').getByRole('button',{name:'Save bin',exact:true}).isDisabled(),true);
    await page.getByRole('button',{name:'All Clips'}).click();
    await search.fill('Find me all clips with both Ghalia and Neil'); await search.press('Enter');
    const bin=page.locator('#cast-bin');
    await bin.locator('.cast-tile').filter({hasText:'C0001.mov'}).waitFor();
    assert.equal(await bin.locator('.cast-tile').count(),2);
    await page.waitForFunction(()=>Array.from(document.querySelectorAll('.cast-tile img')).some(im=>im.naturalWidth>0));
    await page.screenshot({path:path.join(dir,'cast-bin.png')});
    await bin.getByRole('button',{name:'Save bin',exact:true}).click();
    await bin.getByText('Saved in Bins.').waitFor();
    await bin.getByRole('button',{name:'Metadata',exact:true}).click();
    await bin.getByRole('textbox',{name:'Spoken word or phrase'}).fill('explosion');
    await page.waitForFunction(()=>document.querySelector('#cast-results tbody')?.rows.length===1);
    await bin.getByText('01:00:11:00',{exact:true}).waitFor();
    await page.screenshot({path:path.join(dir,'cast-dialogue.png')});
    await bin.getByRole('button',{name:'C0001.mov'}).click();
    await page.waitForFunction(()=>{const v=document.querySelector('video');return v?.readyState>=2&&v.currentTime>=11&&v.currentTime<13.1;});
    const line=page.locator('.dialogue-line').filter({hasText:'I heard the explosion.'});
    await line.getByRole('button',{name:'Label speaker'}).click();
    await line.getByRole('combobox').selectOption({label:'Neil'});
    await line.getByRole('button',{name:'Save speaker'}).click();
    await line.getByRole('button',{name:/Neil · I heard/}).waitFor();
    await bin.getByLabel('Transcript speaker').selectOption({label:'Ghalia'});
    try { await bin.getByText('No matching transcript lines with that speaker label.').waitFor({timeout:5500}); }
    catch(e) { throw new Error('Speaker refinement: '+JSON.stringify({results:await page.locator('#cast-results').innerText(),heading:await page.locator('#subtitle').innerText(),errors,selected:await bin.getByLabel('Transcript speaker').inputValue()})); }
    await bin.getByLabel('Transcript speaker').selectOption({label:'Neil'});
    await bin.getByRole('button',{name:'C0001.mov'}).waitFor();
    await page.reload();
    await page.getByRole('button',{name:/Ghalia \+ Neil/}).click();
    await page.locator('.cast-tile').filter({hasText:'C0002.mov'}).waitFor();
    assert.equal(await page.locator('.cast-tile').count(),2);
  }
  await page.getByRole('button',{name:'Sign Out'}).click();
  await page.getByText('You are signed out.').waitFor();
  const afterSignOut=await page.evaluate(async()=> (await fetch('/v1/visual-search?q=yellow%20hats',{credentials:'same-origin',cache:'no-store'})).status);
  assert.equal(afterSignOut,401,'signed-out browser');
  assert.deepEqual(errors,[]);
  console.log(JSON.stringify({browser:'Chrome on macOS',query:'yellow hats',filename:'C0001.mov',matchedSeconds:start,observedPlaying:at,stoppedAt,replayed:true,cast:!!process.env.SAM_TEST_FACE_MEDIA,castBinAndSpeaker:!!process.env.SAM_TEST_UNKNOWN,anonymous:401,signedOut:401,dayFilter:true,treeAndCar:true,errors}));
 }catch(e){
   const details=await page?.evaluate(()=>({title:document.querySelector('#title')?.textContent,
     results:document.querySelector('#cast-results')?.innerText, speaker:document.querySelector('[aria-label="Transcript speaker"]')?.value,
     video:document.querySelector('video') ? [document.querySelector('video').currentTime,document.querySelector('video').readyState,document.querySelector('video').paused] : null,
     messages:[...document.querySelectorAll('#detail .status,#detail .dialogue-line')].map(e=>e.textContent)})).catch(()=>null);
   throw new Error(String(e.stack || e)+' '+JSON.stringify({details,errors,requests:requests.slice(-15)}));
 }finally{await browser.close();fs.writeFileSync(path.join(dir,'test.invite.done'),'')}
})().catch(e=>{console.error(e.message.replace(/#sxr_[\w-]+/g,'#hidden'));process.exit(1)});
