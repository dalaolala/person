let serverState, serverRevision, saving=false;
async function api(path,method='GET',data){
  const response=await fetch(path,{method,credentials:'same-origin',cache:'no-store',headers:method==='GET'?{}:{'Content-Type':'application/json'},body:data===undefined?undefined:JSON.stringify(data)});
  const result=await response.json();if(!response.ok)throw Error(result.error||'服务器请求失败');return result;
}
async function persistServer(section,value){
  if(saving){toast('正在保存，请稍候再操作');return false;}
  saving=true;
  const controls=[...document.querySelectorAll('button,input,select,textarea')].filter(node=>!node.disabled);
  controls.forEach(node=>node.disabled=true);
  try{
    const next={...serverState,[section]:value};
    const result=await api('/api/state','PUT',{revision:serverRevision,data:next});
    serverState=next;serverRevision=result.revision;return true;
  }catch(error){toast(error.message);for(const id of ['error','note-error']){const node=document.getElementById(id);if(node)node.textContent=error.message;}return false;}
  finally{saving=false;controls.forEach(node=>node.disabled=false);}
}
const gate=document.createElement('section');gate.className='login-panel';
gate.innerHTML='<div class="auth-brand"><span class="auth-mark" aria-hidden="true">m.</span><span>momo</span></div><div class="auth-heading"><p class="auth-eyebrow">A LITTLE PLAN, A BETTER DAY</p><h1 id="auth-title">&#27426;&#36814;&#22238;&#26469;</h1><p id="auth-description">&#30331;&#24405;&#36134;&#21495;&#65292;&#32487;&#32493;&#23433;&#25490;&#20320;&#30340;&#26657;&#22253;&#29983;&#27963;&#12290;</p></div><form id="login-form" hidden><label>账号<input id="login-user" autocomplete="username" placeholder="&#35831;&#36755;&#20837;" autocapitalize="none" spellcheck="false" required></label><label>密码<input id="login-password" type="password" autocomplete="current-password" placeholder="&#35831;&#36755;&#20837;" required></label><button class="primary">登录</button></form><form id="register-form" hidden><label>注册账号<input id="register-user" autocomplete="username" pattern="[-_a-zA-Z0-9]{3,32}" minlength="3" maxlength="32" placeholder="3～32 位字母、数字、下划线或短横线" required></label><label>密码<input id="register-password" type="password" autocomplete="new-password" placeholder="&#33267;&#23569; 12 &#20301;&#23383;&#31526;" minlength="12" maxlength="128" required></label><label>确认密码<input id="register-confirm" type="password" autocomplete="new-password" placeholder="&#33267;&#23569; 12 &#20301;&#23383;&#31526;" minlength="12" maxlength="128" required></label><button class="primary">注册</button></form><button id="auth-switch" type="button" hidden>没有账号？注册</button><p id="connection-status" role="status">正在连接服务器…</p><button id="connection-retry" hidden>重新连接</button>';
document.body.append(gate);
const status=document.getElementById('connection-status');
let started=false;
function setupHomePanels(){
  const cards=[
    ['semester','学','学期设置','设置开学日期与教学周，课表按周计算',()=>document.getElementById('semester-form')?.closest('.notes-panel')],
    ['calendar','历','日历与日期','按月查看课程分布，快速跳转到某一天',()=>document.querySelector('.calendar-panel')],
    ['notes','记','小记卡片','随手记下提醒与小纸条，不再忘事',()=>document.getElementById('add-note')?.closest('.notes-panel')],
    ['tasks','作','作业与截止日期','作业清单与截止日期，完成后可勾选',()=>document.getElementById('task-add')?.closest('.notes-panel')]
  ].map(([key,glyph,title,hint,resolve])=>({key,glyph,title,hint,panel:resolve()}));
  const first=cards.find(item=>item.panel)?.panel;if(!first)return;
  const wrap=document.createElement('div');wrap.className='home-cards';first.before(wrap);
  const weekNav=document.querySelector('.week-navigation'),days=document.getElementById('days'),schedule=document.getElementById('schedule');
  if(weekNav&&days&&schedule)wrap.before(weekNav,days,schedule);
  for(const {key,glyph,title,hint,panel} of cards){
    if(!panel||panel.dataset.collapsible)continue;
    panel.dataset.collapsible=key;
    const ownHeading=panel.querySelector(':scope > h2');if(ownHeading)ownHeading.remove();
    const toggle=document.createElement('button');toggle.type='button';toggle.id='panel-toggle-'+key;toggle.className='panel-toggle';toggle.setAttribute('aria-expanded','false');
    const icon=document.createElement('span');icon.className='panel-toggle-icon';icon.setAttribute('aria-hidden','true');icon.textContent=glyph;
    const text=document.createElement('span');text.className='panel-toggle-text';
    const label=document.createElement('span');label.className='panel-toggle-title';label.textContent=title;
    const sub=document.createElement('span');sub.className='panel-toggle-hint';sub.textContent=hint;
    text.append(label,sub);
    const chevron=document.createElement('span');chevron.className='panel-toggle-chevron';chevron.setAttribute('aria-hidden','true');
    toggle.append(icon,text,chevron);
    const body=document.createElement('div');body.className='panel-body';
    while(panel.firstChild)body.append(panel.firstChild);
    panel.append(toggle,body);panel.classList.add('is-collapsed');
    toggle.onclick=()=>{const open=toggle.getAttribute('aria-expanded')==='true';toggle.setAttribute('aria-expanded',String(!open));panel.classList.toggle('is-collapsed',open)};
    panel.remove();wrap.append(panel);
  }
}
async function boot(){
  status.textContent='正在加载服务器数据…';document.getElementById('connection-retry').hidden=true;
  try{
    const {user}=await api('/api/me');
    const loaded=await api('/api/state');serverRevision=loaded.revision;serverState={courses:loaded.courses,notes:loaded.notes,student:loaded.student};
    for(const source of ['script.js','calendar.js','notes.js','student.js'])await new Promise((resolve,reject)=>{const script=document.createElement('script');script.src=source;script.onload=resolve;script.onerror=()=>reject(Error('页面加载失败，请刷新重试'));document.body.append(script)});
    started=true;gate.remove();document.querySelector('main').hidden=false;setupHomePanels();
    const tools=document.createElement('div');tools.className='server-tools';tools.innerHTML='<span></span><button id="import-legacy">导入原浏览器数据</button><button id="logout">退出登录</button>';
    document.querySelector('header').after(tools);
    tools.querySelector('span').textContent=user.username;
    if(user.role==='admin'){const link=document.createElement('a');link.href='/admin.html';link.textContent='管理后台';link.id='admin-link';tools.insertBefore(link,document.getElementById('logout'));}
    document.getElementById('logout').onclick=async()=>{try{await api('/api/logout','POST',{});location.reload()}catch(error){toast(error.message)}};
    document.getElementById('import-legacy').onclick=importLegacy;
  }catch(error){
    status.textContent=error.message;
    if(!started){document.getElementById('login-form').hidden=false;document.getElementById('auth-switch').hidden=false;}
    document.getElementById('connection-retry').hidden=false;
  }
}
document.getElementById('connection-retry').onclick=()=>location.reload();
document.getElementById('login-form').onsubmit=async event=>{
  event.preventDefault();const button=event.target.querySelector('button');button.disabled=true;
  try{await api('/api/login','POST',{username:document.getElementById('login-user').value,password:document.getElementById('login-password').value});location.reload()}catch(error){status.textContent=error.message}finally{button.disabled=false}
};
document.getElementById('auth-switch').onclick=()=>{
  const register=document.getElementById('register-form');register.hidden=!register.hidden;
  document.getElementById('login-form').hidden=!register.hidden;
  document.getElementById('auth-title').textContent=register.hidden?'\u6b22\u8fce\u56de\u6765':'\u521b\u5efa\u8d26\u53f7';
  document.getElementById('auth-switch').textContent=register.hidden?'没有账号？注册':'已有账号？登录';status.textContent='';
};
document.getElementById('register-form').onsubmit=async event=>{
  event.preventDefault();const password=document.getElementById('register-password').value;
  if(password!==document.getElementById('register-confirm').value){status.textContent='两次输入的密码不一致';return;}
  const button=event.target.querySelector('button');button.disabled=true;
  try{
    const username=document.getElementById('register-user').value;
    await api('/api/register','POST',{username,password});
    event.target.reset();event.target.hidden=true;document.getElementById('login-form').hidden=false;
    document.getElementById('login-user').value=username;document.getElementById('auth-switch').textContent='没有账号？注册';
    status.textContent='注册成功，请登录';
  }catch(error){status.textContent=error.message}finally{button.disabled=false}
};
async function importLegacy(){
  if(serverState.courses.length||serverState.notes.length||serverState.student.tasks.length||serverState.student.semester){toast('仅支持向空账号导入，避免覆盖已有服务器数据');return;}
  try{
    const data={courses:JSON.parse(localStorage.getItem('momo-editable-schedule-v1')||'[]'),notes:JSON.parse(localStorage.getItem('momo-calendar-notes-v1')||'[]'),student:JSON.parse(localStorage.getItem('momo-student-v1')||'{"semester":null,"tasks":[]}')};
    if(!data.courses.length&&!data.notes.length&&!data.student.tasks.length&&!data.student.semester){toast('当前浏览器没有可导入的旧数据');return;}
    if(!confirm('将原浏览器数据导入服务器？导入成功后可选择清除旧本地数据。'))return;
    const result=await api('/api/state','PUT',{revision:serverRevision,data});serverRevision=result.revision;serverState=data;
    if(confirm('服务器保存成功。是否清除这份浏览器旧数据？'))for(const key of ['momo-editable-schedule-v1','momo-calendar-notes-v1','momo-student-v1'])localStorage.removeItem(key);
    location.reload();
  }catch(error){toast(error.message)}
}
boot();