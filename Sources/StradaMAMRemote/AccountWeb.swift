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
    if (status.passwordSignIn || status.configured) return showAccountSignIn(message);
    heading=status.individualSignInRequired?'Sign-in is temporarily unavailable':'Individual sign-in is awaiting setup';
    detail='The SAM HOST administrator needs to finish email delivery setup before you can request a code.';
  } catch {
    if (!panel.isConnected) return;
    heading='Could not check sign-in';
    detail='Check your connection to SAM HOST and try again.';
  }
  const nativeSettings=window.webkit?.messageHandlers?.samAppSettings;
  panel.replaceChildren(...[h('h1',{},'S.A.M.'),h('h2',{},heading), h('p',{role:'status'},detail),
    message?h('p',{class:'dim'},message):null,
    nativeSettings?h('button',{type:'button',onclick:()=>nativeSettings.postMessage('open')},'Open Host Settings'):null,
    h('button',{type:'button',onclick:()=>openAccountAccess(message)},'Check Again')].filter(Boolean));
}
async function showAccountSignIn(message, signIn=true) {
  const availability=await json('/v1/auth/status');
  const manualRegistration=availability.manualRegistration===true, openRegistration=availability.openRegistration===true;
  let mode='login', challenge=null;
  const heading=h('h2',{},'Sign in to S.A.M.');
  const name=h('input',{type:'text',autocomplete:'name',maxlength:160,'aria-label':'Your name'});
  const email=h('input',{type:'email',autocomplete:'username',maxlength:254,'aria-label':'Email address',required:true});
  const password=h('input',{type:'password',autocomplete:'current-password','aria-label':'Password',required:true});
  const code=h('input',{type:'text',autocomplete:'one-time-code',maxlength:128,'aria-label':'Email verification code'});
  const nameLabel=h('label',{hidden:true},'Name',name);
  const passwordLabel=h('label',{},'Password',password);
  const codeLabel=h('label',{hidden:true},'Verification or administrator recovery code',code);
  const feedback=h('p',{role:'status','aria-live':'polite',class:'dim'},message || 'Use your studio account. Approved users have access to all studio projects.');
  const submit=h('button',{type:'submit',class:'primary'},'Sign In');
  const register=h('button',{type:'button',onclick:()=>setMode('register')},'Create an account');
  const adminReset=h('button',{type:'button',onclick:()=>setMode('admin-reset')},'Reset with administrator code');
  const reset=h('button',{type:'button',onclick:()=>setMode('reset')},'Forgot password?');
  const login=h('button',{type:'button',hidden:true,onclick:()=>setMode('login')},'Back to sign in');
  function setMode(value) {
    mode=value;challenge=null;code.value='';password.value='';
    nameLabel.hidden=mode!=='register';name.required=mode==='register';
    codeLabel.hidden=true;code.required=false;
    password.autocomplete=mode==='login'?'current-password':'new-password';
    password.minLength=mode==='login'?1:8; passwordLabel.hidden=false;
    heading.textContent=mode==='login'?'Sign in to S.A.M.':mode==='register'?'Create your S.A.M. account':'Reset your S.A.M. password';
    submit.textContent=mode==='admin-reset'?'Reset Password':mode==='login'?'Sign In':mode==='register' && manualRegistration?'Create Account':'Send Verification Code';
    adminReset.hidden=mode!=='login';
    if(mode==='admin-reset'){codeLabel.hidden=false;code.required=true;}
    register.hidden=mode!=='login';reset.hidden=mode!=='login' || !availability.configured;login.hidden=mode==='login';
    feedback.textContent=mode==='admin-reset'?'Enter the one-time code provided by your host administrator and a new password of at least 8 characters.':mode==='login'?'Approved users have access to all studio projects.':mode==='register' && openRegistration?'Enter your name, email and a password of at least 8 characters.':mode==='register' && manualRegistration?'Use at least 8 characters. An administrator must approve your account before you can sign in.':'Use at least 8 characters. Verify your email to '+(mode==='register'?'register; an administrator then approves your account.':'set a new password.');
  }
  const form=h('form',{class:'account-form',onsubmit:async e=>{
    e.preventDefault();submit.disabled=true;
    const post=(path,body)=>json(path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});
    try {
      if(mode==='admin-reset') {
        await post('/v1/auth/reset-password',{email:email.value,code:code.value.trim(),password:password.value});
      } else if(mode==='login') {
        await post('/v1/auth/login',{email:email.value,password:password.value});
      } else if(mode==='register' && manualRegistration) {
        const result=await post('/v1/auth/register',{name:name.value,email:email.value,password:password.value});
        if(!openRegistration || result.status==='pendingApproval'){setMode('login');feedback.textContent='Account created. An administrator must approve it before you can sign in.';return;}
      } else if(!challenge) {
        const result=await post('/v1/auth/request-code',{name:name.value,email:email.value});
        challenge=result.challenge;codeLabel.hidden=false;code.required=true;
        submit.textContent=mode==='register'?'Verify and Register':'Verify and Reset Password';
        feedback.textContent='Enter the six-digit code sent to your email. It expires in 10 minutes.';code.focus();return;
      } else {
        const result=await post('/v1/auth/verify-code',{challenge,code:code.value.trim(),name:mode==='register'?name.value:undefined,password:password.value});
        if(result.status==='pendingApproval') {
          setMode('login');feedback.textContent='Your email is verified and your account is awaiting administrator approval. Sign in after approval.';return;
        }
      }
      password.value='';
      if(pendingAccountInvite){state.me=await json('/v1/me');showAccountInvitation();}else location.assign(projectLink('projects'));
    } catch(err){feedback.textContent=err.message || 'Could not sign in. Please retry.';}
    finally{submit.disabled=false;}
  }},nameLabel,h('label',{},'Email',email),passwordLabel,codeLabel,submit,register,reset,adminReset,login);
  app.replaceChildren(h('main',{class:'signin account-signin'},h('h1',{},'S.A.M.'),heading,
    h('p',{class:'dim'},'One studio account for the installed app and browser.'),form,feedback,availability.configured?null:h('p',{class:'dim'},'For password recovery, contact your studio administrator.')));
  reset.hidden=!availability.configured;
}

async function accountApprovalPage() {
  const entries=h('div'),status=h('p',{role:'status'});
  const refresh=h('button',{type:'button',onclick:load},'Refresh Users');
  projectFrame('Manage Users',h('p',{class:'project-description'},
    state.me.studioWideAccess?'Approving an account grants editor access to all studio projects. Check the person’s identity before approval; claimed email addresses may be unverified.':'Approve verified accounts here. Manage project access in Project Settings.'),refresh,entries,status);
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
      return h('section',{class:'project-card'},h('h2',{},user.name),h('p',{},user.email+' · '+(user.approved?'Approved':'Awaiting approval')+(user.emailVerified?' · Email verified':' · Email not verified')),
        user.roots.map(path=>h('p',{},path)),h('label',{},'Folders this user may ingest from',paths),save,
        user.approved?h('button',{type:'button',onclick:async()=>{
          if(!confirm('Disable '+user.name+' and end their studio access?'))return;
          try{await json('/v1/account/disable',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({userID:user.id})});await loadEntries();status.textContent='Account disabled.';}catch(err){status.textContent=err.message;}
        }},'Disable account'):null);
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
