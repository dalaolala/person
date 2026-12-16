import http from 'node:http';
import { DatabaseSync } from 'node:sqlite';
import { randomBytes, scryptSync, timingSafeEqual, createHash } from 'node:crypto';
import { mkdirSync, readFileSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = dirname(fileURLToPath(import.meta.url));
const dataDir = resolve(process.env.DATA_DIR || resolve(root, 'data'));
mkdirSync(dataDir, { recursive: true });
const db = new DatabaseSync(resolve(dataDir, 'campus.sqlite'));
db.exec(`PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;
  CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, username TEXT NOT NULL COLLATE NOCASE UNIQUE, salt TEXT NOT NULL, hash TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'user', disabled INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS user_states (user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE, revision INTEGER NOT NULL, payload TEXT NOT NULL);
  CREATE TABLE IF NOT EXISTS user_sessions (token TEXT PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE, expires INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS demo_seeded (user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE);`);
const emptyState=()=>({courses:[],notes:[],student:{semester:null,tasks:[]}});
const demoCourses=()=>[
  {id:'demo-mon-marxism',name:'马克思主义基本原理',day:0,start:'08:00',end:'09:40',place:'教学楼 A302',type:'课程',note:'导论：马克思主义的创立与发展',color:'sage',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-mon-philosophy',name:'马克思主义哲学',day:0,start:'10:00',end:'11:40',place:'教学楼 A305',type:'课程',note:'唯物论与辩证法专题',color:'lavender',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-tue-history',name:'中国近现代史纲要',day:1,start:'08:00',end:'09:40',place:'教学楼 B201',type:'课程',note:'复习思考题：近代中国的出路',color:'peach',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-tue-sinicization',name:'毛中特理论体系概论',day:1,start:'14:00',end:'15:40',place:'教学楼 B203',type:'课程',note:'课堂讨论：理论创新与实践',color:'sage',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-wed-economy',name:'马克思主义政治经济学',day:2,start:'08:00',end:'09:40',place:'教学楼 A108',type:'课程',note:'商品与价值规律',color:'sage',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-wed-reading',name:'经典著作研读会',day:2,start:'16:00',end:'17:30',place:'图书馆 研讨室 2',type:'组会',note:'本周研读《共产党宣言》',color:'lavender',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-thu-edu',name:'思想政治教育学原理',day:3,start:'10:00',end:'11:40',place:'教学楼 C302',type:'课程',note:'准备课程论文提纲',color:'peach',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-fri-socialism',name:'科学社会主义概论',day:4,start:'10:00',end:'11:40',place:'教学楼 A210',type:'课程',note:'',color:'lavender',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'},
  {id:'demo-wed-study',name:'自习时间',day:2,start:'19:00',end:'21:00',place:'图书馆 3 层',type:'自习',note:'整理原著读书笔记',color:'sage',repeat:'weekly',date:null,fromWeek:1,toWeek:16,parity:'all'}
];

function passwordRecord(password){const salt=randomBytes(16).toString('hex');return {salt,hash:scryptSync(password,salt,64).toString('hex')};}
function transaction(action){db.exec('BEGIN IMMEDIATE');try{const result=action();db.exec('COMMIT');return result;}catch(error){db.exec('ROLLBACK');throw error;}}
// Migrate the former personal account and its data exactly once, atomically.
transaction(()=>{
  const legacy=db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='account'").get();
  if(legacy){
    const account=db.prepare('SELECT * FROM account WHERE id=1').get();
    if(account){
      const old=db.prepare('SELECT * FROM state WHERE id=1').get();
      const result=db.prepare("INSERT INTO users(username,salt,hash,role,created_at) VALUES (?,?,?,'admin',?)").run(account.username,account.salt,account.hash,Date.now());
      db.prepare('INSERT INTO user_states VALUES (?,?,?)').run(result.lastInsertRowid,old?.revision||0,old?.payload||JSON.stringify(emptyState()));
    }
    db.exec('DROP TABLE IF EXISTS sessions; DROP TABLE IF EXISTS state; DROP TABLE account;');
  }
  if(!db.prepare('SELECT id FROM users LIMIT 1').get()){
    const username=process.env.ADMIN_USER||'admin';
    const password=process.env.ADMIN_PASSWORD||randomBytes(18).toString('base64url');
    if(password.length<12||password.length>128)throw Error('ADMIN_PASSWORD 需要 12～128 个字符');
    const {salt,hash}=passwordRecord(password);
    const result=db.prepare("INSERT INTO users(username,salt,hash,role,created_at) VALUES (?,?,?,'admin',?)").run(username,salt,hash,Date.now());
    db.prepare('INSERT INTO user_states VALUES (?,0,?)').run(result.lastInsertRowid,JSON.stringify({...emptyState(),courses:demoCourses()}));
    db.prepare('INSERT INTO demo_seeded VALUES (?)').run(result.lastInsertRowid);
    if(!process.env.ADMIN_PASSWORD)console.log(`首次登录账号：${username}\n首次登录密码：${password}\n请妥善保存，后续启动不会再次显示。`);
  }
  // 升级已有账号：从未记录过默认课表的空课表账号补一份初始安排，之后删空也不会重复生成。
  for(const user of db.prepare('SELECT u.id FROM users u LEFT JOIN demo_seeded d ON d.user_id=u.id WHERE d.user_id IS NULL').all()){
    const row=db.prepare('SELECT payload FROM user_states WHERE user_id=?').get(user.id);
    const state=row?JSON.parse(row.payload):emptyState();
    if(!state.courses?.length){
      state.courses=demoCourses();
      if(row)db.prepare('UPDATE user_states SET payload=?,revision=revision+1 WHERE user_id=?').run(JSON.stringify(state),user.id);
      else db.prepare('INSERT INTO user_states VALUES (?,0,?)').run(user.id,JSON.stringify(state));
    }
    db.prepare('INSERT OR IGNORE INTO demo_seeded VALUES (?)').run(user.id);
  }
});
const publicUser=user=>({id:user.id,username:user.username,role:user.role,disabled:!!user.disabled,createdAt:user.created_at});
function credentialsError(input){
  if(typeof input?.username!=='string'||!/^[-_a-zA-Z0-9]{3,32}$/.test(input.username))return '账号需为 3～32 位字母、数字、下划线或短横线';
  if(typeof input.password!=='string'||input.password.length<12||input.password.length>128)return '密码需为 12～128 个字符';
}
const assets = new Set(['index.html','style.css','client.js','script.js','calendar.js','notes.js','student.js','admin.html','admin.js']);
const hashToken = token => createHash('sha256').update(token).digest('hex');
const failures = new Map();
function validState(s) {
  const str = (v,n) => typeof v === 'string' && v.length <= n;
  const date = v => str(v,10) && /^\d{4}-\d{2}-\d{2}$/.test(v) && !isNaN(Date.parse(v)) && new Date(v).toISOString().slice(0,10) === v;
  const time = v => typeof v === 'string' && /^([01]\d|2[0-3]):[0-5]\d$/.test(v);
  const list = (v,fn) => Array.isArray(v) && v.length <= 10000 && new Set(v.map(x=>x?.id)).size === v.length && v.every(x=>x && str(x.id,120) && x.id && fn(x));
  if (!s || !s.student) return false;
  const semester = s.student.semester;
  return (semester === null || semester && date(semester.start) && Number.isInteger(semester.weeks) && semester.weeks >= 1 && semester.weeks <= 60)
    && list(s.courses,c=>str(c.name,40)&&c.name.trim()&&Number.isInteger(c.day)&&c.day>=0&&c.day<=6&&time(c.start)&&time(c.end)&&c.start<c.end&&str(c.place,60)&&str(c.type,30)&&str(c.note,200)&&['sage','peach','lavender'].includes(c.color)&&(!c.repeat||['weekly','once'].includes(c.repeat))&&(c.repeat!=='once'||date(c.date))&&(!c.parity||['all','odd','even'].includes(c.parity))&&(c.fromWeek===undefined||Number.isInteger(c.fromWeek)&&c.fromWeek>=1&&c.fromWeek<=60)&&(c.toWeek===undefined||Number.isInteger(c.toWeek)&&c.toWeek>=(c.fromWeek||1)&&c.toWeek<=60)&&(!c.excluded||Array.isArray(c.excluded)&&c.excluded.length<=1000&&c.excluded.every(date)))
    && list(s.notes,n=>date(n.date)&&str(n.title,60)&&n.title.trim()&&str(n.content,2000)&&['sage','peach','lavender'].includes(n.color))
    && list(s.student.tasks,t=>str(t.title,100)&&t.title.trim()&&str(t.course,100)&&str(t.detail,2000)&&typeof t.done==='boolean'&&typeof t.due==='string'&&/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/.test(t.due)&&date(t.due.slice(0,10))&&time(t.due.slice(11)));
}
async function body(req) {
  let data = ''; for await (const chunk of req) { data += chunk; if (Buffer.byteLength(data)>2_000_000) throw Error('请求过大'); }
  return JSON.parse(data);
}
const server = http.createServer(async (req,res) => {
  const send = (status,data) => { res.writeHead(status,{'Content-Type':'application/json; charset=utf-8'}); res.end(JSON.stringify(data)); };
  res.setHeader('Cache-Control','no-store');
  res.setHeader('X-Content-Type-Options','nosniff');
  res.setHeader('Content-Security-Policy',"default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'");
  const url = new URL(req.url,'http://localhost');
  try {
    if (req.method !== 'GET' && (req.headers['sec-fetch-site']==='cross-site' || req.headers.origin && new URL(req.headers.origin).host !== req.headers.host)) return send(403,{error:'不允许跨站请求'});
    if (req.method !== 'GET' && req.headers['content-type'] !== 'application/json') return send(415,{error:'需要 JSON 请求'});
    const secure = process.env.COOKIE_SECURE === 'true' ? '; Secure' : '';
    const cookie = value => `campus_session=${value}; HttpOnly; SameSite=Strict; Path=/${secure}`;
    if (['/api/login','/api/register'].includes(url.pathname) && req.method === 'POST') {
      const registering=url.pathname==='/api/register';
      const ip=(registering?'register:':'login:')+req.socket.remoteAddress;const now=Date.now();
      for(const [key,value] of failures)if(now-value.start>900000)failures.delete(key);
      const rate=failures.get(ip)||{start:now,count:0};
      if(rate.count>=10)return send(429,{error:'尝试过多，请 15 分钟后重试'});
      rate.count++;failures.set(ip,rate);
      const input=await body(req);
      if(registering){
        const error=credentialsError(input);if(error)return send(400,{error});
        if(db.prepare('SELECT id FROM users WHERE username=?').get(input.username))return send(409,{error:'账号已存在'});
        const {salt,hash}=passwordRecord(input.password);
        transaction(()=>{
          const result=db.prepare("INSERT INTO users(username,salt,hash,role,created_at) VALUES (?,?,?,'user',?)").run(input.username,salt,hash,now);
          db.prepare('INSERT INTO user_states VALUES (?,0,?)').run(result.lastInsertRowid,JSON.stringify({...emptyState(),courses:demoCourses()}));
          db.prepare('INSERT INTO demo_seeded VALUES (?)').run(result.lastInsertRowid);
        });
        return send(201,{ok:true});
      }
      const account=typeof input?.username==='string'?db.prepare('SELECT * FROM users WHERE username=?').get(input.username):null;
      const digest=scryptSync(typeof input?.password==='string'?input.password.slice(0,128):'',account?.salt||'invalid-account',64);
      if(!account||account.disabled||!timingSafeEqual(digest,Buffer.from(account.hash,'hex')))return send(401,{error:'账号或密码错误，或账号已停用'});
      failures.delete(ip);db.prepare('DELETE FROM user_sessions WHERE expires < ?').run(now);
      const token=randomBytes(32).toString('hex');db.prepare('INSERT INTO user_sessions VALUES (?,?,?)').run(hashToken(token),account.id,now+7*86400000);
      res.setHeader('Set-Cookie',cookie(token)+'; Max-Age=604800');return send(200,{ok:true});
    }
    if(url.pathname.startsWith('/api/')){
      const token=(req.headers.cookie||'').split(';').map(s=>s.trim()).find(s=>s.startsWith('campus_session='))?.slice(15)||'';
      const user=db.prepare('SELECT users.* FROM user_sessions JOIN users ON users.id=user_sessions.user_id WHERE token=? AND expires>? AND disabled=0').get(hashToken(token),Date.now());
      if(!user)return send(401,{error:'请先登录或重新登录'});
      if(url.pathname==='/api/me'&&req.method==='GET')return send(200,{user:publicUser(user)});
      if(url.pathname.startsWith('/api/admin/')){
        if(user.role!=='admin')return send(403,{error:'仅管理员可访问'});
        if(url.pathname==='/api/admin/users'&&req.method==='GET')return send(200,{users:db.prepare('SELECT id,username,role,disabled,created_at FROM users ORDER BY id').all().map(publicUser)});
        const match=url.pathname.match(/^\/api\/admin\/users\/(\d+)$/);
        if(match&&['PATCH','DELETE'].includes(req.method)){
          const target=db.prepare('SELECT * FROM users WHERE id=?').get(Number(match[1]));
          if(!target)return send(404,{error:'用户不存在'});
          if(target.role==='admin')return send(403,{error:'管理员账号受保护，不能在用户管理中修改或删除'});
          if(req.method==='DELETE'){
            transaction(()=>{db.prepare('DELETE FROM users WHERE id=?').run(target.id)});
            return send(200,{ok:true});
          }
          const input=await body(req);
          if(!input||!Object.keys(input).length||Object.keys(input).some(key=>!['username','disabled','password'].includes(key)))return send(400,{error:'不支持的修改项'});
          if(input.username!==undefined&&(typeof input.username!=='string'||!/^[-_a-zA-Z0-9]{3,32}$/.test(input.username)))return send(400,{error:'账号需为 3～32 位字母、数字、下划线或短横线'});
          if(input.disabled!==undefined&&typeof input.disabled!=='boolean')return send(400,{error:'停用状态格式不正确'});
          if(input.password!==undefined&&(typeof input.password!=='string'||input.password.length<12||input.password.length>128))return send(400,{error:'密码需为 12～128 个字符'});
          if(input.username&&db.prepare('SELECT id FROM users WHERE username=? AND id!=?').get(input.username,target.id))return send(409,{error:'账号已存在'});
          const password=input.password?passwordRecord(input.password):target;
          transaction(()=>{
            db.prepare('UPDATE users SET username=?,disabled=?,salt=?,hash=? WHERE id=?').run(input.username??target.username,input.disabled===undefined?target.disabled:Number(input.disabled),password.salt,password.hash,target.id);
            if(input.password||input.disabled===true)db.prepare('DELETE FROM user_sessions WHERE user_id=?').run(target.id);
          });
          return send(200,{ok:true});
        }
        return send(404,{error:'接口不存在'});
      }
      if(url.pathname==='/api/logout'&&req.method==='POST'){db.prepare('DELETE FROM user_sessions WHERE token=?').run(hashToken(token));res.setHeader('Set-Cookie',cookie('')+'; Max-Age=0');return send(200,{ok:true});}
      if(url.pathname==='/api/state'&&req.method==='GET'){const row=db.prepare('SELECT * FROM user_states WHERE user_id=?').get(user.id);return send(200,{revision:row.revision,...JSON.parse(row.payload)});}
      if(url.pathname==='/api/state'&&req.method==='PUT'){
        const input=await body(req);if(!validState(input.data))return send(400,{error:'数据格式不正确，请检查填写内容'});
        const update=db.prepare('UPDATE user_states SET payload=?,revision=revision+1 WHERE user_id=? AND revision=?').run(JSON.stringify(input.data),user.id,Number.isInteger(input.revision)?input.revision:-1);
        if(!update.changes)return send(409,{error:'其他页面已修改数据，请先备份当前填写内容，再刷新重试'});
        return send(200,{revision:input.revision+1});
      }
      return send(404,{error:'接口不存在'});
    }
    const asset=url.pathname==='/'?'index.html':url.pathname.slice(1);
    if(req.method!=='GET'||!assets.has(asset))return send(404,{error:'页面不存在'});
    const mime=asset.endsWith('.html')?'text/html':asset.endsWith('.css')?'text/css':'text/javascript';
    res.writeHead(200,{'Content-Type':mime+'; charset=utf-8'});res.end(readFileSync(resolve(root,asset)));
  } catch(error) { console.error(error.message); if(!res.headersSent)send(400,{error:'请求失败，请检查数据或稍后重试'});else res.end(); }
});
server.listen(Number(process.env.PORT||3000),process.env.HOST||'127.0.0.1',()=>console.log(`校园日常已启动：http://${process.env.HOST||'127.0.0.1'}:${server.address().port}`));
