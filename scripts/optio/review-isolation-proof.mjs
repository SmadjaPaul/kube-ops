#!/usr/bin/env node
// PLT-676 : preuve RUNTIME d'isolation d'une tâche de revue Optio (docs/operations/optio-pi-isolation.md).
//
// Une signature d'enveloppe prouve que le dispatcher a créé une revue ; elle ne prouve pas que la ligne
// de verdict des journaux vient de cette revue. Optio 0.26.4 exécute les tâches d'une même clé
// d'isolation dans un pod partagé (même UID, mêmes fichiers) : une tâche d'écriture voisine peut écrire
// dans /home/agent/optio/runs/<id>/output.ndjson de la revue. Ce script juge, sur des lectures fournies
// (aucun appel réseau, aucune valeur de secret), si la revue a tourné dans un pod qui n'a jamais exécuté
// que des revues signées. Tout doute rend NOT_PROVEN.
//
// Avec Optio 0.26.4, la ligne de commande rend toujours NOT_PROVEN : la revue reçoit la clé de jeton
// GitHub en écriture du worker, et la liste des tâches d'Optio n'a ni total ni garantie contre la
// suppression. La politique n'est pas réglable en ligne de commande : elle ne peut pas être désarmée.
//
// Usage :
//   node review-isolation-proof.mjs --review-task ID --tasks F --pods F --pvcs F --keys F --repo owner/nom --now SECONDES
//   --tasks  tâches Optio du dépôt (tableau {id,title,prompt,state,containerId,createdAt,startedAt,settings?})
//   --pods   RÉSUMÉ des pods, produit dans le même tube que la lecture (aucune valeur d'environnement) :
//            voir docs/operations/optio-pi-isolation.md ; tout autre champ est refusé
//   --pvcs   {"items":[{"name","creationTimestamp"}]}
// Sortie : {"status":"PROVEN"|"NOT_PROVEN","pod","isolation","reasons":[...]} ; code 0 PROVEN,
//          1 NOT_PROVEN, 2 usage ou entrée illisible.
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { parseTaskFile, verifyEnvelope } from "./role-envelope.mjs";

export const OPTIO_0264_POLICY = Object.freeze({
  serviceAccount: "optio-agent",
  networkPolicy: "restricted",
  // Optio 0.26.4 écrit OPTIO_CREDENTIAL_SECRET en valeur littérale dans la spécification du pod
  // (repoPodEnv, POD_ENV_KEYS) et dans l'env de chaque exécution : clé HMAC de la portée {workspace,
  // owner, dépôt}, la même pour la revue et le worker. Elle donne le même jeton d'installation GitHub,
  // en écriture (git-access-env.ts:109-121, github-app-service.ts:108-118). Quand la tâche a un owner,
  // Optio sert d'abord le jeton OAuth de l'utilisateur ou un PAT (github-token-service.ts:33-90).
  runWriteCredential: true,
  // La liste /api/tasks n'a pas de total et une tâche peut être supprimée : l'historique d'un pod n'est
  // jamais prouvé complet.
  taskListComplete: false,
  forbiddenEnv: ["OPTIO_CREDENTIAL_SECRET", "OPTIO_GIT_CREDENTIAL_URL", "OPTIO_GIT_TASK_CREDENTIAL_URL", "GITHUB_TOKEN", "GH_TOKEN"],
});

const POD_KEYS = ["name", "creationTimestamp", "labels", "serviceAccountName", "automountServiceAccountToken",
  "shareProcessNamespace", "hostNetwork", "hostPID", "hostIPC", "volumes", "containers"];
const CONTAINER_KEYS = ["name", "kind", "env", "envFrom"];

function usage(message) {
  process.stderr.write("review-isolation-proof: " + message + "\n");
  process.stdout.write(JSON.stringify({ status: "NOT_PROVEN", reasons: [{ code: "invalid_input", detail: message }] }) + "\n");
  process.exit(2);
}

function readJson(path, what) {
  try {
    return JSON.parse(fs.readFileSync(path, "utf8"));
  } catch {
    return usage("unreadable " + what + ": " + path);
  }
}

const only = (object, keys) => object && typeof object === "object" && !Array.isArray(object) &&
  Object.keys(object).every((key) => keys.includes(key));

