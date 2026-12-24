#if os(macOS) || os(iOS)
extension WebApp {
    static let projectJS = #"""
const studioPage = new URLSearchParams(location.search);
const selectedProject = studioPage.get('project');
function scopedURL(url) {
  const sampleMedia=window.samSample?.mediaURL(url);
  if(sampleMedia)return sampleMedia;
  if (!selectedProject || !url.startsWith('/v1/') || url.startsWith('/v1/p/') || /^\/v1\/(projects|session|me|auth|account|downloads)(\/|\?|$)/.test(url)) return url;
  return '/v1/p/'+encodeURIComponent(selectedProject)+'/'+url.slice(4);
}
function projectLink(view, id) {
  const params = new URLSearchParams({view});
  if (id) params.set('project',id);
  return '/?'+params;
}
function workspaceLink(label, view, id, active, symbol) {
  return h('a',{class:'workspace-link'+(active?' is-current':''),href:projectLink(view,id),
    'aria-current':active?'page':null,'data-workspace-view':view},
    h('span',{class:'workspace-symbol','aria-hidden':'true'},symbol),h('span',{},label));
}
let workspaceProjectsRequest;
function workspaceProjects() {
  return workspaceProjectsRequest ??= json('/v1/projects');
}
function workspaceProjectTree(active) {
  const entries=h('div',{class:'workspace-project-list','aria-label':'Available projects'});
  const tree=h('details',{class:'workspace-projects',open:''},
    h('summary',{class:'workspace-link'},h('span',{class:'workspace-symbol','aria-hidden':'true'},'▦'),'Projects'),
    h('div',{class:'workspace-project-children'},
      workspaceLink('All Projects','projects',null,active==='projects','▤'),
      workspaceLink('New Project','new',null,active==='new','+'),entries));
  try {if(sessionStorage.getItem('sam.projectsExpanded')==='false')tree.open=false;} catch {}
  tree.addEventListener('toggle',()=>{
    try {sessionStorage.setItem('sam.projectsExpanded',String(tree.open));} catch {}
  });
  workspaceProjects().then(projects=>{
    entries.replaceChildren(...projects.map(project=>{
      const current=project.id===selectedProject;
      const name=current?(state.me?.projectName || project.name):project.name;
      return h('a',{class:'workspace-link workspace-project'+(current?' is-current':''),href:projectLink('clips',project.id),
        'aria-current':current?(active==='clips'?'page':'true'):null,'data-project':project.id,title:name},icon('folder'),h('span',{},name));
    }));
    // The folder tree hangs under the open project's name; draw it now that the name is on the page.
    if(typeof drawBins==='function' && Array.isArray(state.bins) && document.getElementById('side'))drawBins();
  }).catch(()=>entries.replaceChildren(h('p',{class:'dim'},'Could not load projects.')));
  return tree;
}
function workspaceSettings(canManageProject, active) {
  const settings=h('details',{class:'workspace-settings'},
    h('summary',{'aria-label':'Settings',title:'Settings'},h('span',{'aria-hidden':'true'},'⚙︎')),
    h('div',{class:'workspace-settings-items'},
      h('button',{type:'button',class:'workspace-link',onclick:()=>{
        settings.open=false;
        const nativeSettings=window.webkit?.messageHandlers?.samAppSettings;
        if(nativeSettings)nativeSettings.postMessage('open');
        else showWorkspaceAppSettings();
      }},'App Settings'),
      canManageProject ? h('a',{class:'workspace-link',href:projectLink('settings',selectedProject),
        'aria-current':active==='settings'?'page':null},'Project Settings') :
        h('button',{type:'button',class:'workspace-link',disabled:true,title:'Open a project you own'},'Project Settings')));
  settings.addEventListener('keydown',event=>{
    if(event.key==='Escape' && settings.open) {
      settings.open=false;
      settings.querySelector('summary').focus();
    }
  });
  return settings;
}
document.addEventListener('pointerdown',event=>{
  const settings=document.querySelector('.workspace-settings[open]');
  if(settings && !settings.contains(event.target))settings.open=false;
});
function showWorkspaceAppSettings() {
  const view=h('select',{onchange:event=>setClipLayout(event.target.value)},
    h('option',{value:'list'},'List'),h('option',{value:'thumbnails'},'Thumbnails'));
  view.value=clipLayout;
  const dialog=h('dialog',{class:'workspace-app-settings','aria-labelledby':'workspace-app-settings-title'},
    h('h2',{id:'workspace-app-settings-title'},'App Settings'),h('label',{},'Clip view',view),
    h('p',{class:'dim'},'This preference is saved on this device.'),
    state.me?.canManageProjects?h('p',{class:'dim'},'Open App Settings in S.A.M. Studio Host for host storage and account administration.'):null,
    h('form',{method:'dialog'},h('button',{class:'primary'},'Done')));
  dialog.addEventListener('close',()=>{
    dialog.remove();
    document.querySelector('.workspace-settings summary')?.focus();
  });
  document.body.append(dialog);
  dialog.showModal();
}
async function showResolvePanelConnection(trigger) {
  if (!selectedProject || document.getElementById('resolve-panel-connection')) return;
  const link = h('input',{type:'text',class:'resolve-panel-link',readonly:true,hidden:true,
    autocomplete:'off',spellcheck:'false','aria-label':'Resolve panel connection link'});
  const status = h('p',{role:'status'},'Creating a link for this project…');
  const copy = h('button',{type:'button',class:'primary',hidden:true,onclick:async()=>{
    try {
      await navigator.clipboard.writeText(link.value);
      status.textContent='Copied. Paste it into Connect to S.A.M. in Resolve.';
    } catch {
      link.focus();
      link.select();
      status.textContent='Press Command-C to copy the selected link.';
    }
  }},'Copy Link');
  const dialog = h('dialog',{id:'resolve-panel-connection',class:'workspace-app-settings',
    'aria-labelledby':'resolve-panel-connection-title'},
    h('h2',{id:'resolve-panel-connection-title'},'Connect Resolve Panel'),
    h('p',{},'In Resolve Studio, open Workspace → Workflow Integrations → StradaXR Ingest and choose Connect to S.A.M.'),
    h('p',{class:'dim'},'Use this private link for '+state.me.projectName+'. It uses your S.A.M. account and expires within eight hours.'),
    link,status,h('form',{method:'dialog'},copy,h('button',{},'Done')));
  dialog.addEventListener('close',()=>{
    link.value='';
    dialog.remove();
    trigger.focus();
  });
  document.body.append(dialog);
  dialog.showModal();
  try {
    const result = await json('/v1/p/'+encodeURIComponent(selectedProject)+'/resolve-panel',{method:'POST'});
    if (!dialog.open) return;
    link.value=result.link;
    link.hidden=false;
    copy.hidden=false;
    status.textContent='Copy the link and paste it into the Resolve panel.';
    copy.focus();
  } catch(error) {
    if (!dialog.open) return;
    if (error instanceof AuthError) {
      dialog.close();
      return signedOut('Your session ended. Sign in again.');
    }
    status.textContent=error.message;
  }
}
// ---- pane dividers -------------------------------------------------------
// Drag a divider to resize the sidebar or the clip inspector; the clip list takes the rest. Arrow keys
// move a focused divider and a double-click restores its usual width. Widths are kept on this device.
const paneLimits = {side:{min:170,max:560,name:'Sidebar width'}, detail:{min:300,max:4000,name:'Clip inspector width'}};
const listMinimum = 320;
const paneWidths = (() => {
  try {
    const saved=JSON.parse(localStorage.getItem('sam.paneWidths') || '{}');
    return Object.fromEntries(Object.entries(saved).filter(([pane,width])=>paneLimits[pane] && Number.isFinite(width)));
  } catch {return {};}
})();
function fitPanes() {
  const between=(low,value,high)=>Math.round(Math.max(low,Math.min(value,Math.max(low,high))));
  const stacked=innerWidth<=1100;
  const side=between(paneLimits.side.min,paneWidths.side ?? (stacked?180:224),
    Math.min(paneLimits.side.max,innerWidth-listMinimum-(stacked?0:paneLimits.detail.min)));
  const detail=between(paneLimits.detail.min,paneWidths.detail ?? Math.min(1080,Math.max(380,innerWidth*.42)),innerWidth-side-listMinimum);
  const fitted={side,detail};
  for(const [pane,width] of Object.entries(fitted)) {
    document.documentElement.style.setProperty('--'+pane+'-width',width+'px');
    document.querySelector('.pane-divider.'+pane)?.setAttribute('aria-valuenow',String(width));
  }
  return fitted;
}
function savePanes() {
  try {localStorage.setItem('sam.paneWidths',JSON.stringify(paneWidths));} catch {}
}
function paneDivider(pane) {
  const {min,max,name}=paneLimits[pane];
  const outward=pane==='side'?1:-1;
  const resize=width=>{paneWidths[pane]=width;paneWidths[pane]=fitPanes()[pane];};
  const divider=h('div',{class:'pane-divider '+pane,role:'separator',tabindex:'0','aria-orientation':'vertical',
    'aria-label':name,'aria-valuemin':min,'aria-valuemax':max,'aria-valuenow':fitPanes()[pane],title:'Drag to resize. Double-click to reset.',
    ondblclick:()=>{delete paneWidths[pane];fitPanes();savePanes();},
    onkeydown:event=>{
      const step={ArrowLeft:-16,ArrowRight:16}[event.key];
      if(!step)return;
      event.preventDefault(); event.stopPropagation();
      resize(fitPanes()[pane]+step*outward); savePanes();
    },
    onpointerdown:event=>{
      if(event.button!==0)return;
      event.preventDefault();
      divider.focus({preventScroll:true});
      divider.setPointerCapture(event.pointerId);
      const from=event.clientX, width=fitPanes()[pane];
      let moved=false;
      document.documentElement.classList.add('resizing-panes');
      const move=e=>{
        if(!moved && Math.abs(e.clientX-from)<2)return;
        moved=true; resize(width+(e.clientX-from)*outward);
      };
      const end=()=>{
        divider.removeEventListener('pointermove',move);
        divider.removeEventListener('lostpointercapture',end);
        document.documentElement.classList.remove('resizing-panes');
        if(moved)savePanes();
      };
      divider.addEventListener('pointermove',move);
      divider.addEventListener('lostpointercapture',end);
    }});
  return divider;
}
addEventListener('resize',()=>{fitPanes();});
function workspaceSidebar({active='clips', projectName=null, libraryNav=null}={}) {
  const me=state.me || {}, owner=!!me.canManageProjects;
  const canManageProject=!!(selectedProject && projectName && me.canManageCurrentProject);
  const studio=owner?h('nav',{'aria-label':'Studio',class:'workspace-global'},
    workspaceProjectTree(active),
    me.canApproveAccounts?workspaceLink('Manage Users','accounts',null,active==='accounts','♙'):null,
    me.accountID?workspaceLink('Local copies','local-copies',null,active==='local-copies','↓'):null,
    workspaceLink('Media Status','media-status',null,active==='media-status','◫'),
    !me.accountID?h('a',{class:'workspace-link',href:'/'},h('span',{class:'workspace-symbol','aria-hidden':'true'},'▤'),'Studio Library'):null,
    me.accountID && !navigator.userAgent.includes('SAMDesktop')?h('a',{class:'workspace-link',href:'/v1/downloads/desktop'},h('span',{class:'workspace-symbol','aria-hidden':'true'},'↓'),'Download Desktop App'):null):null;
  const context=projectName?h('section',{class:'workspace-context'},h('h2',{},projectName),
    h('nav',{'aria-label':'Project navigation'},
      workspaceLink('Clips','clips',selectedProject,active==='clips','▤'),
      canManageProject?workspaceLink('Ingest','ingest',selectedProject,active==='ingest','↓'):null,
      me.canPairResolvePanel && selectedProject ? h('button',{type:'button',class:'workspace-link resolve-panel-connect',
        onclick:event=>void showResolvePanelConnection(event.currentTarget)},
        h('span',{class:'workspace-symbol','aria-hidden':'true'},'↗'),'Connect Resolve Panel') : null,
      me.canNameFaces?workspaceLink('Face Detection','faces',selectedProject,active==='faces','◎'):null,
      !window.samSample?workspaceLink('Cast bins','cast',selectedProject,active==='cast','◉'):null)):null;
  return h('aside',{class:'sidebar workspace-sidebar'},
    h('div',{class:'workspace-brand-row'}, h('a',{class:'workspace-brand',href:owner?projectLink('projects'):'/'},'S.A.M.',h('span',{},'StradaXR')),
      workspaceSettings(canManageProject,active),
      h('button',{type:'button',class:'compact-menu','aria-expanded':'false','aria-controls':'workspace-nav workspace-account',onclick:e=>{
        const button=e.currentTarget;
        const open=button.closest('aside').classList.toggle('menu-open');
        button.setAttribute('aria-expanded',String(open)); button.textContent=open?'Close menu':'Menu';
      }},'Menu')),
    h('div',{class:'workspace-scroll',id:'workspace-nav',onclick:e=>{
      if(e.target.closest('[role="button"]'))e.currentTarget.closest('aside').querySelector('.compact-menu[aria-expanded="true"]')?.click();
    }},studio,context,libraryNav),
    h('div',{class:'account',id:'workspace-account'},h('span',{class:'avatar','aria-hidden':'true'},me.initials || (me.name || 'S').slice(0,1).toUpperCase()),
      h('span',{class:'who',title:me.name || ''},me.accountID?(me.name || 'My workspace'):owner?'Studio owner':(me.name || 'Editor')),
      !window.samSample?h('button',{class:'workspace-signout',onclick:signOut,title:'Sign out'},'Sign Out'):null),paneDivider('side'));
}
function updateWorkspaceNavigation(active) {
  document.querySelectorAll('.workspace-context [data-workspace-view]').forEach(link=>{
    const current=link.dataset.workspaceView===active;
    link.classList.toggle('is-current',current);
    if(current)link.setAttribute('aria-current','page');else link.removeAttribute('aria-current');
  });
}
function projectFrame(title, ...children) {
  const active=studioPage.get('view') || 'projects';
  const projectName=['settings','ingest'].includes(active)?state.me.projectName:null;
  const panel=h('main',{class:'project-content',id:'workspace-main'},
    h('div',{class:'project-heading'},h('div',{},
      h('p',{class:'workspace-eyebrow'},projectName?(active==='ingest'?'StradaXR Ingest':'Project Settings'):active==='new'?'Create a project':'Studio'),
      h('h1',{},title))),...children);
  app.replaceChildren(h('div',{class:'project-shell'},workspaceSidebar({active,projectName}),
    h('div',{class:'project-scroll'},panel)));
  return panel;
}
async function projectIngest() {
  const details=h('p',{role:'status'});
  const launch=h('a',{class:'workspace-primary',hidden:true},'Open StradaXR Ingest');
  const connect=h('button',{class:'workspace-primary',onclick:async()=>{
    connect.disabled=true;
    try {
      const result=await json('/v1/projects/'+encodeURIComponent(selectedProject)+'/ingest',{method:'POST'});
      const link=new URL('stradaxr-ingest://project');
      link.searchParams.set('host',location.origin);
      link.searchParams.set('id',selectedProject);
      link.hash=result.ticket;
      launch.href=link.href; launch.hidden=false; connect.hidden=true;
      details.textContent='Open the app on the Mac with your footage. This connection link is valid for two minutes.';
      setTimeout(()=>{launch.hidden=true;launch.removeAttribute('href');connect.hidden=false;connect.disabled=false;details.textContent='Connect again to open another session.'},120000);
    } catch(err) {details.textContent=err.message;connect.disabled=false}
  }},'Connect Ingest');
  projectFrame(state.me.projectName || 'Project',h('section',{class:'project-card'},
    h('h2',{},'Ingest footage'),h('p',{},'Add footage from this Mac, a card or an iPhone. Keep originals in place or make a verified library copy on XR or XRTERRA-NAS.'),
    connect,launch,details,state.me.accountID?h('a',{href:'/v1/downloads/desktop'},'Download S.A.M. with StradaXR Ingest'):null));
}
async function newProject() {
  const name=h('input',{required:true,maxlength:160,'aria-label':'Project name',autocomplete:'off'});
  const customer=h('input',{maxlength:160,'aria-label':'Customer',autocomplete:'organization'});
  const problem=h('p',{class:'bad',role:'alert'});
  const save=h('button',{type:'submit',class:'primary'},'Create Project');
  projectFrame('New Project',h('form',{class:'project-card',onsubmit:async e=>{
    e.preventDefault(); save.disabled=true;
    try {const p=await json('/v1/projects?'+queryString({name:name.value,customer:customer.value}),{method:'POST'});
      location.assign(projectLink('settings',p.id));}
    catch(err){problem.textContent=err.message;save.disabled=false;}
  }},h('label',{},'Project name',name),h('label',{},'Customer (optional)',customer),
    h('p',{class:'dim'},state.me.studioWideAccess?'All approved studio users will have editor access.':state.me.accountID?'Only you have access until you invite someone.':'Only the studio owner has access until you invite someone.'),h('div',{class:'row'},save,h('a',{class:'workspace-secondary',href:projectLink('projects')},'Cancel')),problem));
  name.focus();
}
async function projectDirectory() {
  const panel=projectFrame('Projects',h('p',{class:'project-description'},'Choose a project to review its clips, or create a new one.'));
  try {
    const items=await workspaceProjects();
    panel.append(items.length?h('div',{class:'project-directory'},items.map(p=>h('article',{class:'project-tile'},
      h('a',{class:'project-open',href:projectLink('clips',p.id)},h('span',{class:'project-tile-symbol','aria-hidden':'true'},'▤'),
        h('strong',{},p.name),h('span',{class:'dim'},p.customer || 'Studio project')),
      h('div',{class:'project-tile-actions'},h('a',{class:'workspace-secondary',href:projectLink('clips',p.id),'aria-label':'Open clips in '+p.name},'Open Clips')))))
      :h('section',{class:'project-card project-empty'},h('h2',{},'Your projects will appear here'),h('p',{},'Create a project, add a source folder, then open Clips to review the footage.'),h('a',{class:'workspace-primary',href:projectLink('new')},'Create Your First Project')));
  } catch(err){panel.append(h('p',{class:'bad'},err.message));}
}
async function mediaStatusPage() {
  const status=h('p',{class:'dim',role:'status'},'Checking source and proxy availability…');
  const report=h('div',{class:'media-status-report'});
  const panel=projectFrame('Media Status',
    h('p',{class:'project-description'},'Video sources across the projects you can access. An offline source can still have a playable proxy.'),
    status,report);
  const number=new Intl.NumberFormat();
  const display=value=>typeof value==='number'?number.format(value):'—';
  const counters=[['needsProxy','Needs proxy'],['proxyReady','Proxy ready'],['sourceOffline','Source offline'],['videos','Video sources']];
  let rendered='';
  function render(result) {
    const snapshot=JSON.stringify([result.totals,result.projects]);
    if(snapshot!==rendered) {
      rendered=snapshot;
      const cards=h('div',{class:'media-status-counters'},counters.map(([key,label])=>
        h('div',{class:'project-card media-status-count'},
          h('strong',{},display(result.totals?.[key])),h('span',{},label))));
      const columns=counters.map(([,label])=>h('th',{scope:'col'},label));
      const rows=result.projects.map(project=>h('tr',{},
        h('th',{scope:'row'},h('a',{href:projectLink('clips',project.id)},project.name),
          project.unavailable?h('small',{},'Check unavailable'):project.checking?h('small',{},'Checking…'):null),
        counters.map(([key])=>h('td',{},display(project.counts?.[key])))));
      report.replaceChildren(cards,h('p',{class:'dim'},'Needs proxy counts online originals without an available editorial proxy.'),
        rows.length?h('div',{class:'media-status-table'},h('table',{'aria-label':'Media by project'},
          h('thead',{},h('tr',{},h('th',{scope:'col'},'Project'),columns)),h('tbody',{},rows)))
          :h('p',{},'You have no projects to check.'));
    }
    const checked=result.checkedAt?new Date(result.checkedAt):null;
    const text=result.checking?'Checking source and proxy availability…'
      :checked && Number.isFinite(checked.getTime())?'Checked at '+checked.toLocaleTimeString([], {hour:'numeric',minute:'2-digit',second:'2-digit'})
      :'Waiting for the first storage check.';
    if(status.textContent!==text)status.textContent=text;
  }
  async function refresh() {
    if(!panel.isConnected)return;
    let interval=30_000;
    if(!document.hidden) {
      try {
        const result=await json('/v1/projects/media-status');
        if(panel.isConnected) render(result);
        if(result.checking)interval=3_000;
      } catch(error) {
        if(error instanceof AuthError) {signedOut();return;}
        status.textContent='Could not refresh media status. Retrying…';
      }
    }
    if(panel.isConnected)setTimeout(refresh,interval);
  }
  await refresh();
}
async function projectSettings() {
  const base='/v1/projects/'+encodeURIComponent(selectedProject);
  let data;
  try{data=await json(base);}catch(err){projectFrame('Project unavailable',h('p',{class:'bad'},err.message));return;}
  if(state.me.accountID)state.me.canManageCurrentProject=true;
  const notice=h('p',{role:'status'}), folders=h('div'), memberRows=h('div');
  let savedName=data.project.name;
  const projectName=h('input',{required:true,maxlength:160,value:savedName,'aria-label':'Project name',autocomplete:'off'});
  const rename=h('button',{type:'submit',disabled:true},'Rename project');
  const renameStatus=h('span',{role:'status'});
  const updateRename=()=>{rename.disabled=projectName.disabled || !projectName.value.trim() || projectName.value.trim()===savedName;};
  projectName.addEventListener('input',()=>{renameStatus.textContent='';updateRename();});
  const renameForm=h('form',{class:'project-card',onsubmit:async e=>{
    e.preventDefault();
    if(rename.disabled)return;
    projectName.disabled=true;updateRename();
    try {
      const result=await json(base+'/rename?'+queryString({previous:savedName,name:projectName.value}),{method:'POST'});
      savedName=result.name;projectName.value=savedName;state.me.projectName=savedName;
      document.querySelector('.project-heading h1').textContent=savedName;
      document.querySelector('.workspace-context h2').textContent=savedName;
      const link=document.querySelector('.workspace-project.is-current');
      if(link) {
        link.title=savedName;
        link.lastElementChild.textContent=savedName;
      }
      renameStatus.textContent='Project renamed.';
    }catch(err){renameStatus.textContent=err.message;}
    finally {projectName.disabled=false;updateRename();}
  }},h('label',{},'Project name',projectName),h('div',{class:'row'},rename,renameStatus));
  const count=h('span',{},clipCountText(data.clipCount)), previewProgress=h('p',{role:'status'}), previewFailures=h('div',{class:'preview-failures','aria-label':'Clips that need attention'});
  const footageStatus=h('p',{role:'status'}), footageList=h('div',{'aria-label':'New footage'});
  const dialogueProgress=h('p',{role:'status'});
  const previewPath=h('input',{placeholder:'/Volumes/…','aria-label':'Project managed proxy folder'}),storage=h('p'),backupNote=h('small');
  const paths=h('textarea',{rows:4,placeholder:'/Volumes/Media/Camera A\n/Volumes/Media/Camera B','aria-label':'Source folder paths on the studio host, one per line',spellcheck:'false'});
  const folderCount=h('span',{class:'source-count'}), folderNotice=h('div',{class:'source-notice',role:'status','aria-live':'polite'});
  const chooseFolders=h('button',{type:'button',onclick:e=>addSources(e.currentTarget)},'Choose Folders…');
  const addPaths=h('button',{type:'button',disabled:true,onclick:e=>addSources(e.currentTarget,paths.value)},'Add Paths');
  const mayAddPaths=data.canManageStorage!==false || data.sourceRoots?.length>0;
  chooseFolders.disabled=data.canManageStorage===false;
  paths.disabled=!mayAddPaths;
  paths.addEventListener('input',()=>{addPaths.disabled=!mayAddPaths || busy || !paths.value.trim();});
  const name=h('input',{required:!state.me.accountID,maxlength:120,placeholder:'Name','aria-label':'Invitee name'});
  const inviteEmail=h('input',{type:'email',required:!!state.me.accountID,placeholder:'Email address','aria-label':'Invitee email address'});
  const role=h('select',{'aria-label':'Project role'},h('option',{value:'viewer'},'Viewer'),h('option',{value:'editor'},'Editor'));
  const link=h('input',{readonly:true,hidden:true,'aria-label':'Private project invite'});
  let busy=false, timer;
  async function action(button,endpoint,values) {
    if(busy)return;busy=true;button.disabled=true;notice.textContent='';
    try {
      const result=await json(base+'/'+endpoint+'?'+queryString(values),{method:'POST'});
      if(result.link){link.value=result.link;link.hidden=false;link.focus();link.select();notice.textContent='Copy this private invitation and share it with '+name.value+'.';name.value='';}
      if(endpoint==='previews')notice.textContent=result.queued ? result.queued+' queued for Resolve.' : 'No additional clips to queue.';
      if(result.savedTo)notice.textContent='Metadata backup saved to '+result.savedTo;
      if(endpoint==='generate-proxies')notice.textContent=result.queued ? result.queued+(result.queued===1?' clip':' clips')+' queued for Resolve, smallest picture first.' : result.alreadyQueued ? result.alreadyQueued+' clips are already in the proxy queue.' : 'No clips need a new proxy.';
      if(endpoint==='sync-proxy-links')notice.textContent=result.written+' link records written · '+result.registered+' proxies registered from their records · '+result.current+' already current · '+result.skipped+' left alone (not verifiable).';
      if(endpoint==='cancel-proxies')notice.textContent=result.cancelled ? result.cancelled+(result.cancelled===1?' queued clip':' queued clips')+' cancelled. The clip rendering now will finish.' : 'No clips were waiting.';
      if(endpoint==='remove-folder')notice.textContent='Source folder removed. '+clipCountText(result.removedClips)+' removed from this project.';
      await refresh();
    }catch(err){notice.textContent=err.message;if(endpoint==='original-sharing')await refresh().catch(()=>{});}finally{button.disabled=false;busy=false;}
  }
  async function addSources(trigger, raw=null) {
    if(busy || !mayAddPaths)return;
    const requested=raw===null?null:[...new Set(raw.split(/\r?\n/).map(p=>p.trim()).filter(Boolean))];
    if(requested && !requested.length){folderNotice.textContent='Paste at least one folder path, one per line.';return;}
    busy=true;chooseFolders.disabled=true;addPaths.disabled=true;paths.disabled=true;
    const results=[];let cancelled=false;
    folderNotice.textContent=requested?'Adding source folders…':'Choose one or more folders on the host Mac…';
    try {
      if(requested) {
        for(let i=0;i<requested.length;i++) {
          const path=requested[i];
          folderNotice.textContent='Adding folder '+(i+1)+' of '+requested.length+'…';
          if(!path.startsWith('/')){results.push({path,status:'failed',message:'Use an absolute host path beginning with /'});continue;}
          try {const r=await json(base+'/folder?'+queryString({path}),{method:'POST'});results.push(...r.results);}
          catch(err){results.push({path,status:'failed',message:err.message});}
        }
      } else {
        const r=await json(base+'/folder',{method:'POST'});results.push(...r.results);cancelled=r.cancelled;
      }
      const added=results.filter(r=>r.status==='added'),existing=results.filter(r=>r.status==='existing'),failed=results.filter(r=>r.status==='failed');
      const summary=cancelled?'No folders selected. Existing sources are unchanged.':
        added.length+' added · '+existing.length+' already in this project · '+failed.length+' could not be added.';
      folderNotice.replaceChildren(h('p',{},summary),
        ...failed.map(r=>h('p',{class:'bad'},r.path+' — '+r.message)));
      if(requested)paths.value=failed.map(r=>r.path).join('\n');
      await refresh();
    } catch(err) {folderNotice.textContent='Could not finish adding folders: '+err.message+'. Existing sources are unchanged.';}
    finally {busy=false;chooseFolders.disabled=data.canManageStorage===false;paths.disabled=!mayAddPaths;addPaths.disabled=!mayAddPaths || !paths.value.trim();}
  }
  const button=(label,endpoint,values)=>h('button',{type:'button',onclick:e=>action(e.currentTarget,endpoint,values())},label);
  async function accountMemberAction(button,endpoint,values) {
    if(busy)return;busy=true;button.disabled=true;
    try{const result=await json('/v1/account/'+endpoint,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(values)});
      if(result.link){link.value=result.link;link.hidden=false;notice.textContent='Share this invitation with '+inviteEmail.value+'. They must sign in with that email.';}
      else notice.textContent='Project access revoked.';
      await refresh();
    }catch(err){notice.textContent=err.message;}finally{busy=false;button.disabled=false;}
  }
  const invite=h('button',{type:'submit'},'Create invite');
  const originals=h('input',{type:'checkbox',onchange:e=>action(e.currentTarget,'original-sharing',{enabled:e.currentTarget.checked?'1':'0'})});
  const seconds=n=>n==null?'—':n.toFixed(1)+' s';
  function draw(s){
    clearTimeout(timer);
    folderCount.textContent=s.sources.length+(s.sources.length===1?' source folder':' source folders');
    storage.textContent=s.proxyFolder;
    backupNote.textContent=s.project.previewBackupNote || '';
    originals.checked=!!s.project.shareOriginals;
    count.textContent=clipCountText(s.clipCount);
    folders.replaceChildren(...(s.sources.length ? s.sources.map(f=>h('div',{class:'project-source'},
      h('strong',{},f.path),h('span',{},f.status==='Scanning' ? (f.scanPhase==='posters'?'Generating thumbnails · '+f.pendingPosters+' remaining':f.scanPhase==='metadata'?'Reading clip metadata…':'Finding media in subfolders…') : f.status),
      h('button',{disabled:f.status==='Scanning' || f.status==='Removing',onclick:e=>action(e.currentTarget,'scan',{source:f.id})},'Scan'),
      h('button',{class:'source-remove',disabled:f.status==='Scanning','aria-label':'Remove source folder '+f.path,
        onclick:e=>{if(confirm('Remove this source folder from the project?\n\n'+f.path+'\n\nClips found only under this source will be removed from this project, including their bin, review and timeline references. Files on disk stay in place.'))action(e.currentTarget,'remove-folder',{source:f.id});}},'Remove'),
      f.status!=='Ready to scan'?h('small',{},f.discovered==null?'':f.discovered+(f.discovered===1?' media file found':' media files found')+(f.discoveredFolders==null?'':' across '+f.discoveredFolders+(f.discoveredFolders===1?' folder':' folders'))+(f.discoverySeconds==null?'':' in '+seconds(f.discoverySeconds))+' · ',f.listed+' catalogued · '+f.skipped+' skipped · First clip '+seconds(f.firstClip)+' · Elapsed '+seconds(f.elapsed)):null))
      :[h('p',{class:'dim'},'No source folders selected.')]));
    memberRows.replaceChildren(h('p',{},(state.me.accountID?state.me.name:'Studio owner')+' · Owner'),...s.members.map(m=>h('div',{class:'row'},m.name+' · '+m.role,
      h('button',{onclick:e=>state.me.accountID?accountMemberAction(e.currentTarget,'revoke-member',{project:selectedProject,member:m.id}):action(e.currentTarget,'revoke',{member:m.id})},'Revoke'))));
    const jobs=s.previews;
    previewProgress.textContent=jobs.queued+' queued · '+jobs.running+' rendering · '+jobs.ready+' completed'+
      (jobs.recovered?' · '+jobs.recovered+' recovered from complete copies':'')+' · '+jobs.failed+' need attention'+(jobs.detail?' · '+jobs.detail:'');
    previewFailures.replaceChildren(...(jobs.failures || []).map(f=>h('p',{class:'dim'},f.name+' · '+f.detail)));
    const footage=s.newFootage || {today:[],yesterday:[]};
    footageStatus.textContent=footage.watching ? 'Watching '+footage.watching+' every 15 minutes · '+footage.today.length+' new today · '+footage.yesterday.length+' new yesterday'+(footage.checked?' · last checked '+new Date(footage.checked).toLocaleString():' · first check runs a few minutes after S.A.M. opens') : 'Add source folders from one project folder on a shared volume to watch for new footage.';
    footageList.replaceChildren(...footage.today.map(f=>h('p',{class:'dim'},'Today · '+f.path)),...footage.yesterday.map(f=>h('p',{class:'dim'},'Yesterday · '+f.path)));
    const dialogue=s.transcription;
    if(dialogue) {
      const fields=[['queued','queued'],['running','transcribing'],['completed','searchable'],['partial','partially transcribed'],
        ['noDialogue','with no dialogue'],['waiting','waiting'],['failed','need attention']];
      dialogueProgress.textContent=fields.filter(([key])=>dialogue[key]>0)
        .map(([key,label])=>dialogue[key]+' '+label).concat(dialogue.detail || []).join(' · ') || 'Waiting for verified proxies with audio.';
    }
    if(jobs.queued || jobs.running || s.sources.some(f=>f.status==='Scanning' || f.status.startsWith('Waiting for source')))timer=setTimeout(()=>refresh().catch(err=>notice.textContent=err.message),1200);
    else if(dialogue?.queued || dialogue?.running || dialogue?.waiting)timer=setTimeout(()=>refresh().catch(err=>notice.textContent=err.message),6000);
  }
  async function refresh(){draw(await json(base));}
  const resolveLink=h('input',{readonly:true,hidden:true,'aria-label':'Resolve panel connection link'});
  const resolveNotice=h('p',{role:'status'});
  const connectResolve=h('button',{type:'button',onclick:async event=>{
    const control=event.currentTarget;
    control.disabled=true;
    try {
      const result=await json(base+'/resolve-panel',{method:'POST'});
      resolveLink.value=result.link;
      resolveLink.hidden=false;
      resolveLink.focus();
      resolveLink.select();
      resolveNotice.textContent='Paste this link in Connect to S.A.M. in the Resolve panel on this Mac. The link expires in eight hours.';
    } catch(error) {
      resolveNotice.textContent=error.message;
    } finally {
      control.disabled=false;
    }
  }},'Create Resolve Panel Link');
  const resolvePanel=!state.me.accountID && location.hostname==='localhost'
    ?h('section',{class:'project-card'},h('h2',{},'Connect Resolve Panel'),connectResolve,resolveLink,resolveNotice):null;
  projectFrame(data.project.name,h('p',{class:'dim'},data.project.customer),
    h('div',{class:'project-summary'},count,h('a',{class:'workspace-secondary',href:projectLink('clips',selectedProject)},'Open Clips')),
    renameForm,notice,resolvePanel,h('section',{class:'project-card'},h('div',{class:'source-heading'},h('h2',{},'Source folders'),folderCount),
      data.canManageStorage===false?h('div',{},mayAddPaths?'You can add folders from these libraries:':'Ask the S.A.M. administrator to assign your media folders.',(data.sourceRoots || []).map(path=>h('p',{},path))):null,
      folders,data.canManageStorage!==false?h('div',{class:'source-add-controls'},chooseFolders,h('small',{},'Command-click to choose several folders.')):null,
      h('details',{class:'source-paste',open:data.canManageStorage===false && mayAddPaths},h('summary',{},'Paste Multiple Paths'),
        h('label',{},'Host folder paths — one per line',paths),addPaths,
        h('small',{},'These paths are on the host Mac, not the computer running your browser.')),
      folderNotice,h('small',{},'Folders are added now; click Scan beside each source when ready. Scans include subfolders. Review results in Clips.')),
    h('section',{class:'project-card'},h('h2',{},'New footage'),
      h('div',{class:'row'},button('Check Now','check-new-footage',()=>({}))),footageStatus,
      h('details',{},h('summary',{},'New files, today and yesterday'),footageList),
      h('small',{},'New media is catalogued and its proxies are queued automatically once a file has been unchanged for 15 minutes.')),
    h('section',{class:'project-card'},h('h2',{},'Proxies'),
      h('div',{class:'row'},button('Generate Proxies','generate-proxies',()=>({all:'1'})),button('Cancel Queued','cancel-proxies',()=>({})),button('Record and Rebuild Proxy Links','sync-proxy-links',()=>({}))),
      previewProgress,h('details',{},h('summary',{},'Clips that need attention'),previewFailures),
      h('small',{},'Resolve queues eligible video clips that need a proxy. Select clips in the Clips view to queue a subset.')),
    data.transcription?h('section',{class:'project-card'},h('h2',{},'Searchable dialogue'),dialogueProgress,
      h('small',{},'S.A.M. transcribes audio from verified proxies on SAM HOST.')):null,
    h('section',{class:'project-card'},h('h2',{},'People with access'),memberRows,
      h('label',{},h('span',{},originals,' Allow members to play original files before proxies are ready')),
      h('small',{},'This sends full-resolution source bytes to invited browsers. Members can save those files.'),
      h('form',{class:'row',onsubmit:e=>{e.preventDefault(); if(state.me.accountID)accountMemberAction(invite,'invite',{project:selectedProject,email:inviteEmail.value,role:role.value});else action(invite,'invite',{name:name.value,role:role.value});}},state.me.accountID?inviteEmail:name,role,invite),link),
    h('section',{class:'project-card'},h('h2',{},'Studio storage'),
      h('div',{},h('strong',{},'Managed proxies'),storage),
      h('details',{},h('summary',{},'Change project proxy folder'),previewPath,button('Use this folder','preview-storage',()=>({path:previewPath.value}))),backupNote,
      h('div',{},h('strong',{},'Local working catalogue'),h('p',{},data.metadataFolder)),
      data.recovery ? h('div',{},h('strong',{},'NEXIS catalogue recovery'),h('p',{},data.recovery.directory),
        data.recovery.captured?h('p',{},'Last verified copy · '+new Date(data.recovery.captured).toLocaleString()):null,
        data.recovery.error?h('p',{role:'status'},data.recovery.error):null):null,
      button('Back Up Project Metadata…','backup',()=>({})),
      h('small',{},'Saved thumbnails stay with the project when a source disconnects. Verified proxies can play with the source offline.')));
  draw(data);
}
"""#
    static let projectCSS = """
    .window {grid-template-columns:var(--side-width,224px) minmax(0,1fr) var(--detail-width,clamp(380px,42vw,1080px))}
    .pane-divider {position:absolute;z-index:3;top:0;bottom:0;right:-6px;width:9px;cursor:col-resize;touch-action:none;outline:none}
    .pane-divider::before {content:'';position:absolute;top:0;bottom:0;left:2px;width:2px;background:transparent}
    .pane-divider::after {content:'';position:absolute;top:calc(50% - 18px);left:1px;width:4px;height:36px;border-radius:2px;background:var(--tertiary)}
    .pane-divider:hover::before,.pane-divider:focus-visible::before,.resizing-panes .pane-divider:focus::before {background:var(--accent)}
    .pane-divider:hover::after,.pane-divider:focus-visible::after,.resizing-panes .pane-divider:focus::after {background:var(--accent)}
    .resizing-panes,.resizing-panes * {cursor:col-resize!important;user-select:none;-webkit-user-select:none}
    .people-open .pane-divider.detail {display:none}
    .project-content [hidden] {display:none}
    .workspace-sidebar {position:relative;min-width:0;font-size:13px}
    .workspace-brand-row {display:flex;align-items:center;gap:6px;padding-right:12px}
    .workspace-brand {display:flex;align-items:baseline;gap:9px;padding:23px 20px 22px;text-decoration:none;color:var(--text);font-size:18px;font-weight:750;letter-spacing:.02em}
    .workspace-brand span {font-size:10px;font-weight:500;letter-spacing:.08em;text-transform:uppercase;color:var(--secondary)}
    .workspace-settings {position:relative;margin-left:auto}
    .workspace-settings summary {display:grid;place-items:center;width:32px;height:32px;font-size:19px;border-radius:7px;color:var(--text);cursor:pointer}
    .workspace-settings summary::-webkit-details-marker,.workspace-projects summary::-webkit-details-marker {display:none}
    .workspace-settings summary:hover,.workspace-settings[open] summary {background:var(--hover)}
    .workspace-settings-items {position:absolute;z-index:5;right:0;top:calc(100% + 4px);width:max-content;min-width:152px;padding:4px;border:1px solid var(--separator);border-radius:8px;background:var(--inspector);box-shadow:var(--shadow)}
    .workspace-settings-items button {height:auto;width:100%;border:0;box-shadow:none;background:transparent;text-align:left}
    .workspace-app-settings {width:min(400px,calc(100% - 32px));padding:20px;border:1px solid var(--separator);border-radius:12px;background:var(--inspector);color:var(--text);box-shadow:var(--shadow)}
    .workspace-app-settings::backdrop {background:var(--sheet-shade)}
    .workspace-app-settings h2 {margin-bottom:16px}
    .workspace-app-settings label {display:flex;align-items:center;justify-content:space-between;gap:12px}
    .workspace-app-settings p {margin-top:10px}
    .workspace-app-settings form {display:flex;justify-content:flex-end;margin-top:18px}
    .workspace-app-settings form button+button {margin-left:8px}
    .workspace-app-settings .resolve-panel-link {width:100%;margin-top:12px}
    .workspace-context .resolve-panel-connect {width:100%;border:0;box-shadow:none;background:transparent;text-align:left}
    .workspace-context .resolve-panel-connect:hover {background:var(--hover)}
    .workspace-scroll {flex:1;overflow:auto;padding:0 12px 16px}
    .workspace-sidebar nav {padding:0;overflow:visible;max-height:none}
    .workspace-global {display:grid;grid-template-columns:minmax(0,1fr);gap:5px;padding-bottom:18px!important;border-bottom:1px solid var(--separator)}
    .workspace-projects summary {cursor:pointer;list-style:none}
    .workspace-projects summary::after {content:'';margin-left:auto;width:6px;height:6px;border-right:1px solid currentColor;border-bottom:1px solid currentColor;transform:rotate(-45deg)}
    .workspace-projects[open] summary::after {transform:rotate(45deg)}
    .workspace-project-children {padding-left:16px}
    .workspace-project-list {max-height:min(220px,30dvh);overflow-y:auto;overscroll-behavior:contain}
    .workspace-project-list:has(#project-folders) {max-height:none;overflow:visible}
    .workspace-project-list .workspace-project {min-height:32px}
    .workspace-project span:last-child {overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .workspace-project .icon {color:var(--secondary)}
    .workspace-project-list p {margin:6px 11px}
    .workspace-link>span:last-child {min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .workspace-link {display:flex;align-items:center;gap:10px;min-height:36px;padding:0 11px;border-radius:7px;text-decoration:none;color:var(--text);font-weight:500}
    .workspace-symbol {display:inline-flex;flex:none;width:17px;justify-content:center;font-size:17px;color:var(--secondary)}
    .workspace-link:hover {background:var(--hover)}
    .workspace-link.is-current,.workspace-settings-items a[aria-current] {background:var(--sidebar-on);font-weight:650;color:var(--accent)}
    .workspace-link.is-current .workspace-symbol {color:var(--accent)}
    .workspace-context {padding-top:22px}
    .workspace-context h2 {font-size:12px;font-weight:650;color:var(--secondary);margin:0 11px 10px;overflow-wrap:anywhere}
    .workspace-context nav {display:grid;grid-template-columns:minmax(0,1fr);gap:4px}
    .workspace-sidebar #side {padding-top:16px}
    .workspace-sidebar .item {height:32px;width:100%;box-sizing:border-box}
    .workspace-signout {font-size:10px;padding:4px 7px;white-space:nowrap}
    .workspace-sidebar .account {padding:12px 10px;gap:7px;font-size:11px}
    .workspace-sidebar .account .avatar {width:23px;height:23px}
    .workspace-primary,.workspace-secondary {display:inline-flex;align-items:center;justify-content:center;gap:7px;min-height:34px;padding:0 13px;border-radius:7px;text-decoration:none;font-size:13px;font-weight:600;white-space:nowrap}
    .workspace-primary {background:var(--accent);color:var(--on-accent)}
    .workspace-secondary {background:var(--control);border:1px solid var(--separator);color:var(--text)}
    .workspace-text-link {color:var(--secondary);font-size:12px;text-decoration:none;padding:8px}
    .workspace-text-link:hover {color:var(--accent);text-decoration:underline}
    .workspace-sidebar :is(a,button,summary):focus-visible,.project-content a:focus-visible,.project-content button:focus-visible {outline:2px solid var(--accent);outline-offset:-2px}
    .project-shell {display:grid;grid-template-columns:var(--side-width,224px) minmax(0,1fr);height:100dvh;background:var(--window);color:var(--text)}
    .project-scroll {min-width:0;overflow:auto}
    .project-content {max-width:1000px;margin:0 auto;padding:32px 36px 60px}
    .project-heading {display:flex;align-items:center;justify-content:space-between;gap:20px;margin-bottom:10px}
    .workspace-eyebrow {font-size:11px;font-weight:650;color:var(--secondary);margin:0 0 6px;letter-spacing:.08em;text-transform:uppercase}
    .project-description {color:var(--secondary);margin:0 0 28px;font-size:14px;line-height:1.6}
    .project-directory {display:grid;grid-template-columns:repeat(auto-fit,minmax(min(280px,100%),1fr));gap:18px;margin-top:26px}
    .project-tile {border:1px solid var(--separator);border-radius:12px;background:var(--inspector);overflow:hidden}
    .project-open {display:flex;flex-direction:column;gap:10px;padding:24px;text-decoration:none;color:var(--text)}
    .project-open:hover {background:var(--hover)}
    .project-open strong {font-size:18px;line-height:1.35;overflow-wrap:anywhere}
    .project-open .dim {font-size:12px}
    .project-tile-symbol {font-size:25px;color:var(--accent);margin-bottom:8px}
    .project-tile-actions {display:flex;justify-content:space-between;align-items:center;padding:14px 22px;border-top:1px solid var(--separator)}
    .project-summary {display:flex;align-items:center;justify-content:space-between;gap:16px;color:var(--secondary);margin:16px 0 26px}
    .project-empty {margin-top:28px;padding:34px!important;justify-items:start}
    .media-status-report {margin-top:18px}
    .media-status-counters {display:grid;grid-template-columns:repeat(auto-fit,minmax(min(145px,100%),1fr));gap:12px}
    .media-status-count {display:grid;gap:6px;padding:16px}
    .media-status-count strong {font-size:28px;font-variant-numeric:tabular-nums;font-weight:650}
    .media-status-count span {color:var(--secondary)}
    .media-status-report>p {margin:14px 0}
    .media-status-table {overflow:auto;border:1px solid var(--separator);border-radius:10px}
    .media-status-table table {border-collapse:collapse;width:100%;background:var(--inspector)}
    .media-status-table th,.media-status-table td {padding:12px;text-align:right;white-space:nowrap}
    .media-status-table thead th {font-weight:550;color:var(--secondary)}
    .media-status-table tbody tr {border-top:1px solid var(--separator)}
    .media-status-table th:first-child {text-align:left}
    .media-status-table tbody th {font-weight:550}
    .media-status-table td {font-variant-numeric:tabular-nums}
    .media-status-table a {color:var(--accent);text-decoration:none}
    .media-status-table a:hover {text-decoration:underline}
    .media-status-table small {display:block;color:var(--secondary);margin-top:3px}
    .project-card a {color:var(--accent)}
    .project-card a.workspace-primary {color:var(--on-accent)}
    .project-card a.workspace-secondary {color:var(--text)}
    .project-content h1 {font-size:28px;margin:12px 0}
    .project-card {margin:16px 0;padding:18px;border:1px solid var(--separator);border-radius:10px;display:grid;gap:12px}
    .project-card h2 {font-size:18px;margin:0}
    .project-card label {display:grid;gap:5px}
    .project-card input,.project-card select {padding:6px;max-width:100%;min-width:0}
    .project-card p,.project-card small {margin:4px 0;overflow-wrap:anywhere}
    .project-card button {justify-self:start}
    .source-remove {color:var(--secondary);background:transparent;border:1px solid var(--separator)}
    .source-heading {display:flex;align-items:center;justify-content:space-between;gap:12px}
    .source-count {font-size:12px;color:var(--secondary);white-space:nowrap}
    .source-add-controls {display:flex;align-items:center;gap:14px;flex-wrap:wrap;padding-top:8px;border-top:1px solid var(--separator)}
    .source-add-controls small {flex:1;min-width:180px}
    .source-paste {border:1px solid var(--separator);border-radius:7px;padding:12px}
    .source-paste[open] {display:grid;gap:12px}
    .source-paste summary {font-weight:600}
    .source-paste label {margin-top:12px}
    .source-paste textarea {width:100%;box-sizing:border-box;resize:vertical;min-height:96px;padding:10px;border:1px solid var(--separator);border-radius:6px;background:var(--window);color:var(--text);font:12px/1.6 ui-monospace,monospace}
    .source-notice:empty {display:none}.source-notice {font-size:12px;line-height:1.6}
    .project-source {display:grid;grid-template-columns:minmax(0,1fr) auto auto auto;align-items:center;gap:8px;padding:8px 0}
    .project-source strong {overflow-wrap:anywhere}.project-source small {grid-column:1/-1}
    @media(max-width:760px) {
      .workspace-brand {padding:20px 14px;font-size:16px}.workspace-brand span {display:none}
      .project-content {padding:24px 18px}.project-heading {align-items:flex-start;flex-wrap:wrap}
    }
    .compact-menu,.compact-back,.compact-filters {display:none}
    .filter-choices {display:contents}
    @media (min-width:641px) and (max-width:1100px) {
      .window {grid-template-columns:var(--side-width,180px) minmax(0,1fr)}
      .pane-divider.detail {display:none}
      .window .workspace-brand span {display:none}
    }
    @media (max-width:640px), (max-height:500px) and (max-width:960px) and (pointer:coarse) {
      html,body {height:auto;font-size:16px}
      @supports (font: -apple-system-body) {
        html {font:-apple-system-body}
        body {font-size:1rem}
      }
      .pane-divider {display:none}
      .project-shell,.window {display:flex;flex-direction:column;height:100dvh;min-height:0;overflow:hidden}
      .workspace-sidebar {position:relative;z-index:3;width:auto;flex:none;max-height:65dvh;border:0;border-bottom:1px solid var(--separator)}
      .workspace-brand-row {display:flex;align-items:center;justify-content:space-between;padding:0 16px;gap:12px}
      .workspace-brand {font-size:17px;padding:12px 0;min-height:44px;align-items:center}
      .workspace-settings summary {width:44px;height:44px}
      .compact-menu,.compact-back,.compact-filters {display:inline-flex;align-items:center;justify-content:center;min-width:44px}
      .workspace-sidebar .workspace-scroll,.workspace-sidebar .account {display:none}
      .workspace-sidebar.menu-open .workspace-scroll {display:block;overflow:auto;padding:0 12px 8px}
      .workspace-sidebar.menu-open .account {display:flex}
      .workspace-global {display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));padding-bottom:8px!important}
      .workspace-projects {grid-column:1/-1}
      .workspace-context {padding-top:10px}.workspace-context nav {display:grid;grid-template-columns:1fr 1fr}
      .workspace-context h2 {margin-bottom:4px}
      .workspace-sidebar :is(.workspace-link,.item),.project-shell :is(.workspace-primary,.workspace-secondary,.workspace-text-link) {min-height:44px}
      .project-scroll,.window>.content {min-height:0;flex:1}
      .project-heading {align-items:center;gap:8px}
      .project-content {padding:12px 16px 30px}.project-directory {margin-top:16px}
      .window>.inspector,.window.clip-selected>.content,.window.clip-selected>.workspace-sidebar {display:none}
      .window.clip-selected>.inspector {display:block;flex:1;border:0;min-height:0;overflow-y:auto;padding-bottom:env(safe-area-inset-bottom)}
      .window .inspector.full-player {display:flex}
      .inspector {--viewer-top:44px}
      .compact-back {position:sticky;top:0;z-index:2;justify-content:flex-start;width:100%;padding:0 16px;background:var(--window);color:var(--accent);border-radius:0;box-shadow:0 1px var(--separator)}
      .full-player .compact-back,.keyboard-hint {display:none}
      body :is(button,input,select,textarea) {font-size:max(16px,1rem)}
      body :is(button,input,select),.review-toolbar :is(button,select),.review-choice select {min-height:44px}
      .toolbar {height:auto;flex-wrap:wrap;gap:8px;padding:8px 16px}
      .toolbar .titles {flex:1}.toolbar h1 {font-size:20px}.toolbar .sub {font-size:13px}
      .toolbar input[type=date] {max-width:51%;min-width:0}.search {flex:1 0 100%}
      .review-toolbar {padding:6px 16px;gap:8px}
      .filter-choices {display:none}
      .filters-open .filter-choices {display:grid;order:2;flex:1 0 100%;grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}
      .filter-choices select {width:100%}
      .clip-tiles {grid-template-columns:repeat(2,minmax(0,1fr));padding:12px;gap:10px}
      .clip-tile {min-width:0;padding-bottom:8px}.clip-tile strong {white-space:normal;overflow-wrap:anywhere}
      #main table {width:100%;table-layout:fixed}#main :is(th,td):not(:first-child) {display:none}
      #main td.name {width:100%;font-size:16px}
      .clip-review,.group {padding:14px 16px}
      .group h3,.head h2 {font-size:max(17px,1rem)}
      .head .dim,.review-read,.status,.tag-entry {font-size:14px}
      .review-choice {margin:12px 0;gap:5px}
      .review-choice>span {flex:1 0 100%;font-size:14px;font-weight:600}
      .review-choice button {flex:1;white-space:normal}
      .moment-tag {align-items:center}.moment-tag input {flex:1;min-width:90px}
      .moment-tag [role=status] {flex-basis:100%;font-size:14px}
      .account-signin {padding-top:24px!important}.account-form {gap:12px}
    }
    """
}
#endif
