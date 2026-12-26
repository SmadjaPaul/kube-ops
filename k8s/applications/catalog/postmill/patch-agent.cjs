// PLT-1084 : agent de Postmill v2.0.0 par la passerelle. A retirer quand l'amont le corrige.
// AGPL-3.0, fichier modifie par nous le 26/12/2026.
// Le fournisseur « OpenAI Compatible » parle l'API Responses en mode stocke : au 2e appel, l'appel d'outil part en
// simple renvoi (item_reference) vers une memoire que la passerelle n'a pas, et MiniMax refuse le resultat orphelin
// (erreur 2013). On passe par /v1/chat/completions, ou l'historique complet part a chaque appel. store: false ne
// suffit pas : la passerelle perd alors les reponses precedentes de l'assistant.
// Usage : node patch-agent.cjs <ai.adapter.js compile> <sortie>
// Texte introuvable (image montee de version) : copie sans changement, journal et essai CI le signalent.
const fs = require('node:fs');
const avant = "'hub', { requireBaseURL: true });";
const ajout = 'adapter.createLanguageModel = (creds, modelId) => adapter._getProvider(creds).chat(modelId);';
const [src, dst] = process.argv.slice(2);
let code = fs.readFileSync(src, 'utf8');
const trouve = code.includes("'openai-compatible'") && code.split(avant).length === 2;
if (trouve) code = code.replace(avant, () => `${avant}\n${ajout}`);
fs.writeFileSync(dst, code);
console.log(`PATCH_AGENT=${trouve ? 'applique' : 'ECHEC : code change, agent non corrige (copie sans changement)'}`);
