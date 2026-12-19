// SPDX-License-Identifier: GPL-3.0-only
'use strict';
const http = require('node:http');
const net = require('node:net');
const allowed = new Set(['hsreplay.net','www.hsreplay.net','api.hsreplay.net']);
function createRelay(dial = net.connect) {
const proxy = http.createServer((req, res) => { res.writeHead(502); res.end('CONNECT only'); });

proxy.on('connect', (req, clientSocket, head) => {
  const hostPort = req.url || '';
  const host = hostPort.split(':')[0].toLowerCase();
  const port = Number(hostPort.split(':')[1] || 443);
  if (!allowed.has(host) || port !== 443 || hostPort.toLowerCase() !== host + ':443') {
    clientSocket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
    return;
  }
  const up = dial(port, host, () => {
      clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (head && head.length) up.write(head);
      up.pipe(clientSocket);
      clientSocket.pipe(up);
    });
    up.on('error', () => { try { clientSocket.destroy(); } catch { } });
    clientSocket.on('error', () => { try { up.destroy(); } catch { } });
  clientSocket.on('close', () => up.destroy());
  up.on('close', () => clientSocket.destroy());
});
return proxy;
}
module.exports = createRelay;
if (require.main === module) {
  const port = Number(process.argv[2] || 28317);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw Error('Invalid port');
  createRelay().listen(port,'127.0.0.1',()=>console.log('Listening on 127.0.0.1:' + port));
}
