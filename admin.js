const $=id=>document.getElementById(id);
let users=[],editingId=null,busy=false;
async function request(path,method='GET',data){
  const response=await fetch(path,{method,credentials:'same-origin',cache:'no-store',headers:method==='GET'?{}:{'Content-Type':'application/json'},body:data===undefined?undefined:JSON.stringify(data)});
  const result=await response.json();if(!response.ok)throw Error(result.error||'请求失败');return result;
}
function cell(value){const td=document.createElement('td');td.textContent=value;return td;}
function renderUsers(){
  const filtered=users.filter(user=>user.username.toLowerCase().includes($('user-search').value.toLowerCase()));
  $('user-count').textContent=`共 ${users.length} 位用户，当前显示 ${filtered.length} 位`;
  $('user-list').replaceChildren();
  for(const user of filtered){
    const row=document.createElement('tr');row.append(cell(user.username),cell(user.role==='admin'?'管理员':'普通用户'),cell(user.disabled?'已停用':'正常'),cell(new Date(user.createdAt).toLocaleString('zh-CN')));
    const actions=cell('');
    if(user.role==='admin')actions.textContent='管理员账号受保护';
    else{
      for(const [label,action] of [['编辑 / 重置密码',()=>openUser(user)],[user.disabled?'启用':'停用',()=>changeUser(user) ],['删除',()=>deleteUser(user)]]){
        const button=document.createElement('button');button.textContent=label;button.disabled=busy;button.onclick=action;actions.append(button);
      }
    }
    row.append(actions);$('user-list').append(row);
  }
}
async function load(){
  const result=await request('/api/admin/users');users=result.users;$('admin-content').hidden=false;renderUsers();
}
async function perform(action){
  if(busy)return;busy=true;const controls=[...document.querySelectorAll('button,input')].filter(x=>!x.disabled);controls.forEach(x=>x.disabled=true);
  try{await action();return true;}catch(error){$('admin-status').textContent=error.message;$('user-error').textContent=error.message;return false;}
  finally{busy=false;controls.forEach(x=>x.disabled=false);renderUsers();}
}
function openUser(user){editingId=user.id;$('user-name').value=user.username;$('user-password').value='';$('user-error').textContent='';$('user-editor').showModal();}
async function changeUser(user){
  if(!user.disabled&&!confirm(`停用 ${user.username}？该用户将立即退出登录。`))return;
  await perform(async()=>{await request('/api/admin/users/'+user.id,'PATCH',{disabled:!user.disabled});await load();$('admin-status').textContent='用户状态已更新';});
}
async function deleteUser(user){
  if(!confirm(`永久删除 ${user.username} 及其全部课程、记事和作业？此操作无法撤销。`))return;
  await perform(async()=>{await request('/api/admin/users/'+user.id,'DELETE',{});await load();$('admin-status').textContent='用户及其数据已删除';});
}
$('user-form').onsubmit=async event=>{
  event.preventDefault();const data={username:$('user-name').value};const password=$('user-password').value;if(password)data.password=password;
  await perform(async()=>{await request('/api/admin/users/'+editingId,'PATCH',data);await load();$('user-editor').close();$('user-password').value='';$('admin-status').textContent=password?'已保存，新密码生效，用户需重新登录':'账号已更新';});
};
$('user-close').onclick=()=>$('user-editor').close();$('user-search').oninput=renderUsers;
$('admin-refresh').onclick=()=>perform(async()=>{await load();$('admin-status').textContent='列表已刷新';});
$('admin-logout').onclick=()=>perform(async()=>{await request('/api/logout','POST',{});location.href='/';});
perform(async()=>{await load();$('admin-status').textContent='可编辑账号、重置密码、启用或停用用户、删除用户。';});
