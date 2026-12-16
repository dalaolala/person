import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { once } from 'node:events';
import { DatabaseSync } from 'node:sqlite';
import { scryptSync } from 'node:crypto';

test('authenticated storage, conflict protection, restart and backup', async()=>{
  const directory=mkdtempSync(join(tmpdir(),'campus-test-'));
  let child;let base;
  const env={...process.env,DATA_DIR:directory,ADMIN_USER:'tester',ADMIN_PASSWORD:'test-password-12345',PORT:'0'};
  const legacy=new DatabaseSync(join(directory,'campus.sqlite'));
  legacy.exec('CREATE TABLE account (id INTEGER PRIMARY KEY, username TEXT,salt TEXT,hash TEXT); CREATE TABLE state(id INTEGER PRIMARY KEY,revision INTEGER,payload TEXT); CREATE TABLE sessions(token TEXT,expires INTEGER)');
  legacy.prepare('INSERT INTO account VALUES (1,?,?,?)').run('tester','test-salt',scryptSync(env.ADMIN_PASSWORD,'test-salt',64).toString('hex'));
  legacy.prepare('INSERT INTO state VALUES (1,0,?)').run(JSON.stringify({courses:[],notes:[{id:'legacy',date:'2026-12-10',title:'迁移笔记',content:'保留内容',color:'sage'}],student:{semester:null,tasks:[]}}));legacy.close();
  async function start(){child=spawn(process.execPath,['server.js'],{env,stdio:['ignore','pipe','pipe']});base=await new Promise((resolve,reject)=>{let out='';child.stdout.on('data',data=>{out+=data;const match=out.match(/http:\/\/127\.0\.0\.1:\d+/);if(match)resolve(match[0])});child.on('exit',code=>reject(Error(`server exited ${code}`)))});}
  async function stop(){const exited=once(child,'exit');child.kill();await exited;}
  const request=(path,method='GET',data,cookie)=>fetch(base+path,{method,headers:{...(method!=='GET'?{'Content-Type':'application/json'}:{}),...(cookie?{Cookie:cookie}:{})},body:data===undefined?undefined:JSON.stringify(data)});
  try{
    await start();
    assert.equal((await request('/api/state')).status,401);
    assert.equal((await request('/data/campus.sqlite')).status,404);
    assert.equal((await request('/api/login','POST',{username:'tester',password:'wrong'})).status,401);
    const login=await request('/api/login','POST',{username:'tester',password:env.ADMIN_PASSWORD});assert.equal(login.status,200);
    const cookie=login.headers.get('set-cookie').split(';')[0];assert.match(login.headers.get('set-cookie'),/HttpOnly/);
    const initial=await (await request('/api/state','GET',undefined,cookie)).json();assert.ok(initial.courses.length>0&&initial.courses.every(c=>c.id.startsWith('demo-')));assert.equal(initial.revision,1);
    assert.equal(initial.notes[0].title,'迁移笔记');
    assert.equal((await (await request('/api/me','GET',undefined,cookie)).json()).user.role,'admin');
    const data={courses:[{id:'course',name:'数学',day:0,start:'09:00',end:'10:00',place:'302',type:'课程',note:'',color:'sage',repeat:'weekly',fromWeek:1,toWeek:20,parity:'odd',excluded:['2026-09-07']}],notes:[{id:'note',date:'2026-09-07',title:'课堂笔记',content:'内容',color:'peach'}],student:{semester:{start:'2026-09-07',weeks:20},tasks:[{id:'task',title:'习题',course:'数学',due:'2026-09-08T23:59',detail:'',done:false}]}};
    assert.equal((await request('/api/state','PUT',{revision:initial.revision,data},cookie)).status,200);
    assert.equal((await request('/api/state','PUT',{revision:initial.revision,data},cookie)).status,409);
    assert.equal((await request('/api/state','PUT',{revision:initial.revision+1,data:{...data,notes:[{id:'bad'}]}},cookie)).status,400);
    const csrf=await fetch(base+'/api/logout',{method:'POST',headers:{Origin:'https://example.invalid','Content-Type':'application/json',Cookie:cookie},body:'{}'});assert.equal(csrf.status,403);
    await stop();await start();
    const stored=await (await request('/api/state','GET',undefined,cookie)).json();assert.equal(stored.revision,initial.revision+1);assert.deepEqual(stored.student,data.student);assert.deepEqual(stored.courses,data.courses);assert.deepEqual(stored.notes,data.notes);
    const credentials={username:'student1',password:'student-password-123',role:'admin'};
    assert.equal((await request('/api/register','POST',credentials)).status,201);
    assert.equal((await request('/api/register','POST',{...credentials,username:'STUDENT1'})).status,409);
    assert.equal((await request('/api/register','POST',{username:'bad',password:'short'})).status,400);
    const loginUser=async(username,password)=>{const response=await request('/api/login','POST',{username,password});assert.equal(response.status,200);return response.headers.get('set-cookie').split(';')[0];};
    let studentCookie=await loginUser(credentials.username,credentials.password);
    const me=await (await request('/api/me','GET',undefined,studentCookie)).json();assert.equal(me.user.role,'user');
    const studentId=me.user.id;
    assert.equal((await request('/api/admin/users','GET',undefined,studentCookie)).status,403);
    assert.equal((await request('/api/admin/users/1','DELETE',{},studentCookie)).status,403);
    const studentState=await (await request('/api/state','GET',undefined,studentCookie)).json();assert.deepEqual(studentState.notes,[]);assert.ok(studentState.courses.length>0);
    assert.equal((await request('/api/state','PUT',{revision:0,data},studentCookie)).status,200);
    assert.equal((await (await request('/api/state','GET',undefined,cookie)).json()).revision,initial.revision+1);
    const list=await (await request('/api/admin/users','GET',undefined,cookie)).json();assert.equal(list.users.length,2);assert.equal(list.users.some(u=>'hash' in u||'salt' in u),false);
    assert.equal((await request('/api/admin/users/1','DELETE',{},cookie)).status,403);
    assert.equal((await request('/api/admin/users/'+studentId,'PATCH',{role:'admin'},cookie)).status,400);
    assert.equal((await request('/api/admin/users/'+studentId,'PATCH',{disabled:true},cookie)).status,200);
    assert.equal((await request('/api/state','GET',undefined,studentCookie)).status,401);
    assert.equal((await request('/api/login','POST',credentials)).status,401);
    assert.equal((await request('/api/admin/users/'+studentId,'PATCH',{disabled:false,username:'renamed'},cookie)).status,200);
    studentCookie=await loginUser('renamed',credentials.password);
    assert.equal((await request('/api/admin/users/'+studentId,'PATCH',{password:'replacement-password-123'},cookie)).status,200);
    assert.equal((await request('/api/state','GET',undefined,studentCookie)).status,401);
    studentCookie=await loginUser('renamed','replacement-password-123');
    assert.equal((await request('/api/admin/users/'+studentId,'DELETE',{},cookie)).status,200);
    assert.equal((await request('/api/state','GET',undefined,studentCookie)).status,401);
    assert.equal((await (await request('/api/state','GET',undefined,cookie)).json()).courses[0].name,'数学');
    const backup=spawn(process.execPath,['backup.js'],{env:{...env,BACKUP_DIR:join(directory,'backups')},stdio:'pipe'});assert.equal((await once(backup,'exit'))[0],0);assert.equal(readdirSync(join(directory,'backups')).length,1);
    assert.equal((await request('/api/logout','POST',{},cookie)).status,200);assert.equal((await request('/api/state','GET',undefined,cookie)).status,401);
  }finally{if(child&&child.exitCode===null)await stop();rmSync(directory,{recursive:true,force:true});}
});
