// PLT-1084 : enregistre dans Postmill v2.0.0 le fournisseur « OpenAI Compatible » (Agentgateway) avec
// la cle llm-postmill generee dans le cluster. Joue en initContainer, avec le chiffrement de l'image.
// Ne touche pas aux autres fournisseurs, ne remplace qu'un modele par defaut mort, et ne met a jour que la
// cle de la ligne qu'il a creee, tant que personne n'a change sa cle ou son adresse.
// Images : pose le defaut text-to-image s'il est absent (patch-images.cjs declare la categorie).
// Journal : un code, jamais une valeur. Sort toujours en 0 : Postmill doit demarrer. Avec --attente
// (conteneur register-ai-attente), sort en 1 si un nouvel essai peut reussir : le conteneur recommence.
const crypto = require('node:crypto');
const { createRequire } = require('node:module');

const DEFINITIF = /^(AJOUTE|INCHANGE|CLE_|REGLAGE_MANUEL|PLUSIEURS_ORGANISATIONS|ORGANISATION_NON_RECONNUE|ILLISIBLE|ECHEC_IMAGE)/;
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
// Appele par Postmill, pas par ce script. Nom servi par la HTTPRoute agentgateway-llm (agentgateway/http-route.yaml),
// vers le pod agentgateway. Sortie admise par networkpolicy.yaml, deja sur main (Gateway interne 443 et pod
// agentgateway 4000) ; identite `postmill` : cle stricte, text/fast et text/strong, budget. Verifie par tests/harness/agentgateway-llm-route-test.sh.
const BASE_URL = 'https://llm.smadja.dev/v1';
const MODELS = { 'low-reasoning': 'text/fast', 'high-reasoning': 'text/strong', workflow: 'text/fast' };
const hash = (value) => crypto.createHash('sha256').update(value).digest('hex');
// Marque des lignes posees par ce script. Un utilisateur peut ecrire extraConfig dans ses reglages : la marque est
// donc signee avec ENCRYPTION_KEY, qu'il n'a pas, et liee a son organisation (une copie ne vaut rien ailleurs).
const sign = (organizationId, keyHash) => crypto.createHmac('sha256', process.env.ENCRYPTION_KEY)
  .update(`register-ai:${organizationId}:${keyHash}`).digest('hex');
const markOf = (row) => { // empreinte de la cle posee, ou null si la marque manque ou est fausse
  const { kubeOpsKeySha256: keyHash, kubeOpsSignature: signature } = json(row.extraConfig);
  return keyHash && signature === sign(row.organizationId, keyHash) ? keyHash : null;
};
const json = (text) => { try { return JSON.parse(text) || {}; } catch { return {}; } };

// Seulement pour la ligne marquee, inchangee et principale : Postmill genere l'image avec le fournisseur IA
// principal, un autre paierait avec sa propre cle. Un media configure a la main garde la place, et un defaut deja
// enregistre n'est jamais remplace.
async function imageDefault(tx, organizationId) {
  if (await tx.mediaProviderConfig.findFirst({ where: { organizationId, enabled: true } })) return;
  await tx.orgDefaultModel.createMany({
    data: [{ organizationId, domain: 'media', category: 'text-to-image', providerId: IDENTIFIER, version: 'v1',
      model: 'chatgpt-image-latest' }],
    skipDuplicates: true,
  });
}

async function register(apiKey) {
  const prisma = new PrismaClient();
  const credentials = () => AuthService.fixedEncryption(JSON.stringify({ apiKey, baseURL: BASE_URL }));
  try {
    // Cette cle paie les modeles du homelab : jamais pour l'organisation d'un client. Celle qui l'a deja recue,
    // sinon la seule qui existe, si elle est nee avec le premier compte de l'installation (l'inscription cree les deux
    // ensemble). Une organisation plus recente, restee seule apres la suppression de la premiere, est refusee.
    const marked = (await prisma.aIOrgProviderConfig.findMany({ where: { identifier: IDENTIFIER } }))
      .find(markOf);
    const orgs = await prisma.organization.findMany({ take: 2, select: { id: true, createdAt: true } });
    if (!orgs.length) return 'SANS_ORGANISATION';
    if (!marked && orgs.length > 1) return 'PLUSIEURS_ORGANISATIONS';
    if (!marked) {
      const first = await prisma.user.findFirst({ orderBy: { createdAt: 'asc' }, select: { createdAt: true } });
      if (!first || Math.abs(orgs[0].createdAt - first.createdAt) > 60000) return 'ORGANISATION_NON_RECONNUE';
    }
    const organizationId = marked ? marked.organizationId : orgs[0].id;
    const extraConfig = JSON.stringify({
      kubeOpsKeySha256: hash(apiKey), kubeOpsSignature: sign(organizationId, hash(apiKey)),
    });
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
        // Seul fournisseur principal : sans ces lignes, Postmill demande le modele « default », refuse par la passerelle.
        // Un choix deja enregistre est garde si son fournisseur sert encore ; sinon il est mort et remplace.
        const enabled = await tx.aIOrgProviderConfig.findMany({
          where: { organizationId, enabled: true, identifier: { not: IDENTIFIER } }, select: { identifier: true },
        });
        await tx.orgDefaultModel.deleteMany({
          where: {
            organizationId, domain: 'ai', category: { in: Object.keys(MODELS) },
            providerId: { notIn: enabled.map((row) => row.identifier) },
          },
        });
        await tx.orgDefaultModel.createMany({
          data: Object.entries(MODELS).map(([category, model]) => ({
            organizationId, domain: 'ai', category, providerId: IDENTIFIER, version: 'v1', model,
          })),
          skipDuplicates: true,
        });
        await imageDefault(tx, organizationId);
        return 'AJOUTE_PRINCIPAL';
      }
      for (const row of rows) {
        const mark = markOf(row);
        if (!mark) continue;
        let stored;
        try { stored = json(AuthService.fixedDecryption(row.credentials)); } catch { return 'ILLISIBLE'; }
        if (stored.baseURL !== BASE_URL || !stored.apiKey || hash(stored.apiKey) !== mark) break;
        if (row.enabled && row.isActive) await imageDefault(tx, organizationId);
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
