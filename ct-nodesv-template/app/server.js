// 動作確認用の最小サンプル。AIに渡す規約(documents/AIに渡す規約.md)に沿っている。
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';

const port = Number(process.env.PORT || 3000);
const host = process.env.HOST || '127.0.0.1';
const dataDir = process.env.DATA_DIR || './data';
fs.mkdirSync(dataDir, { recursive: true });
const counterFile = path.join(dataDir, 'counter.txt');

http.createServer((req, res) => {
  if (req.url === '/healthz') {
    res.writeHead(200, { 'content-type': 'text/plain' });
    return res.end('ok');
  }
  let n = 0;
  try { n = Number(fs.readFileSync(counterFile, 'utf8')) || 0; } catch {}
  fs.writeFileSync(counterFile, String(++n));
  res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
  res.end(`<h1>myapp</h1><p>アクセス回数: ${n}</p>`);
}).listen(port, host, () => console.log(`listening on http://${host}:${port}`));
