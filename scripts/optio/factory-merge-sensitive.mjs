// PLT-1064 : sujets sensibles d'une PR, jugés sur le contenu réel du merge (avant et après, factory-merge-git.mjs).
// Cinq sujets réservés à Paul : acces (secrets et accès), donnees (suppression), depenses, exposition, factory (règles).
// Liste d'autorisation : seul un changement reconnu comme ordinaire passe. Type, champ ou chemin inconnu = `doute` ;
// fichier absent, trop gros ou mal formé = `illisible`. Les deux retiennent la PR.
import { createRequire } from "node:module";
import { isDeepStrictEqual } from "node:util";

const yaml = createRequire(import.meta.url)("./factory-merge-yaml.cjs");
const MAX_LEAVES = 20_000; // borne le parcours d'alias YAML imbriqués

// Types courants, <groupe>/<kind> : leur contenu est jugé champ par champ. Tout autre type retient la PR.
const ORDINARY = new Set(["/ConfigMap", "/Service", "apps/Deployment", "apps/StatefulSet", "apps/DaemonSet", "batch/CronJob", "batch/Job",
  "policy/PodDisruptionBudget", "autoscaling/HorizontalPodAutoscaler", "autoscaling.k8s.io/VerticalPodAutoscaler", "keda.sh/ScaledObject",
  "monitoring.coreos.com/ServiceMonitor", "monitoring.coreos.com/PodMonitor", "monitoring.coreos.com/PrometheusRule"]);

