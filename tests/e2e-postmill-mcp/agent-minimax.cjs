// Banc agent.sh : faux MiniMax (chat/completions, en flux). Il refuse un resultat d'outil sans son appel, comme le vrai.
const http = require('node:http');
let n = 0;
http.createServer((q, r) => {
  let brut = '';
  q.on('data', (c) => { brut += c; });
  q.on('end', () => {
    const { messages = [], tools = [], model, stream, response_format } = JSON.parse(brut || '{}');
    const appels = new Set();
    for (const m of messages) {
      for (const t of m.tool_calls || []) appels.add(t.id);
      if (m.role === 'tool' && !appels.has(m.tool_call_id)) {
        r.writeHead(400, { 'content-type': 'application/json' });
        const message = `invalid params, tool result's tool id(${m.tool_call_id}) not found (2013)`;
        return r.end(JSON.stringify({ type: 'error', error: { type: 'bad_request_error', message, http_code: '400' } }));
      }
    }
    const noms = tools.map((t) => t.function?.name);
    const dernier = messages.map((m) => m.role).lastIndexOf('user');
    const outilRendu = messages.slice(dernier + 1).some((m) => m.role === 'tool');
    let appel = null;
    if (!outilRendu && noms.includes('agent-content')) appel = ['agent-content', { prompt: 'Ecris un court texte' }];
    else if (!outilRendu && noms.includes('brandProfile')) appel = ['brandProfile', {}];
    // Au 2e tour, l'agent doit renvoyer sa reponse du 1er : la passerelle la perd avec store: false.
    const oubli = messages.filter((m) => m.role === 'user').length > 1 &&
      !messages.some((m) => m.role === 'assistant' && JSON.stringify(m.content ?? '').includes('REPONSE-FINALE'));
    let texte = '';
    if (!noms.length) texte = JSON.stringify(response_format ?? null); // appel sans outil : dit le format recu
    else if (!appel && noms.includes('brandProfile')) texte = 'TEXTE-DU-SOUS-AGENT';
    else if (!appel) texte = oubli ? 'TOUR-PRECEDENT-OUBLIE' : 'REPONSE-FINALE';
    const tool_calls = appel && [{ index: 0, id: `call_f${++n}`, type: 'function', function: { name: appel[0], arguments: JSON.stringify(appel[1]) } }];
    const fin = appel ? 'tool_calls' : 'stop';
    const usage = { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 };
    const base = { id: `c${n}`, created: 1, model };
    if (!stream) {
      r.writeHead(200, { 'content-type': 'application/json' });
      return r.end(JSON.stringify({ ...base, object: 'chat.completion', usage,
        choices: [{ index: 0, finish_reason: fin, message: { role: 'assistant', content: texte || null, ...(appel && { tool_calls }) } }] }));
    }
    r.writeHead(200, { 'content-type': 'text/event-stream' });
    const envoie = (delta, finish_reason = null, plus = {}) => r.write(`data: ${JSON.stringify({ ...base,
      object: 'chat.completion.chunk', choices: [{ index: 0, delta, finish_reason }], ...plus })}\n\n`);
    envoie({ role: 'assistant', content: texte });
    if (appel) envoie({ tool_calls });
    envoie({}, fin, { usage });
    return r.end('data: [DONE]\n\n');
  });
}).listen(8080);
