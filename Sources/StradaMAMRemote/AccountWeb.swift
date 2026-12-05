#if os(macOS) || os(iOS)
extension WebApp {
    static let accountJS = #"""
let pendingAccountInvite=null;
async function openAccountAccess(message) {
  const panel=h('main',{class:'signin account-signin'},h('h1',{},'S.A.M.'),
    h('p',{role:'status'},'Checking sign-in availability…'));
  app.replaceChildren(panel);
  let heading, detail;
  try {
    const status=await json('/v1/auth/status',{cache:'no-store'});
    if (!panel.isConnected) return;
    if (status.configured) return showAccountSignIn(message);
    heading=status.individualSignInRequired?'Sign-in is temporarily unavailable':'Individual sign-in is awaiting setup';
    detail='The SAM HOST administrator needs to finish email delivery setup before you can request a code.';
  } catch {
    if (!panel.isConnected) return;
    heading='Could not check sign-in';
    detail='Check your connection to SAM HOST and try again.';
  }
  const nativeSettings=window.webkit?.messageHandlers?.samAppSettings;
  panel.replaceChildren(h('h1',{},'S.A.M.'),h('h2',{},heading), h('p',{role:'status'},detail),
    message?h('p',{class:'dim'},message):null,
    nativeSettings?h('button',{type:'button',onclick:()=>nativeSettings.postMessage('open')},'Open Host Settings'):null,
    h('button',{type:'button',onclick:()=>openAccountAccess(message)},'Check Again'));
}
async function showAccountSignIn(message, signIn=false) {
  let challenge=null, mode='register';
  const heading=h('h2',{},'Create your S.A.M. account');
  const name=h('input',{type:'text',autocomplete:'name',maxlength:160,'aria-label':'Your name',required:true});
  const email=h('input',{type:'email',autocomplete:'email',maxlength:254,'aria-label':'Email address',required:true});
  const code=h('input',{type:'text',inputmode:'numeric',autocomplete:'one-time-code',maxlength:6,pattern:'[0-9]{6}','aria-label':'Email verification code'});
  const feedback=h('p',{role:'status','aria-live':'polite',class:'dim'},message || 'Your workspace is private. Other projects appear only when their owner invites you.');
  const nameLabel=h('label',{},'Name',name), emailLabel=h('label',{},'Email',email);
  const submit=h('button',{type:'submit',class:'primary'},'Email Me a Code');
  const switchMode=h('button',{type:'button',onclick:()=>{
    mode=mode==='register'?'login':'register';nameLabel.hidden=mode==='login';name.required=mode==='register';
    heading.textContent=mode==='register'?'Create your S.A.M. account':'Sign in to S.A.M.';
    switchMode.textContent=mode==='register'?'Already registered? Sign in':'New here? Create an account';
  }},'Already registered? Sign in');
  const form=h('form',{class:'account-form',onsubmit:async e=>{
    e.preventDefault();submit.disabled=true;
    try {
      if(!challenge) {
        const result=await json('/v1/auth/request-code',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({name:name.value,email:email.value})});
        challenge=result.challenge;nameLabel.hidden=mode==='register';name.required=false;emailLabel.hidden=true;switchMode.hidden=true;
        form.insertBefore(h('label',{},'Six-digit email code',code),submit);
        code.required=true;submit.textContent='Verify and Sign In';feedback.textContent='A code was sent to '+email.value+'. It expires in 10 minutes.';code.focus();
        const resend=h('button',{type:'button',onclick:async()=>{
          resend.disabled=true;
          try{const result=await json('/v1/auth/request-code',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({name:name.value,email:email.value})});challenge=result.challenge;code.value='';feedback.textContent='A new code was sent. The previous code no longer works.';}
          catch(err){feedback.textContent=err.message;}finally{resend.disabled=false;}
        }},'Request Another Code');form.append(resend);
      } else {
        const verified=await json('/v1/auth/verify-code',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({challenge,code:code.value.trim(),name:name.value || undefined})});
        if(verified.status==='pendingApproval') {
          app.replaceChildren(h('main',{class:'signin'},h('h1',{},'Awaiting admin approval'),
            h('p',{},'Your email is verified. Once the S.A.M. administrator approves your account, sign in with a fresh email code.'),
            h('button',{type:'button',onclick:()=>showAccountSignIn('',true)},'Back to sign in')));
          return;
        }
        if(pendingAccountInvite){state.me=await json('/v1/me');showAccountInvitation();}else location.assign(projectLink('projects'));
      }
    }catch(err){feedback.textContent=err.message;}
    finally{submit.disabled=false;}
  }},nameLabel,emailLabel,submit,switchMode);
  app.replaceChildren(h('main',{class:'signin account-signin'},h('h1',{},'S.A.M.'),heading,
    h('p',{class:'dim'},'One account for the browser and installed app. No password required.'),form,feedback,
    h('p',{class:'dim'},'Desktop downloads open after email verification and admin approval.')));
  if(signIn)switchMode.click();
}
async function accountApprovalPage() {
  const entries=h('div'),status=h('p',{role:'status'});
  const refresh=h('button',{type:'button',onclick:load},'Refresh Users');
  projectFrame('Manage Users',h('p',{class:'project-description'},
    'Approve verified accounts here. To grant or revoke access to a project, open its Project Settings.'),refresh,entries,status);
  async function loadEntries() {
    const users=await json('/v1/account/approvals');
    users.sort((a,b)=>Number(a.approved)-Number(b.approved) || a.name.localeCompare(b.name));
    entries.replaceChildren(...users.map(user=>{
      const label=user.approved?'Add source folders':'Approve account';
      const paths=h('textarea',{rows:2,'aria-label':'Source folders for '+user.name,placeholder:'One mounted media folder per line'});
      const save=h('button',{type:'button',onclick:async()=>{
        const roots=paths.value.split(/\r?\n/).map(s=>s.trim()).filter(Boolean);
        save.disabled=true;
        try {
          await json('/v1/account/approvals',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({userID:user.id,roots})});
          await loadEntries();status.textContent=user.approved?'Source folders added.':'Account approved.';
        } catch(err){status.textContent=err.message;save.disabled=false;}
      }},label);
      if(user.approved){save.disabled=true;paths.oninput=()=>save.disabled=!paths.value.trim();}
      return h('section',{class:'project-card'},h('h2',{},user.name),h('p',{},user.email+' · '+(user.approved?'Approved':'Awaiting approval')),
        user.roots.map(path=>h('p',{},path)),h('label',{},'Folders this user may ingest from',paths),save);
    }));
    if(!users.length)entries.append(h('p',{},'No registered users to review.'));
  }
  async function load() {
    refresh.disabled=true;
    try { await loadEntries(); status.textContent=''; }
    catch(err) { status.textContent=err.message; }
    finally { refresh.disabled=false; }
  }
  await load();
}
function showAccountInvitation() {
  const feedback=h('p',{role:'status'});
  const accept=h('button',{class:'primary',onclick:async()=>{
    accept.disabled=true;
    try{const result=await json('/v1/account/accept-invite',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({token:pendingAccountInvite})});location.assign(projectLink('clips',result.project));}
    catch(err){feedback.textContent=err.message;accept.disabled=false;}
  }},'Accept Project Invitation');
  app.replaceChildren(h('main',{class:'signin'},h('h1',{},'Project invitation'),
    h('p',{},'Signed in as '+state.me.name+'. Only the invited, verified email can accept this invitation.'),accept,
    h('a',{href:projectLink('projects')},'Back to My Projects'),feedback));
}

"""#
}
#endif
