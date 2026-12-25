// Banc images.sh : frontal HTTPS qui note le destinataire de la cle, et faux MiniMax en HTTP. Aucune sortie.
const crypto = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');
const https = require('node:https');
const sharp = require(require.resolve('sharp', { paths: ['/app/apps/backend/dist'] }));
const read = (req, then) => { const parts = []; req.on('data', (c) => parts.push(c)); req.on('end', () => then(Buffer.concat(parts))); };

https.createServer({ key: fs.readFileSync('/ca/tls.key'), cert: fs.readFileSync('/ca/tls.pem') }, (req, res) => {
  const host = String(req.headers.host).split(':')[0];
  const bearer = String(req.headers.authorization || '').replace(/^Bearer /, '');
  console.log(`HOTE ${host} ${req.method} ${req.url.split('?')[0]}`);
  if (crypto.createHash('sha256').update(bearer).digest('hex') === process.env.KEY_SHA) console.log(`CLE ${host}`);
  if (host !== 'llm.smadja.dev') return res.writeHead(502).end();
  const up = http.request({ host: 'agentgateway', port: 4000, path: req.url, method: req.method, headers: req.headers },
    (answer) => { res.writeHead(answer.statusCode, answer.headers); answer.pipe(res); });
  up.on('error', () => res.writeHead(502).end());
  req.pipe(up);
}).listen(443);

http.createServer((req, res) => read(req, async (raw) => {
  const body = JSON.parse(raw.toString() || '{}');
  res.setHeader('content-type', 'application/json');
  if (req.url.endsWith('/images/generations')) {
    console.log(`IMAGE ${body.model} ${body.response_format}`);
    const jpeg = await sharp({ create: { width: 64, height: 64, channels: 3, background: '#336699' } }).jpeg().toBuffer();
    return res.end(JSON.stringify({ created: 1, data: [{ b64_json: jpeg.toString('base64') }],
      usage: { input_tokens: 3, output_tokens: 5, total_tokens: 8 } }));
  }
  res.end(JSON.stringify({ id: 'c', object: 'chat.completion', created: 1, model: body.model,
    choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content: 'texte-simule' } }],
    usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } }));
})).listen(8080);
