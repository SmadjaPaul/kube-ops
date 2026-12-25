// PLT-1084 : images de Postmill v2.0.0 par la passerelle. A retirer quand l'amont le permet.
// AGPL-3.0, fichier modifie par nous le 25/12/2026.
// Le fournisseur « OpenAI Compatible » ne declare aucune categorie media, et le media « OpenAI » a son adresse en
// dur : generer une image echoue (« No default configured for category: text-to-image »). Seule la categorie
// text-to-image est ajoutee. Sans adaptateur media, Postmill passe alors par ce fournisseur IA, donc par son
// adresse de base et sa cle.
// Usage : node patch-images.cjs <metadata.js compile> <sortie>
// Texte introuvable (image montee de version) : copie sans changement, journal et essai CI le signalent.
const fs = require('node:fs');
const lignes = (...l) => l.join('\n');
const paires = [
  [lignes('"domains": [', '        "ai"', '    ],'), lignes('"domains": [', '        "ai",', '        "media"', '    ],')],
  ['"mediaCategories": []', lignes('"mediaCategories": [', '        "text-to-image"', '    ]')],
];
const [src, dst] = process.argv.slice(2);
let code = fs.readFileSync(src, 'utf8');
const trouve = code.includes('"id": "openai-compatible"') && paires.every(([avant]) => code.split(avant).length === 2);
if (trouve) for (const [avant, apres] of paires) code = code.replace(avant, () => apres);
fs.writeFileSync(dst, code);
console.log(`PATCH_IMAGES=${trouve ? 'applique' : 'ECHEC : code change, images non disponibles (copie sans changement)'}`);
