// SPDX-License-Identifier: GPL-3.0-only
const test=require('node:test');
const assert=require('node:assert/strict');
const net=require('node:net');
const http=require('node:http');
const vm=require('node:vm');
const {spawn}=require('node:child_process');
const {once}=require('node:events');
const local='127.0.0.1';

test('Dashboard, Clash, privacy and shutdown',{timeout:15000},async t=>{
  const mock=net.createServer(socket=>socket.once('data',()=>{
    socket.write('HTTP/1.1 200 OK\r\n\r\n');
    socket.pipe(socket);
  }));
  let selected;
  const api=http.createServer((req,res)=>{
    if(req.headers.authorization!=='Bearer '+'dummy-test-value') return res.writeHead(401).end();
    if(req.method==='GET') return res.end(JSON.stringify({now:'a',all:['a','b']}));
    let body='';
    req.on('data',b=>body+=b);
    req.on('end',()=>{selected=JSON.parse(body).name;res.writeHead(204).end()});
  });
  for(const server of [mock,api]){
    server.listen(0,local); await once(server,'listening');
    t.after(()=>server.close());
  }
  const port=40000+Math.floor(Math.random()*12000);
  const origin='http://'+local+':'+(port+1);
  const child=spawn(process.execPath,['proxy.js',String(port)],{
    cwd:__dirname,windowsHide:true,env:{...process.env,TIER7_ROUTE:'direct',
      CLASH_PORT:mock.address().port,CLASH_API_PORT:api.address().port,
      CLASH_GROUP:'demo',CLASH_SECRET:'dummy-test-value'}});
  t.after(()=>child.kill());
  const exit=once(child,'exit');
  await Promise.race([once(child.stdout,'data'),exit]);
  const get=path=>fetch(origin+path);
  const post=path=>fetch(origin+path,{method:'POST',headers:{origin}});
  assert.equal((await fetch(origin+'/stop',{method:'POST'})).status,403);
  for(let i=0;i<100 && !(await (await get('/status')).json()).reachable;i++) await new Promise(r=>setTimeout(r,30));
  assert.equal((await post('/mode')).status,200);
  assert.ok((await (await post('/selftest')).json()).ok);
  assert.equal((await post('/rotate')).status,200);
  assert.equal(selected,'b');
  const socket=net.connect(port,local);
  socket.write('CONNECT api.hsreplay.net:443 HTTP/1.1\r\nHost: api.hsreplay.net\r\n\r\nopaque-demo');
  let reply='';
  for await(const part of socket){reply+=part;if(reply.endsWith('opaque-demo'))break;}
  assert.match(reply,/200 Connection Established/);
  const status=await (await get('/status')).text();
  assert.equal(JSON.parse(status).ok,1);
  assert.equal(JSON.parse(status).received,11);
  assert.doesNotMatch(status+await (await get('/events')).text(),/opaque-demo|dummy-test-value/);
  const html=await (await get('/')).text();
  const element=()=>({children:[],appendChild(n){this.children.push(n)},addEventListener(){},style:{}});
  const ids=Object.fromEntries([...html.matchAll(/id="(\w+)"/g)].map(m=>[m[1],element()]));
  const document={getElementById:id=>ids[id],createElement:element,createTextNode:element,addEventListener(){}};
  const script=html.split('<script>')[1].split('</script>')[0];
  vm.runInNewContext(script.replace('  refresh();\r\n})();','  refresh();\n})();')
    .replace(/refresh\(\);\s*\}\)\(\);\s*$/, 'S.status=sample;render();})();'),
    {document,location:{origin},sample:JSON.parse(status),setInterval(){}});
  assert.equal(ids.bigTxt.textContent,'隧道已连接');
  for(const id of ['c1','c2','c3','c4']) assert.ok(ids[id].children.length>=4);
  assert.ok((await post('/clear')).ok);
  assert.equal((await (await get('/events')).json()).length,0);
  assert.ok((await post('/stop')).ok);
  assert.equal((await exit)[0],0);
});