// Le résumé ne peut contenir aucune valeur : seuls des noms et des types passent.
export function checkPodSummary(pods) {
  if (!only(pods, ["items"]) || !Array.isArray(pods.items)) return false;
  return pods.items.every((pod) => only(pod, POD_KEYS) &&
    (pod.volumes || []).every((v) => only(v, ["name", "type", "claimName"])) &&
    (pod.containers || []).every((c) => only(c, CONTAINER_KEYS) &&
      (c.env || []).every((e) => only(e, ["name", "from"])) &&
      (c.envFrom || []).every((e) => only(e, ["secret", "configMap"]))));
}

function taskFile(task) {
  return "# " + task.title + "\n\n" + task.prompt + "\n\n---\n*Optio Task ID: " + task.id + "*\n";
}

function envelopeOf(task, ctx) {
  try {
    const parsed = parseTaskFile(taskFile(task), task.id);
    return verifyEnvelope(parsed.line, { ...ctx, promptSha256: parsed.promptSha256 });
  } catch {
    return null;
  }
}

function rawNonce(task) {
  const line = String(task.prompt || "").split("\n")[0];
  const match = /^FACTORY_ROLE_ENVELOPE=v1\.([A-Za-z0-9_-]+)\./.exec(line);
  if (!match) return null;
  try {
    return JSON.parse(Buffer.from(match[1], "base64url").toString("utf8")).nonce ?? null;
  } catch {
    return null;
  }
}

// Dates analysées, jamais comparées comme chaînes (formats et fuseaux variables) ; illisible : NaN.
const at = (value) => (typeof value === "string" ? Date.parse(value) : Number.NaN);

const NOT_STARTED = new Set(["pending", "queued", "waiting_on_deps"]);

