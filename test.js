// SPDX-License-Identifier: GPL-3.0-only
const test = require('node:test');
const assert = require('node:assert/strict');
const net = require('node:net');
const relay = require('./proxy');
const listen = s => new Promise(resolve => s.listen(0,'127.0.0.1',resolve));
test('CONNECT policy and opaque payload', {timeout:5000}, async t => {
  const echo = net.createServer(c => c.pipe(c));
  await listen(echo);
  const server = relay((port,host,ready) => net.connect(echo.address().port,'127.0.0.1',ready));
  await listen(server);
  t.after(() => {server.close(); echo.close()});
  for (const [host,expected] of [['api.hsreplay.net:443',200],['example.org:443',403],['hsreplay.net:80',403]]) {
    const c = net.connect(server.address().port,'127.0.0.1');
    try {
      c.write('CONNECT '+host+' HTTP/1.1\r\nHost: '+host+'\r\n\r\nprobe');
      let data = '';
      for await (const chunk of c) {
        data += chunk;
        if (data.includes('\r\n\r\n') && (expected !== 200 || data.endsWith('probe'))) break;
      }
      assert.equal(Number(data.split(' ')[1]),expected);
      if (expected === 200) assert.ok(data.endsWith('\r\n\r\nprobe'));
    } finally { c.destroy() }
  }
});
