/* 車帳本：沒有網路時也能打開畫面。
   只存 App 本身的檔案。先抓網路上的新版，連不上或超過 4 秒才用上次存的。
   油價、車款資料和 Supabase（登入、同步）都不經過這裡，不會拿到舊資料。 */
const CACHE='chezhangben-shell-v1';
const SHELL=['./','supabase.js','manifest.webmanifest','icons/icon-180.png','icons/icon-192.png'];
const abs=u=>new URL(u,self.registration.scope).href;
self.addEventListener('install',e=>e.waitUntil(caches.open(CACHE).then(c=>c.addAll(SHELL.map(u=>new Request(abs(u),{cache:'no-cache'})))).then(()=>self.skipWaiting())));
self.addEventListener('activate',e=>e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k.startsWith('chezhangben-shell-')&&k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',e=>{
  const r=e.request;if(r.method!=='GET')return;
  const u=new URL(r.url);u.hash='';u.search='';   // 登入連結的參數不存進快取
  const home=abs('./'),key=u.href===abs('index.html')?home:u.href;
  if(!SHELL.some(s=>abs(s)===key))return;
  const net=fetch(r,{cache:'no-cache'});
  const save=net.then(async res=>{if(res.ok&&!res.redirected){const copy=res.clone();await (await caches.open(CACHE)).put(key,copy)}}).catch(()=>{});
  e.waitUntil(save);
  e.respondWith((async()=>{
    const old=await (await caches.open(CACHE)).match(key);
    if(!old)return net;
    const late=new Promise(ok=>setTimeout(()=>ok(old.clone()),4000));
    return Promise.race([net.then(res=>res.ok?res:old,()=>old),late]);
  })());
});
