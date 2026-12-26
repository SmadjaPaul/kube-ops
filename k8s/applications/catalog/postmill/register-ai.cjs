// PLT-1084 : enregistre dans Postmill v2.0.0 le fournisseur « OpenAI Compatible » (Agentgateway) avec
// la cle llm-postmill generee dans le cluster. Joue en initContainer, avec le chiffrement de l'image.
// Ne touche pas aux autres fournisseurs, ne remplace qu'un modele par defaut mort, et ne met a jour que la
// cle de la ligne qu'il a creee, tant que personne n'a change sa cle ou son adresse.
// Images : pose le defaut text-to-image s'il est absent (patch-images.cjs declare la categorie).
// PLT-1115 : pose la cle d'une personne declaree dans l'espace ou elle est seule membre. Chaque passage retire d'abord
// les lignes posees ailleurs par ce script (withdraw), puis pose (registerPersons). Il ne suit que ses propres lignes :
// une cle copiee ailleurs par la personne ne s'arrete que par revocation. La barriere est le quota, a la passerelle.
// Journal : un code, jamais une valeur. Sort toujours en 0 : Postmill doit demarrer. Avec --attente
// (conteneur register-ai-attente), sort en 1 si un nouvel essai peut reussir, et toujours si PERSONS_DIR est defini :
// le conteneur recommence, donc un changement d'espace est vu en 10 minutes environ.
const crypto = require('node:crypto');
const fs = require('node:fs');
const { createRequire } = require('node:module');

