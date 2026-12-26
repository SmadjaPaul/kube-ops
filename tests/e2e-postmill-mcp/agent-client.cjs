// Banc agent.sh, joue dans l'image Postmill : son agent, son sous-agent « content », sa memoire et son fournisseur
// « OpenAI Compatible ». Factices : les outils, la marque, le stockage (en memoire) et le choix du modele.
const LIBS = '/app/apps/backend/dist/libraries';
const CHAT = `${LIBS}/nestjs-libraries/src/chat`;
process.chdir('/app/apps/backend');
require('/app/apps/backend/dist/apps/backend/src/register-provider-paths.js');
require('/app/node_modules/reflect-metadata');
const depuis = require('node:module').createRequire('/app/apps/backend/dist/x.js');
const { InMemoryStore } = depuis('@mastra/core/storage');
const { Mastra } = depuis('@mastra/core/mastra');
const { Agent } = depuis('@mastra/core/agent');
const { RequestContext } = depuis('@mastra/core/di');
const { createTool } = depuis('@mastra/core/tools');
const { MastraAgent } = depuis('@ag-ui/mastra');
const { z } = depuis('zod');
const storage = new InMemoryStore();
const fichier = require.resolve(`${CHAT}/mastra.store.js`);
require.cache[fichier] = { id: fichier, filename: fichier, loaded: true, exports: { pStore: storage } };
const { LoadToolsService } = require(`${CHAT}/load.tools.service.js`);
const { ContentAgentBuilder } = require(`${CHAT}/agents/content.agent.js`);
const { openaiCompatibleAiModule } = require(`${LIBS}/providers/openai-compatible/src/v1/ai.adapter.js`);

setTimeout(() => { console.log('TOUR 0 erreur=delai depasse'); process.exit(1); }, 120000).unref();

(async () => {
  const passerelle = 'http://agentgateway:4000/v1';
  const autorisation = { authorization: `Bearer ${process.env.CLE}` };
  const prets = async () => (await fetch(`${passerelle}/models`, { headers: autorisation })).ok && (await fetch('http://minimax:8080', { method: 'POST' })).ok;
  while (!(await prets().catch(() => false))) await new Promise((r) => { setTimeout(r, 500); });
  const fournisseur = openaiCompatibleAiModule.create({ fetch: (url, { timeoutMs, ipFamily, ...init }) => fetch(url, init) });
  const model = async () => fournisseur.createLanguageModel({ apiKey: process.env.CLE, baseURL: passerelle }, 'text/strong');
  const modeles = { languageModel: model, governedLanguageModel: model };
  const outil = (id) => createTool({ id, description: id, inputSchema: z.object({}), execute: async () => ({ ok: true }) });
  const outils = Object.fromEntries(['brandProfile', 'brandMemorySearch', 'brandMemoryReindex', 'integrationList', 'generatePostContent',
    'runGenerator', 'runContentPipeline', 'ragSearch'].map((id) => [id, outil(id)]));
  const vide = (id) => ({ agent: () => new Agent({ id, name: id, description: id, instructions: id, model }) });
  const service = new LoadToolsService(null, modeles, null, { getDefaultBrand: async () => null },
    new ContentAgentBuilder(modeles), vide('media'), vide('analytics'), vide('ops'), null);
  service.loadTools = async () => outils;
  const mastra = new Mastra({ storage, agents: { postmill: await service.agent() }, logger: false });
  for (const tour of [1, 2]) {
    const requestContext = new RequestContext();
    requestContext.set('organization', JSON.stringify({ id: 'org1' }));
    requestContext.set('ui', 'true');
    const agent = MastraAgent.getLocalAgents({ resourceId: 'org1', mastra, requestContext }).postmill;
    const vus = [];
    await new Promise((fin) => {
      agent.run({ threadId: 't1', runId: `r${tour}`, messages: [{ id: `u${tour}`, role: 'user', content: 'Ecris un texte' }],
        tools: [], context: [], state: {}, forwardedProps: {} })
        .subscribe({ next: (e) => vus.push(e), error: (e) => { vus.push({ type: 'ERROR', message: e.message }); fin(); }, complete: fin });
    });
    const sousAgent = vus.filter((e) => e.type === 'TOOL_CALL_RESULT').map((e) => JSON.parse(e.content).text).join();
    const reponse = vus.filter((e) => /TEXT_MESSAGE_(CONTENT|CHUNK)/.test(e.type)).map((e) => e.delta).join('');
    const erreur = vus.filter((e) => /ERROR/.test(e.type)).map((e) => e.message).join();
    console.log(`TOUR ${tour} sous-agent=${sousAgent} reponse=${reponse} erreur=${erreur}`);
  }
  // JSON sans schema, comme generateObject de Postmill : le format que le modele recoit.
  const json = await (await model()).doGenerate({ prompt: [{ role: 'user', content: [{ type: 'text', text: 'x' }] }], responseFormat: { type: 'json' } });
  console.log(`JSON ${json.content.map((c) => c.text).join('')}`);
  process.exit(0);
})().catch((e) => { console.log(`TOUR 0 erreur=${e.message}`); process.exit(1); });