// Sujet d'un type non ordinaire, d'un nom, d'un champ ou d'un texte changé. Le premier motif trouvé nomme le sujet.
const WORDS = [
  ["donnees", /persist|volume|storage|backup|sauvegarde|retention|restor|prune|reclaim|delet|remove|purge|truncate|\bdrop\b|\brm\b|wipe|databas|postgres|cnpg|mysql|mariadb|redis|sqlite|migrat|snapshot|bucket|objectstore|barman|velero|restic|kopia|longhorn|recurringjob|suspend|initdb|^(postgresql\.cnpg\.io|velero\.io)\//i],
  ["exposition", /ingress|(?<!open)route|gateway|host(?:name)?s?\b|domain|url\b|loadbalancer|nodeport|external-?(?:ip|name|traffic)|expos|listen|cors\b|tunnel|cloudflare|public|referencegrant|dns|l2announcement/i],
  ["depenses", /quota|budget|billing|spend|\bcosts?\b|llm|openai|anthropic|minimax|openrouter|limitrange|priorityclass/i],
  ["factory", /optio|factory|renovate|kyverno|(?<!network-?)polic(?:y|ies)|webhook|argocd|argoproj|appproject|applicationset|arc-|runner|hermes|sync-?options|sync-?wave|hook/i],
  ["acces", /secret|passw|token|credential|api-?_?key|private-?_?key|auth|oidc|oauth|\bsso\b|saml|rbac|role|service-?account|securit|privileg|capabilit|host(?:network|pid|ipc|path|port|alias|user)|run-?as|seccomp|apparmor|certificat|tls\b|ca-?bundle|network-?polic|admin|permission|namespace|env-?from|pull-?secret|exec\b|owner|grant|chmod|chown|insecure|kube-?config/i],
];
const subjectOf = (text) => WORDS.find(([, re]) => re.test(text))?.[0];

const isMap = (v) => v !== null && typeof v === "object" && !Array.isArray(v);

// Documents d'un fichier YAML ou JSON (JSON est du YAML). Lève une erreur au moindre doute.
function documents(text) {
  if (text === undefined || text.includes("\uFFFD") || text.includes("\0")) throw new Error("unreadable");
  const docs = yaml.loadAll(text).filter((doc) => doc !== null && doc !== undefined);
  if (!docs.every(isMap)) throw new Error("unreadable");
  docs.forEach((doc) => leaves(doc)); // borne la taille avant toute comparaison
  return docs;
}

// Feuilles d'un objet : chemin -> valeur. Un élément de liste nommé garde son nom : réordonner ne change rien, et le
// nom d'une variable d'environnement compte comme son champ. Deux éléments de même nom : illisible.
function leaves(value, at = [], out = new Map()) {
  if (out.size > MAX_LEAVES || at.length > 100) throw new Error("unreadable");
  const entries = Array.isArray(value)
    ? value.map((v, i) => [typeof v?.name === "string" ? `[${v.name}]` : `[${i}]`, v])
    : isMap(value) && !(value instanceof Date) ? Object.entries(value) : null;
  if (!entries || !entries.length) {
    const key = JSON.stringify(at);
    if (out.has(key)) throw new Error("unreadable");
    return out.set(key, value);
  }
  for (const [key, v] of entries) leaves(v, [...at, key], out);
  return out;
}

const lines = (value) => (value === undefined ? [] : String(value instanceof Object ? JSON.stringify(value) : value).split("\n"));
// Lignes ajoutées ou retirées d'une valeur : un long texte n'est jugé que sur ce qui change.
function changedLines(before, after) {
  const [a, b] = [lines(before), lines(after)];
  return [...b.filter((l) => !a.includes(l)), ...a.filter((l) => !b.includes(l))];
}

const repository = (image) => (typeof image === "string" ? image.replace(/@sha256:[0-9a-f]{64}$/, "").replace(/:[\w][\w.-]*$/, "") : null);

// Champs changés entre deux versions d'un même objet.
function judgeFields(before, after, add, code = true) {
  const [a, b] = [leaves(before ?? {}), leaves(after)];
  for (const key of new Set([...a.keys(), ...b.keys()])) {
    const [old, now] = [a.get(key), b.get(key)];
    if (a.has(key) === b.has(key) && isDeepStrictEqual(old, now)) continue;
    const at = JSON.parse(key);
    // Nouvelle version d'une même image : ordinaire. Autre dépôt d'image : doute.
    if (at.at(-1) === "image" && a.has(key) && repository(old) && b.has(key)) {
      if (repository(old) !== repository(now)) add("doute");
      continue;
    }
    // Commande, ou texte de plusieurs lignes (script, configuration embarquée) : l'effet ne se déduit pas du texte.
    if (code && (at.some((k) => ["command", "args"].includes(k)) || [old, now].some((v) => typeof v === "string" && v.trim().includes("\n")))) add("doute");
    if (["repository", "registry", "newName"].includes(at.at(-1))) add("doute");
    for (const text of [at.join("."), ...changedLines(old, now)]) {
      const subject = subjectOf(text);
      if (subject) add(subject);
    }
  }
}

// Une kustomization décide de ce qui est déployé : seuls passent une version d'image et l'ajout d'un manifeste local
// ajouté par la même PR, donc jugé en entier. Une entrée retirée supprime des objets du cluster.
function judgeKustomization(before, after, filename, created, add) {
  const strip = (doc) => ({ ...doc, resources: undefined, images: undefined });
  if (!before || !isDeepStrictEqual(strip(before), strip(after))) add("doute");
  const images = (doc) => (doc?.images ?? []).map(({ newTag, digest, ...rest }) => rest);
  if (!isDeepStrictEqual(images(before), images(after))) add("doute");
  const [old, now] = [before?.resources ?? [], after.resources ?? []];
  if (old.some((r) => !now.includes(r))) add("donnees");
  const dir = filename.slice(0, filename.lastIndexOf("/") + 1);
  if (now.some((r) => !old.includes(r) && !(typeof r === "string" && /^(?:\.\/)?[\w.-]+\.ya?ml$/.test(r) && created.has(dir + r.replace(/^\.\//, ""))))) add("doute");
}

const typeOf = (doc) => (typeof doc.kind === "string" && typeof doc.apiVersion === "string"
  ? `${doc.apiVersion.includes("/") ? doc.apiVersion.split("/")[0] : ""}/${doc.kind}` : null);
const identity = (doc) => JSON.stringify([typeOf(doc), doc.metadata?.namespace ?? null, doc.metadata?.name ?? null]);

function judgeManifest(file, created, add) {
  const [before, after] = [file.added ? [] : documents(file.before), file.removed ? [] : documents(file.after)];
  if (file.removed) return add("donnees");
  const [old, now] = [before, after].map((docs) => new Map(docs.map((doc) => [identity(doc), doc])));
  if (old.size !== before.length || now.size !== after.length) return add("illisible");
  for (const [id, doc] of old) if (!now.has(id)) add(subjectOf(typeOf(doc) ?? "") ?? "donnees");
  for (const [id, doc] of now) {
    const previous = old.get(id);
    if (isDeepStrictEqual(previous, doc)) continue;
    const type = typeOf(doc);
    // `kind` est facultatif dans une kustomization : le nom du fichier suffit.
    const kustomization = /(?:^|\/)kustomization\.ya?ml$/.test(file.filename);
    // Sans type : valeurs Helm ou configuration, jugées champ par champ. Un `kind` mal formé n'est pas « sans type ».
    if (kustomization && (type === null || type.startsWith("kustomize."))) judgeKustomization(previous, doc, file.filename, created, add);
    else if (type === null && ("kind" in doc || "apiVersion" in doc)) add("illisible");
    else if (type !== null && !ORDINARY.has(type)) add(subjectOf(type) ?? "doute");
    else {
      const named = subjectOf(`${doc.metadata?.namespace ?? ""} ${doc.metadata?.name ?? ""}`);
      if (named) add(named);
      judgeFields(previous, doc, add, type !== "monitoring.coreos.com/PrometheusRule");
    }
  }
}

// Listes de tests jouées par la CI : ajouter une ligne est ordinaire, en retirer une affaiblit un contrôle.
const TEST_LISTS = ["scripts/check-bash-tests.list", "scripts/check-bash-tests-ci.list"];

function judgeFile(file, created, add) {
  const name = file.filename;
  if (/^docs\/.+\.md$/.test(name) || /^k8s\/(?:.+\/)?README\.md$/.test(name) || /^[\w-]+\.md$/.test(name)) return;
  if (name.startsWith("tests/")) return file.removed ? add("factory") : undefined;
  if (TEST_LISTS.includes(name)) return file.removed || file.deletions !== 0 ? add("factory") : undefined;
  if (/^k8s\/.+\.(?:ya?ml|json)$/.test(name)) {
    // Descripteur d'application et exceptions de contrôle : ils règlent Argo CD et la porte.
    if (/(?:^|\/)(?:argocd-app|app-test)\.ya?ml$/.test(name)) return add("factory");
    // Le dossier compte ; le nom du fichier, non : son contenu est lu.
    const subject = subjectOf(name.slice("k8s/".length, name.lastIndexOf("/")));
    if (subject) add(subject);
    return judgeManifest(file, created, add);
  }
  // Scripts, outils, images de runner, politiques : ils font les contrôles ou agissent sur le cluster.
  add(subjectOf(name) ?? (/^(?:scripts|policy|bin|images)\/|^[^/]+$/.test(name) ? "factory" : "doute"));
}

// Sujets sensibles de l'ensemble des fichiers du merge ; liste vide = PR ordinaire.
export function sensitive(files) {
  const found = new Set();
  const created = new Set(files.filter((f) => f.added).map((f) => f.filename));
  for (const file of files) {
    try {
      judgeFile(file, created, (subject) => found.add(subject));
    } catch {
      found.add("illisible");
    }
  }
  return [...found].sort();
}
