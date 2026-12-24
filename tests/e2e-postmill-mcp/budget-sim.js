// PLT-1084 : FOURNISSEURS DE MODELE SIMULES, parce qu'aucun appel payant n'est permis en CI. Ils ne font que
// renvoyer un nombre de jetons connu (40 en entree + 20 en sortie). La passerelle et Postmill sont les vrais.
// Sert aussi le nom llm.smadja.dev en HTTPS devant la passerelle, comme Gateway/internal en production.
const http = require('node:http');
const https = require('node:https');
const fs = require('node:fs');

const usage = { prompt_tokens: 40, completion_tokens: 20, total_tokens: 60 };

async function ask([model, key, mode = '']) { // client en ligne de commande, sur le reseau de la passerelle
  const content = mode === 'sans-usage' || mode === 'lent' ? mode : 'ok';
  const res = await fetch('http://agentgateway:4000/v1/chat/completions', {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: 'Bearer ' + key },
    // max_tokens enorme : une estimation avant l'appel refuserait la premiere requete.
    body: JSON.stringify({ model, max_tokens: 100000, stream: mode === 'flux', messages: [{ role: 'user', content }] }),
    signal: AbortSignal.timeout(30000),
  });
  const text = (await res.text()).replace(/\s+/g, ' ');
  console.log(res.status, res.headers.get('retry-after') || '-', text.slice(0, 300));
}

function provider(req, res) {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    const body = raw ? JSON.parse(raw) : {};
    const send = (status, value) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(value));
    };
    if (req.url.endsWith('/messages')) {
      console.log('APPEL anthropic', body.model);
      return send(200, {
        id: 'msg_sim', type: 'message', role: 'assistant', model: body.model, stop_reason: 'end_turn', stop_sequence: null,
        content: [{ type: 'text', text: 'reponse-anthropic-simulee' }], usage: { input_tokens: 40, output_tokens: 20 },
      });
    }
    if (!req.url.endsWith('/chat/completions')) {
      console.log('APPEL inattendu', req.method, req.url);
      return send(404, { error: { message: 'inconnu du simulateur' } });
    }
    console.log('APPEL minimax', body.model, body.stream ? 'flux' : '');
    const counted = raw.includes('sans-usage') ? {} : { usage };
    const base = { id: 'sim', created: 0, model: body.model };
    setTimeout(() => {
      if (!body.stream) {
        return send(200, {
          ...base, object: 'chat.completion', ...counted,
          choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content: 'reponse-minimax-simulee' } }],
        });
      }
      const chunk = (extra) => `data: ${JSON.stringify({ ...base, object: 'chat.completion.chunk', ...extra })}\n\n`;
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      res.write(chunk({ choices: [{ index: 0, delta: { role: 'assistant', content: 'reponse-minimax-simulee' }, finish_reason: null }] }));
      res.write(chunk({ choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] }));
      // Comme OpenAI : l'usage d'un flux n'arrive que s'il est demande.
      if (body.stream_options?.include_usage) res.write(chunk({ choices: [], ...counted }));
      res.end('data: [DONE]\n\n');
    }, raw.includes('lent') ? 1500 : 0);
  });
}

function front(req, res) { // llm.smadja.dev : relaie vers la vraie passerelle et compte les tentatives
  const up = http.request({ host: 'agentgateway', port: 4000, path: req.url, method: req.method, headers: req.headers }, (r) => {
    console.log('PASSERELLE', r.statusCode, req.url);
    res.writeHead(r.statusCode, r.headers);
    r.pipe(res);
  });
  up.on('error', () => res.writeHead(502).end());
  req.pipe(up);
}

if (process.argv[2] === 'ask') ask(process.argv.slice(3));
else {
  http.createServer(provider).listen(8080);
  https.createServer({ key: fs.readFileSync('/tls/key.pem'), cert: fs.readFileSync('/tls/cert.pem') }, front).listen(443);
}