export function prove({ reviewTaskId, tasks, pods, pvcs, keys, repo, now, policy = OPTIO_0264_POLICY }) {
  const reasons = [];
  const no = (code, detail) => reasons.push({ code, detail });
  const ctx = { keys, repository: repo, now };
  if (policy.runWriteCredential !== false) no("run_write_credential", "Optio 0.26.4 : la revue peut obtenir le jeton GitHub en écriture du worker");
  if (policy.taskListComplete !== true) no("task_list_unverifiable", "liste des tâches sans total ni garantie contre la suppression");
  const review = tasks.find((task) => task.id === reviewTaskId);
  if (!review) return { status: "NOT_PROVEN", reasons: [...reasons, { code: "review_task_unknown", detail: reviewTaskId }] };

  const envelope = envelopeOf(review, ctx);
  if (!envelope || envelope.role !== "pr-reviewer") no("review_envelope", "enveloppe pr-reviewer signée absente ou invalide");
  if (review.state !== "completed") no("review_not_completed", "état " + review.state);
  if ((review.settings?.controllerAccess ?? "off") !== "off") no("controller_access", "la revue a un accès contrôleur Optio");
  if (envelope) {
    const reuse = tasks.filter((task) => rawNonce(task) === envelope.nonce).length;
    if (reuse !== 1) no("nonce_reused", "nonce présent sur " + reuse + " tâches");
  }

  const podName = String(review.containerId || "");
  const pod = pods.items.find((item) => item.name === podName);
  if (!pod) {
    no("pod_unknown", "pod " + (podName || "<aucun>") + " absent : spécification invérifiable");
    return { status: "NOT_PROVEN", pod: podName || null, isolation: null, reasons };
  }
  const labels = pod.labels || {};
  const isolation = labels["optio.isolation"] || null;
  if (!isolation) no("isolation_label", "libellé optio.isolation absent");
  if (labels["optio.network-policy"] !== policy.networkPolicy) no("network_policy", "optio.network-policy=" + labels["optio.network-policy"]);
  // Le pod relu doit être celui où la revue a tourné : pas recréé depuis.
  // Un pod neuf est créé après la tâche mais avant son démarrage : la borne est startedAt, pas createdAt.
  // Optio remet startedAt et containerId à zéro quand il remet une tâche en file (task-service.ts:476-482) :
  // ils désignent la dernière exécution. Le publicateur n'accepte qu'un verdict daté après startedAt.
  const podAt = at(pod.creationTimestamp);
  const startAt = at(review.startedAt);
  if (!Number.isFinite(podAt) || !Number.isFinite(startAt) || podAt > startAt) {
    no("pod_recreated", "pod créé après le démarrage de la revue (ou démarrage inconnu) : ce n'est pas celui où elle a tourné");
  }
  if (pod.automountServiceAccountToken !== false) no("sa_token", "automountServiceAccountToken n'est pas false");
  if (pod.serviceAccountName !== policy.serviceAccount) no("service_account", "SA " + pod.serviceAccountName);
  if (pod.shareProcessNamespace === true || pod.hostNetwork === true || pod.hostPID === true || pod.hostIPC === true) {
    no("host_or_pid_shared", "espace de processus ou hôte partagé");
  }
  for (const volume of pod.volumes || []) {
    if (volume.type !== "persistentVolumeClaim" && volume.type !== "emptyDir") no("volume_type", "volume " + volume.name + " de type " + volume.type);
  }
  for (const container of pod.containers || []) {
    if (container.kind === "ephemeral") no("ephemeral_container", "conteneur éphémère " + container.name);
    if ((container.envFrom || []).length > 0) no("env_from", "envFrom dans " + container.name);
    for (const variable of container.env || []) {
      if (policy.forbiddenEnv.includes(variable.name)) no("shared_write_secret", "variable " + variable.name);
      if (variable.from === "secretKeyRef") no("env_secret", "variable " + variable.name + " lue d'un Secret");
    }
  }

  const created = tasks.map((task) => at(task.createdAt));
  const oldest = created.some((value) => !Number.isFinite(value)) ? Number.NaN : Math.min(...created);
  const claims = (pod.volumes || []).map((v) => v.claimName).filter(Boolean);
  const starts = [podAt];
  for (const claim of claims) {
    const pvc = (pvcs.items || []).find((item) => item.name === claim);
    if (!pvc) no("pvc_unknown", "PVC " + claim + " absente : historique invérifiable");
    else starts.push(at(pvc.creationTimestamp));
  }
  if (!Number.isFinite(oldest) || starts.some((start) => !Number.isFinite(start) || start < oldest)) no("history_not_covered", "pod ou volumes plus anciens que la plus vieille tâche listée");

  const set = podName.replace(/-[0-9]+$/, "");
  const sameSet = (name) => typeof name === "string" && name.replace(/-[0-9]+$/, "") === set;
  for (const task of tasks) {
    // Une tâche démarrée sans pod connu a pu tourner ici : l'historique n'est pas prouvé.
    if (!task.containerId && !NOT_STARTED.has(task.state)) no("task_without_pod", "tâche " + task.id + " sans containerId");
    if (!sameSet(task.containerId)) continue;
    const other = envelopeOf(task, { ...ctx, now: Math.floor(Date.parse(task.createdAt) / 1000) || now });
    if (!other || other.role !== "pr-reviewer") no("shared_with_non_review", "tâche " + task.id + " sur le même pod");
    if ((task.settings?.controllerAccess ?? "off") !== "off") no("controller_access", "tâche " + task.id + " avec accès contrôleur");
  }
  for (const other of pods.items) {
    if (other.labels?.["optio.isolation"] === isolation && !sameSet(other.name)) no("isolation_shared", "pod " + other.name + " a la même clé");
  }
  return { status: reasons.length === 0 ? "PROVEN" : "NOT_PROVEN", pod: podName, isolation, reasons };
}

function isMain() {
  try {
    return fs.realpathSync(process.argv[1] || "") === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  const opt = {};
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i += 2) {
    if (!argv[i].startsWith("--") || argv[i + 1] === undefined) usage("bad arguments");
    opt[argv[i].slice(2)] = argv[i + 1];
  }
  const allowed = ["review-task", "tasks", "pods", "pvcs", "keys", "repo", "now"];
  for (const name of Object.keys(opt)) if (!allowed.includes(name)) usage("unknown argument --" + name);
  for (const name of allowed) if (!opt[name]) usage("--" + name + " required");
  if (!/^[0-9]+$/.test(opt.now)) usage("--now must be Unix seconds");
  const tasks = readJson(opt.tasks, "tasks");
  const pods = readJson(opt.pods, "pods");
  if (!Array.isArray(tasks)) usage("tasks: array expected");
  if (!checkPodSummary(pods)) usage("pods: summary expected (names and types only, no values)");
  const result = prove({ reviewTaskId: opt["review-task"], tasks, pods, pvcs: readJson(opt.pvcs, "pvcs"),
    keys: readJson(opt.keys, "keys"), repo: opt.repo, now: Number(opt.now) });
  process.stdout.write(JSON.stringify(result) + "\n");
  process.exit(result.status === "PROVEN" ? 0 : 1);
}
