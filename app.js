// SPDX-License-Identifier: GPL-3.0-only
'use strict';
const net = require('node:net');
const http = require('node:http');
const {execFile} = require('node:child_process');
const html = require('node:fs').readFileSync(__dirname+'/dashboard.html');
const local = '127.0.0.1';
const env = process.env;

function portOf(value) {
  const port = Number(value);
  if (!Number.isInteger(port) || port<1 || port>65535) throw Error('Invalid port');
  return port;
}

function viaClash(port, host, ready) {
  const socket = net.connect(port,local,()=>{
    socket.write('CONNECT '+host+':443 HTTP/1.1\r\nHost: '+host+':443\r\n\r\n');
  });
  let buf = Buffer.alloc(0);
  function response(chunk) {
    buf = Buffer.concat([buf,chunk]);
    if (buf.length>16384) return socket.destroy();
    const end = buf.indexOf('\r\n\r\n');
    if (end<0) return;
    if (!/^HTTP\/1\.[01] 200\b/.test(buf.toString())) return socket.destroy();
    socket.off('data',response);
    if (buf.length>end+4) socket.unshift(buf.subarray(end+4));
    ready();
  }
  socket.on('data',response);
  return socket;
}

async function rotate() {
  if (!env.CLASH_GROUP || !env.CLASH_API_PORT) throw Error();
  const url='http://'+local+':'+portOf(env.CLASH_API_PORT)+'/proxies/'+encodeURIComponent(env.CLASH_GROUP);
  async function request(method,body) {
    const headers={'Content-Type':'application/json'};
    if(env.CLASH_SECRET) headers.Authorization='Bearer '+env.CLASH_SECRET;
    const response=await fetch(url,{method,body,headers,redirect:'error',signal:AbortSignal.timeout(3500)});
    if (!response.ok) throw Error();
    return response;
  }
  const {all,now}=await (await request('GET')).json();
  if(!Array.isArray(all)||all.length<2||!all.includes(now)) throw Error();
  const name=all[(all.indexOf(now)+1)%all.length];
  await request('PUT',JSON.stringify({name}));
}

function start() {
  const port=portOf(process.argv[2]||env.TIER7_PORT||28317);
  const admin=portOf(port+1);
  const origin='http://'+local+':'+admin;
  const clashPort=portOf(env.CLASH_PORT||7890);
  if ([port,admin].includes(clashPort)) throw Error('Clash port conflicts with relay');
  const events=[];
  const zero={ok:0,fail:0,sent:0,received:0,last:0,failedAt:0,rotations:0,probe:''};
  const s={...zero,active:0,port,clashPort,route:env.TIER7_ROUTE==='clash'?'Clash':'直连',
    group:Boolean(env.CLASH_GROUP&&env.CLASH_API_PORT),reachable:false,hdt:null};
  function event(kind,note,status,ms) {
    events.push({t:Date.now(),kind,note,status,ms});
    if(events.length>100) events.shift();
  }
  function report(type,host,value) {
    if(type==='sent'||type==='received') {s[type]+=value;return;}
    if(type==='close') {s.active--;return;}
    const ok=type==='open';
    if(ok) {s.ok++;s.active++;s.last=Date.now();}
    else {s.fail++;s.failedAt=Date.now();}
    event('request',host,ok?200:502,value);
  }
  function checkClash() {
    const c=net.connect(clashPort,local,()=>{s.reachable=true;c.destroy()});
    c.setTimeout(1200,()=>{s.reachable=false;c.destroy()});
    c.on('error',()=>{s.reachable=false});
  }
  function checkHdt() {
    if(process.platform!=='win32') return;
    execFile('tasklist.exe',['/FI','IMAGENAME eq HearthstoneDeckTracker.exe','/NH'],
      {windowsHide:true,timeout:4000},(err,out)=>{s.hdt=err?null:/HearthstoneDeckTracker/i.test(out)});
  }
  const dial=(p,h,ok)=>s.route==='Clash'?viaClash(clashPort,h,ok):net.connect(p,h,ok);
  const proxy=require('./proxy')(dial,report);
  function probe() {
    return new Promise(resolve=>{
      const start=Date.now();
      let ok=false;
      const c=dial(443,'hsreplay.net',()=>{ok=true;c.destroy()});
      c.setTimeout(6000,()=>c.destroy());
      c.on('error',()=>c.destroy());
      c.on('close',()=>{
        const ms=Date.now()-start;
        s.probe=s.route+' · '+(ok?ms+' ms':'失败');
        event('selftest',s.probe,ok?200:502,ms);
        resolve({ok,ms,message:ok?'隧道可达':'连接失败'});
      });
    });
  }
  let busy=false;
  const dashboard=http.createServer(async(req,res)=>{
    res.setHeader('Cache-Control','no-store');
    res.setHeader('X-Frame-Options','DENY');
    res.setHeader('Content-Security-Policy',"default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'");
    const send=(data,code=200)=>res.writeHead(code,{'Content-Type':'application/json; charset=utf-8'}).end(JSON.stringify(data));
    if(req.headers.host!==local+':'+admin) return send({},403);
    if(req.method==='GET') {
      if(req.url==='/') return res.writeHead(200,{'Content-Type':'text/html; charset=utf-8'}).end(html);
      if(req.url==='/status') return send({...s,app:'tier7-relay-v2',now:Date.now(),uptime:process.uptime()});
      if(req.url==='/events') return send(events);
      return send({},404);
    }
    if(req.method!=='POST'||req.headers.origin!==origin) return send({},403);
    if(busy) return send({ok:false,error:'操作进行中'},409);
    busy=true;
    try {
      if(req.url==='/selftest') return send(await probe());
      if(req.url==='/clear') {Object.assign(s,zero);events.length=0;}
      else if(req.url==='/mode') {
        if(s.route==='直连'&&!s.reachable) return send({ok:false,error:'Clash 端口未连接'},503);
        s.route=s.route==='直连'?'Clash':'直连';
        event('egress','新连接使用 '+s.route,200);
      } else if(req.url==='/rotate') {
        await rotate();s.rotations++;event('rotate','已切换策略组节点',200);
      } else if(req.url==='/stop') {
        res.once('finish',()=>setTimeout(()=>process.exit(0),50));
      } else return send({},404);
      send({ok:true});
    } catch {send({ok:false,error:'请检查 Clash 控制端口、密钥和策略组'},502);}
    finally {busy=false;}
  });
  for(const srv of [proxy,dashboard]) srv.on('error',e=>{console.error(e.code,e.port);process.exit(1)});
  proxy.listen(port,local,()=>dashboard.listen(admin,local,()=>{
    console.log('Dashboard '+origin);
    checkClash();checkHdt();
    setInterval(checkClash,5000);
    setInterval(checkHdt,15000);
  }));
}
module.exports={start,viaClash};