const DEFINITIF = /^(AJOUTE|INCHANGE|CLE_|REGLAGE_MANUEL|PLUSIEURS_ORGANISATIONS|ORGANISATION_NON_RECONNUE|ILLISIBLE|ECHEC_IMAGE)/;
let retry = false; // des personnes a controler, ou une base muette : nouvel essai avec --attente
const attente = process.argv.includes('--attente');
const journal = [];
// La boucle d'attente relance ce script : elle n'ecrit que si le resultat change. Etat en memoire (/dev/shm, inscriptible
// meme si la racine est en lecture seule), lie au demarrage du conteneur : un conteneur neuf ecrit toujours.
const ETAT = '/dev/shm/register-ai-attente';
const dejaEcrit = (text) => {
  try {
    const etat = `${fs.readFileSync('/proc/1/stat', 'utf8').split(' ')[21]}\n${text}`;
    if (fs.existsSync(ETAT) && fs.readFileSync(ETAT, 'utf8') === etat) return true;
    fs.writeFileSync(ETAT, etat);
  } catch { /* pas d'etat : on ecrit */ }
  return false;
};
const done = (code) => {
  const text = [...journal, `POSTMILL_IA=${code}`].join('\n');
  if (!attente || !dejaEcrit(text)) console.log(text);
  process.exit(attente && (retry || !DEFINITIF.test(code)) ? 1 : 0);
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
// Elle nomme aussi la personne : la marque d'une personne ne designe jamais l'espace de la cle du homelab.
const sign = (organizationId, keyHash, person) => crypto.createHmac('sha256', process.env.ENCRYPTION_KEY)
  .update(`register-ai:${person ? `${person}:` : ''}${organizationId}:${keyHash}`).digest('hex');
const markOf = (row, person) => { // empreinte de la cle posee, ou null si la marque manque ou est fausse
  const { kubeOpsKeySha256: keyHash, kubeOpsSignature: signature } = json(row.extraConfig);
  return keyHash && signature === sign(row.organizationId, keyHash, person) ? keyHash : null;
};
const ownerOf = (row) => { // personne dont ce script a pose la cle dans cette ligne, ou null
  const { kubeOpsPerson: person } = json(row.extraConfig);
  return person && markOf(row, person) ? person : null;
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
  try {
    // Cette cle paie les modeles du homelab : jamais pour l'organisation d'un client. Celle qui l'a deja recue,
    // sinon la seule qui existe, si elle est nee avec le premier compte de l'installation (l'inscription cree les deux
    // ensemble). Une organisation plus recente, restee seule apres la suppression de la premiere, est refusee.
    const marked = (await prisma.aIOrgProviderConfig.findMany({ where: { identifier: IDENTIFIER } }))
      .find((row) => markOf(row));
    const orgs = await prisma.organization.findMany({ take: 2, select: { id: true, createdAt: true } });
    if (!orgs.length) return 'SANS_ORGANISATION';
    if (!marked && orgs.length > 1) return 'PLUSIEURS_ORGANISATIONS';
    if (!marked) {
      const first = await prisma.user.findFirst({ orderBy: { createdAt: 'asc' }, select: { createdAt: true } });
      if (!first || Math.abs(orgs[0].createdAt - first.createdAt) > 60000) return 'ORGANISATION_NON_RECONNUE';
    }
    return await install(prisma, marked ? marked.organizationId : orgs[0].id, apiKey);
  } finally {
    await prisma.$disconnect();
  }
}

// PLT-1115. L'identifiant neutre est l'empreinte du `sub` qu'Authentik a donne a Postmill a la connexion
// (User.providerId) : ni nom ni e-mail ne servent. L'espace doit etre a cette personne seule ; sinon, aucune cle.
// L'identifiant declare est calcule sur le `uid` Authentik. uid = sub tant que le fournisseur OIDC est en hashed_user_id
// (apps-postmill.yaml, controle par agentgateway-personne-test.sh) ; sub = providerId : Postmill v2.0.0,
// generic/src/v1/auth.adapter.ts:227 (id: data.sub) et auth.service.ts:760. Un autre mode donne une autre valeur :
// PERSONNE_ABSENTE. Verification avant de declarer quelqu'un : docs/platform/acces-ia-par-personne.md.
const personOf = (sub) => `p-${hash(`ia-personne:${sub}`).slice(0, 12)}`;
async function spaceOf(prisma, person) { // { organizationId }, ou { code } si aucun espace ne convient
  const users = (await prisma.user.findMany({
    where: { providerName: 'GENERIC', providerId: { not: null }, activated: true },
    select: { providerId: true, organizations: { where: { disabled: false }, select: { organizationId: true } } },
  })).filter((user) => personOf(user.providerId) === person);
  if (users.length !== 1 || !users[0].organizations.length) return { code: 'PERSONNE_ABSENTE' };
  if (users[0].organizations.length > 1) return { code: 'ESPACE_MULTIPLE' };
  const [{ organizationId }] = users[0].organizations;
  if (await prisma.userOrganization.count({ where: { organizationId } }) !== 1) return { code: 'ESPACE_PARTAGE' };
  const rows = await prisma.aIOrgProviderConfig.findMany({ where: { organizationId, identifier: IDENTIFIER } });
  if (rows.some((row) => markOf(row))) return { code: 'ESPACE_DU_HOMELAB' };
  return { organizationId };
}

// Vide et desactive chaque ligne qui porte encore la cle posee pour une personne, hors de son espace ou si elle n'est
// plus declaree (`declared` vaut null quand on ne le sait pas). Postmill relit la ligne a chaque appel : effet immediat.
// Une cle saisie a la main dans cette ligne n'a pas l'empreinte signee : elle reste. Les modeles par defaut
// restent, car rien ne dit qui les a choisis : Postmill ignore ceux d'un fournisseur inactif. `kubeOpsEnabled` garde
// l'etat choisi par la personne.
async function withdraw(prisma, space, declared) {
  const rows = await prisma.aIOrgProviderConfig.findMany({ where: { identifier: IDENTIFIER, credentials: { not: null } } });
  for (const row of rows) {
    const person = ownerOf(row);
    if (!person) continue;
    if ((!declared || declared.has(person)) && (await space(person)).organizationId === row.organizationId) continue;
    let stored;
    try { stored = json(AuthService.fixedDecryption(row.credentials)); } catch { continue; } // Postmill ne la lit pas non plus
    if (!stored.apiKey || hash(stored.apiKey) !== markOf(row, person)) continue;
    const removed = await prisma.$transaction(async (tx) => {
      await lock(tx, row.organizationId);
      return change(tx, row, {
        credentials: null, enabled: false, isActive: false,
        extraConfig: JSON.stringify({ ...json(row.extraConfig), kubeOpsEnabled: row.enabled }),
      });
    });
    if (removed) journal.push(`POSTMILL_IA_RETRAIT=${person}`);
  }
}

// Un fichier par personne, nomme par son identifiant (Secret postmill-llm-personnes).
async function registerPersons(folder) {
  const names = folder && fs.existsSync(folder) ? fs.readdirSync(folder).filter((name) => !name.startsWith('.')) : [];
  // Une personne peut arriver, partir ou inviter quelqu'un a tout moment : --attente controle sans fin.
  if (folder) retry = true;
  if (folder && !names.length) journal.push('POSTMILL_IA_PERSONNE=aucune');
  const prisma = new PrismaClient();
  try {
    const spaces = new Map();
    const space = async (person) => {
      if (!spaces.has(person)) spaces.set(person, await spaceOf(prisma, person));
      return spaces.get(person);
    };
    try {
      // Dossier vide : le Secret (volume optionnel) n'est peut-etre pas encore copie ; personne n'est dit « plus declare ».
      await withdraw(prisma, space, folder && !names.length ? null : new Set(names));
    } catch (error) { // sans retrait sur, aucune pose
      retry = true;
      if (failure(error) !== 'BASE_NON_MIGREE') journal.push(`POSTMILL_IA_RETRAIT=${failure(error)}`);
      return;
    }
    for (const name of names.sort()) {
      let code = 'IDENTIFIANT_INVALIDE';
      try {
        const apiKey = fs.readFileSync(`${folder}/${name}`, 'utf8').trim();
        if (/^p-[0-9a-f]{12}$/.test(name) && apiKey) {
          const found = await space(name);
          code = found.code || await install(prisma, found.organizationId, apiKey, name);
        }
      } catch (error) { code = failure(error); }
      journal.push(`POSTMILL_IA_PERSONNE=${/^[\w-]+$/.test(name) ? name : 'invalide'}:${code}`);
    }
  } finally {
    await prisma.$disconnect();
  }
}

// Meme verrou que l'activation d'un fournisseur par Postmill (provider-activation.lock.ts).
const lock = (tx, organizationId) => tx.$queryRaw`SELECT "id" FROM "Organization" WHERE "id" = ${organizationId} FOR UPDATE`;
// Ecrit seulement si la cle n'a pas change depuis la lecture : une saisie faite au meme moment gagne.
const change = async (tx, row, data) =>
  (await tx.aIOrgProviderConfig.updateMany({ where: { id: row.id, credentials: row.credentials }, data })).count === 1;

// Pose ou met a jour la cle dans cette organisation, sans toucher a un reglage manuel.
async function install(prisma, organizationId, apiKey, person) {
    const credentials = () => AuthService.fixedEncryption(JSON.stringify({ apiKey, baseURL: BASE_URL }));
    const extraConfig = JSON.stringify({
      ...(person && { kubeOpsPerson: person }), kubeOpsKeySha256: hash(apiKey), kubeOpsSignature: sign(organizationId, hash(apiKey), person),
    });
    return prisma.$transaction(async (tx) => {
      await lock(tx, organizationId);
      const rows = await tx.aIOrgProviderConfig.findMany({ where: { organizationId, identifier: IDENTIFIER } });
      const emptied = rows.find((row) => row.credentials === null && markOf(row, person)); // videe par withdraw
      if (!rows.length || emptied) {
        const primary = !(await tx.aIOrgProviderConfig.findFirst({ where: { organizationId, isActive: true } }));
        // Ligne desactivee par la personne avant le retrait : elle le reste, sauf si elle l'a reactivee depuis.
        const enabled = !emptied || emptied.enabled || json(emptied.extraConfig).kubeOpsEnabled !== false;
        const data = { enabled, isActive: primary, credentials: credentials(), extraConfig };
        if (emptied && !await change(tx, emptied, data)) return 'MODIFIE_ENTRE_TEMPS';
        if (!emptied) {
          await tx.aIOrgProviderConfig.create({
            data: {
              organizationId, identifier: IDENTIFIER, version: 'v1', defaultModel: 'text/fast', reasoningModel: 'text/strong',
              ...data,
            },
          });
        }
        if (!primary) return 'AJOUTE';
        // Seul fournisseur principal : sans ces lignes, Postmill demande le modele « default », refuse par la passerelle.
        // Un choix deja enregistre est garde si son fournisseur sert encore ; sinon il est mort et remplace.
        // Sur une ligne videe puis reprise, les choix faits chez notre fournisseur sont encore bons : gardes.
        const alive = await tx.aIOrgProviderConfig.findMany({
          where: { organizationId, enabled: true, identifier: { not: IDENTIFIER } }, select: { identifier: true },
        });
        await tx.orgDefaultModel.deleteMany({
          where: {
            organizationId, domain: 'ai', category: { in: Object.keys(MODELS) },
            providerId: { notIn: [...alive.map((row) => row.identifier), ...(emptied ? [IDENTIFIER] : [])] },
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
        const mark = markOf(row, person);
        if (!mark) continue;
        let stored;
        try { stored = json(AuthService.fixedDecryption(row.credentials)); } catch { return 'ILLISIBLE'; }
        if (stored.baseURL !== BASE_URL || !stored.apiKey || hash(stored.apiKey) !== mark) break;
        // Au demarrage seulement : la boucle ne doit pas remettre sans cesse un defaut que quelqu'un a retire.
        if (!attente && row.enabled && row.isActive) await imageDefault(tx, organizationId);
        if (mark === hash(apiKey)) return 'INCHANGE';
        return await change(tx, row, { credentials: credentials(), extraConfig }) ? 'CLE_MISE_A_JOUR' : 'MODIFIE_ENTRE_TEMPS';
      }
      return 'REGLAGE_MANUEL';
    });
}

// Une base muette ne doit pas retenir le demarrage.
setTimeout(() => done('DELAI_DEPASSE'), 60000).unref();
const failure = (error) => {
  // P2021/P2022 : table ou colonne absente, la migration n'a pas encore tourne.
  const code = String(error?.code || error?.errorCode || '');
  return ['P2021', 'P2022'].includes(code) ? 'BASE_NON_MIGREE' : `ECHEC_${PRISMA_CODE.test(code) ? code : 'INCONNU'}`;
};
// La cle du homelab d'abord : son espace est marque avant toute cle de personne.
(async () => {
  const code = process.env.LLM_API_KEY ? await register(process.env.LLM_API_KEY).catch(failure) : 'CLE_ABSENTE';
  await registerPersons(process.env.PERSONS_DIR).catch(() => { retry = true; });
  done(code);
})();
