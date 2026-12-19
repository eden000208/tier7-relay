// SPDX-License-Identifier: GPL-3.0-only
'use strict';
const http = require('node:http');
const net = require('node:net');
const allowed = new Set(['hsreplay.net','www.hsreplay.net','api.hsreplay.net']);

function createRelay(dial = net.connect, report = () => {}) {
  const server = http.createServer((req,res) => {
    res.writeHead(502).end('CONNECT only');
  });
  server.on('connect', (req, client, head) => {
    const target = req.url.toLowerCase();
    const host = target.split(':')[0];
    client.on('error', () => client.destroy());
    if (!allowed.has(host) || target !== host + ':443') {
      client.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
      return;
    }
    const start = Date.now();
    let ready = false;
    const up = dial(443, host, () => {
      if (client.destroyed) return up.destroy();
      clearTimeout(timer);
      ready = true;
      report('open',host,Date.now()-start);
      client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (head.length) { report('sent',host,head.length); up.write(head); }
      client.on('data', chunk => report('sent',host,chunk.length));
      up.on('data', chunk => report('received',host,chunk.length));
      up.pipe(client);
      client.pipe(up);
    });
    const timer = setTimeout(() => up.destroy(),10000);
    up.on('error', () => up.destroy());
    client.on('close', () => up.destroy());
    up.on('close', () => {
      clearTimeout(timer);
      report(ready?'close':'fail',host,Date.now()-start);
      if (!ready) client.end('HTTP/1.1 502 Bad Gateway\r\n\r\n');
      else client.end();
    });
  });
  return server;
}
module.exports = createRelay;
if (require.main === module) require('./app').start();
