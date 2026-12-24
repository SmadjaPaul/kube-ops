// PLT-1084 : enregistre dans Postmill v2.0.0 le fournisseur « OpenAI Compatible » (Agentgateway) avec
// la cle llm-postmill generee dans le cluster. Joue en initContainer, avec le chiffrement de l'image.
// Ajoute seulement : ne supprime rien, ne touche pas aux autres fournisseurs, et ne met a jour que la
// cle de la ligne qu'il a creee, tant que personne n'a change sa cle ou son adresse.
// Journal : un code, jamais une valeur. Sort toujours en 0 : Postmill doit demarrer. Avec --attente
// (conteneur register-ai-attente), sort en 1 si un nouvel essai peut reussir : le conteneur recommence.
const crypto = require('node:crypto');
const { createRequire } = require('node:module');

const DEFINITIF = /^(AJOUTE|INCHANGE|CLE_|REGLAGE_MANUEL|PLUSIEURS_ORGANISATIONS|ILLISIBLE|ECHEC_IMAGE)/;
const done = (code) => {
  console.log(`POSTMILL_IA=${code}`);
  process.exit(process.argv.includes('--attente') && !DEFINITIF.test(code) ? 1 : 0);
};
// Image montee de version, module introuvable : meme la, Postmill doit demarrer.
process.on('uncaughtException', () => done('ECHEC_IMAGE'));

const DIST = '/app/apps/backend/dist';
const { PrismaClient } = createRequire(`${DIST}/apps/backend/src/main.js`)('@prisma/client');
const { AuthService } = require(`${DIST}/libraries/helpers/src/auth/auth.service.js`);
const PRISMA_CODE = /^P\d{4}$/;

const IDENTIFIER = 'openai-compatible';
// Appele par Postmill, pas par ce script. Sortie admise par networkpolicy.yaml (Gateway interne 443 et pod
// agentgateway 4000) ; identite `postmill` : cle stricte, text/fast et text/strong, budget. Verifie par tests/harness/agentgateway-llm-route-test.sh.
const BASE_URL = 'https://llm.smadja.dev/v1';
const MODELS = { 'low-reasoning': 'text/fast', 'high-reasoning': 'text/strong', workflow: 'text/fast' };
const hash = (value) => crypto.createHash('sha256').update(value).digest('hex');
const json = (text) => { try { return JSON.parse(text) || {}; } catch { return {}; } };

async function register(apiKey) {
  const prisma = new PrismaClient();
  const credentials = () => AuthService.fixedEncryption(JSON.stringify({ apiKey, baseURL: BASE_URL }));
  // Empreinte de la cle posee par ce script : c'est ce qui autorise sa mise a jour.
  const extraConfig = JSON.stringify({ kubeOpsKeySha256: hash(apiKey) });
  try {
    // Cette cle paie les modeles du homelab : jamais pour l'organisation d'un client. Celle qui l'a deja recue,
    // sinon la seule qui existe ; plusieurs organisations sans marque : ne rien choisir.
    const marked = (await prisma.aIOrgProviderConfig.findMany({ where: { identifier: IDENTIFIER } }))
      .find((row) => json(row.extraConfig).kubeOpsKeySha256);
    const orgs = await prisma.organization.findMany({ take: 2, select: { id: true } });
    if (!orgs.length) return 'SANS_ORGANISATION';
    if (!marked && orgs.length > 1) return 'PLUSIEURS_ORGANISATIONS';
    const organizationId = marked ? marked.organizationId : orgs[0].id;
    return await prisma.$transaction(async (tx) => {
      // Meme verrou que l'activation d'un fournisseur par Postmill (provider-activation.lock.ts).
      await tx.$queryRaw`SELECT "id" FROM "Organization" WHERE "id" = ${organizationId} FOR UPDATE`;
      const rows = await tx.aIOrgProviderConfig.findMany({ where: { organizationId, identifier: IDENTIFIER } });
      if (!rows.length) {
        const primary = !(await tx.aIOrgProviderConfig.findFirst({ where: { organizationId, isActive: true } }));
        await tx.aIOrgProviderConfig.create({
          data: {
            organizationId, identifier: IDENTIFIER, version: 'v1', enabled: true, isActive: primary,
            credentials: credentials(), defaultModel: 'text/fast', reasoningModel: 'text/strong', extraConfig,
          },
        });
        if (!primary) return 'AJOUTE';
        // Seul fournisseur principal : sans ces lignes, Postmill prend le premier modele de la liste.
        await tx.orgDefaultModel.createMany({
          data: Object.entries(MODELS).map(([category, model]) => ({
            organizationId, domain: 'ai', category, providerId: IDENTIFIER, version: 'v1', model,
          })),
          skipDuplicates: true,
        });
        return 'AJOUTE_PRINCIPAL';
      }
      for (const row of rows) {
        const mark = json(row.extraConfig).kubeOpsKeySha256;
        if (!mark) continue;
        let stored;
        try { stored = json(AuthService.fixedDecryption(row.credentials)); } catch { return 'ILLISIBLE'; }
        if (stored.baseURL !== BASE_URL || !stored.apiKey || hash(stored.apiKey) !== mark) break;
        if (mark === hash(apiKey)) return 'INCHANGE';
        await tx.aIOrgProviderConfig.update({ where: { id: row.id }, data: { credentials: credentials(), extraConfig } });
        return 'CLE_MISE_A_JOUR';
      }
      return 'REGLAGE_MANUEL';
    });
  } finally {
    await prisma.$disconnect();
  }
}

// Une base muette ne doit pas retenir le demarrage.
setTimeout(() => done('DELAI_DEPASSE'), 60000).unref();
if (!process.env.LLM_API_KEY) done('CLE_ABSENTE');
register(process.env.LLM_API_KEY).then(done, (error) => {
  // P2021/P2022 : table ou colonne absente, la migration n'a pas encore tourne.
  const code = String(error?.code || error?.errorCode || '');
  done(['P2021', 'P2022'].includes(code) ? 'BASE_NON_MIGREE' : `ECHEC_${PRISMA_CODE.test(code) ? code : 'INCONNU'}`);
});
