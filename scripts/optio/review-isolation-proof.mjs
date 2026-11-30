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
// Usage :
//   node review-isolation-proof.mjs --review-task ID --tasks F --pods F --pvcs F --keys F --repo owner/nom
//        --now SECONDES [--policy F]
//   --tasks  tâches Optio du dépôt (tableau {id,title,prompt,state,containerId,createdAt,settings?}),
//            toutes, depuis avant la création du pod et de ses volumes
//   --pods   `kubectl get pods -n optio -o json` SANS valeurs d'environnement (env[].value retirées)
//   --pvcs   `kubectl get pvc -n optio -o json`
// Sortie : {"status":"PROVEN"|"NOT_PROVEN","pod","isolation","reasons":[...]} ; code 0 PROVEN,
//          1 NOT_PROVEN, 2 usage ou entrée illisible.
import fs from "node:fs";
import { parseTaskFile, verifyEnvelope } from "./role-envelope.mjs";

const DEFAULT_POLICY = {
  serviceAccount: "optio-agent",
  // Noms de variables qui donnent un accès en écriture hors du rôle : leur présence dans le pod de
  // revue est un secret partagé avec les workers du même espace et du même dépôt.
  forbiddenEnv: ["OPTIO_CREDENTIAL_SECRET", "OPTIO_GIT_CREDENTIAL_URL", "OPTIO_GIT_TASK_CREDENTIAL_URL", "GITHUB_TOKEN", "GH_TOKEN"],
  networkPolicy: "restricted",
  // Optio 0.26.4 donne à chaque exécution, dans son env d'exec (invisible dans la spec du pod), la clé
  // OPTIO_CREDENTIAL_SECRET de la portée {workspace, owner, dépôt} : la revue peut obtenir le même jeton
  // d'installation GitHub, en écriture, que le worker (git-access-env.ts:119, github-app-service.ts:118).
  // Vrai tant qu'Optio n'est pas corrigé ou que la revue ne tourne pas hors d'Optio.
  runWriteCredential: true,
};

function usage(message) {
  process.stderr.write(`review-isolation-proof: ${message}\n`);
  process.stdout.write(JSON.stringify({ status: "NOT_PROVEN", reasons: [{ code: "invalid_input", detail: message }] }) + "\n");
  process.exit(2);
}

function readJson(path, what) {
  try {
    return JSON.parse(fs.readFileSync(path, "utf8"));
  } catch {
    return usage(`unreadable ${what}: ${path}`);
  }
}

// Optio 0.26.4 renderTaskFile, sans ligne de source (le dispatcher n'en pose pas).
function taskFile(task) {
  return `# ${task.title}\n\n${task.prompt}\n\n---\n*Optio Task ID: ${task.id}*\n`;
}

// Enveloppe vérifiée d'une tâche, ou null (aucune, invalide, ou d'un autre rôle que celui demandé).
function envelopeOf(task, ctx) {
  try {
    const parsed = parseTaskFile(taskFile(task), task.id);
    return verifyEnvelope(parsed.line, { ...ctx, promptSha256: parsed.promptSha256 });
  } catch {
    return null;
  }
}

// Le nonce brut, sans vérification : sert seulement à compter les réutilisations.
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

export function prove({ reviewTaskId, tasks, pods, pvcs, keys, repo, now, policy = DEFAULT_POLICY }) {
  const reasons = [];
  const no = (code, detail) => reasons.push({ code, detail });
  const ctx = { keys, repository: repo, now };
  const review = tasks.find((task) => task.id === reviewTaskId);
  if (!review) return { status: "NOT_PROVEN", reasons: [{ code: "review_task_unknown", detail: reviewTaskId }] };

  const envelope = envelopeOf(review, ctx);
  if (!envelope || envelope.role !== "pr-reviewer") no("review_envelope", "enveloppe pr-reviewer signée absente ou invalide");
  if (policy.runWriteCredential !== false) {
    no("run_write_credential", "Optio 0.26.4 : la revue reçoit la clé de jeton GitHub en écriture du worker (même portée)");
  }
  if (review.state !== "completed") no("review_not_completed", `état ${review.state}`);
  if ((review.settings?.controllerAccess ?? "off") !== "off") no("controller_access", "la revue a un accès contrôleur Optio");

  // Registre des nonces : une enveloppe n'est valable que pour une seule tâche.
  if (envelope) {
    const reuse = tasks.filter((task) => rawNonce(task) === envelope.nonce).length;
    if (reuse !== 1) no("nonce_reused", `nonce présent sur ${reuse} tâches`);
  }

  const podName = String(review.containerId || "");
  const pod = (pods.items || []).find((item) => item.metadata?.name === podName);
  if (!pod) {
    no("pod_unknown", `pod ${podName || "<aucun>"} absent : spécification invérifiable`);
    return { status: "NOT_PROVEN", pod: podName || null, isolation: null, reasons };
  }
  const labels = pod.metadata.labels || {};
  const isolation = labels["optio.isolation"] || null;
  if (!isolation) no("isolation_label", "libellé optio.isolation absent");
  if (labels["optio.network-policy"] !== policy.networkPolicy) {
    no("network_policy", `optio.network-policy=${labels["optio.network-policy"]}, attendu ${policy.networkPolicy}`);
  }

  // Spécification du pod : jamais de valeur de secret en entrée, aucun jeton Kubernetes, aucun secret
  // d'écriture partagé.
  const containers = [...(pod.spec?.containers || []), ...(pod.spec?.initContainers || [])];
  if (containers.some((c) => (c.env || []).some((e) => Object.hasOwn(e, "value")))) {
    return usage("pods: env values present (strip .env[].value before calling)");
  }
  if (pod.spec?.automountServiceAccountToken !== false) no("sa_token", "automountServiceAccountToken n'est pas false");
  if (pod.spec?.serviceAccountName !== policy.serviceAccount) no("service_account", `SA ${pod.spec?.serviceAccountName}`);
  if (pod.spec?.shareProcessNamespace === true) no("share_pid", "shareProcessNamespace");
  if ((pod.spec?.volumes || []).some((v) => v.hostPath)) no("host_path", "volume hostPath");
  const envNames = new Set(containers.flatMap((c) => [...(c.env || []).map((e) => e.name),
    ...(c.envFrom || []).map((e) => `envFrom:${e.secretRef?.name || e.configMapRef?.name || "?"}`)]));
  for (const name of policy.forbiddenEnv) if (envNames.has(name)) no("shared_write_secret", `variable ${name} dans le pod de revue`);

  // Historique : toutes les tâches qui ont pu tourner sur ce pod ou ses volumes doivent être listées.
  const oldest = tasks.map((task) => task.createdAt).filter(Boolean).sort()[0];
  const claims = (pod.spec?.volumes || []).map((v) => v.persistentVolumeClaim?.claimName).filter(Boolean);
  const starts = [pod.metadata.creationTimestamp];
  for (const claim of claims) {
    const pvc = (pvcs.items || []).find((item) => item.metadata?.name === claim);
    if (!pvc) no("pvc_unknown", `PVC ${claim} absente : historique invérifiable`);
    else starts.push(pvc.metadata.creationTimestamp);
  }
  if (!oldest || starts.some((start) => !start || start < oldest)) {
    no("history_not_covered", "le pod ou ses volumes sont plus anciens que la plus vieille tâche listée");
  }

  // Le pod (même StatefulSet, toutes répliques) n'a jamais exécuté que des revues signées.
  const set = podName.replace(/-[0-9]+$/, "");
  const sameSet = (name) => typeof name === "string" && name.replace(/-[0-9]+$/, "") === set;
  for (const task of tasks.filter((t) => sameSet(t.containerId))) {
    const other = envelopeOf(task, { ...ctx, now: Math.floor(Date.parse(task.createdAt) / 1000) || now });
    if (!other || other.role !== "pr-reviewer") no("shared_with_non_review", `tâche ${task.id} (${task.title}) sur le même pod`);
    if ((task.settings?.controllerAccess ?? "off") !== "off") no("controller_access", `tâche ${task.id} avec accès contrôleur`);
  }
  // Aucune autre tâche n'a la même clé d'isolation sous un autre nom de pod.
  for (const other of (pods.items || [])) {
    if (other.metadata?.labels?.["optio.isolation"] === isolation && !sameSet(other.metadata.name)) {
      no("isolation_shared", `pod ${other.metadata.name} porte la même clé d'isolation`);
    }
  }

  return { status: reasons.length === 0 ? "PROVEN" : "NOT_PROVEN", pod: podName, isolation, reasons };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const opt = {};
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i += 2) {
    if (!argv[i].startsWith("--") || argv[i + 1] === undefined) usage("bad arguments");
    opt[argv[i].slice(2)] = argv[i + 1];
  }
  for (const name of ["review-task", "tasks", "pods", "pvcs", "keys", "repo", "now"]) if (!opt[name]) usage(`--${name} required`);
  if (!/^[0-9]+$/.test(opt.now)) usage("--now must be Unix seconds");
  const tasks = readJson(opt.tasks, "tasks");
  if (!Array.isArray(tasks)) usage("tasks: array expected");
  const result = prove({
    reviewTaskId: opt["review-task"], tasks, pods: readJson(opt.pods, "pods"), pvcs: readJson(opt.pvcs, "pvcs"),
    keys: readJson(opt.keys, "keys"), repo: opt.repo, now: Number(opt.now),
    policy: opt.policy ? readJson(opt.policy, "policy") : DEFAULT_POLICY,
  });
  process.stdout.write(JSON.stringify(result) + "\n");
  process.exit(result.status === "PROVEN" ? 0 : 1);
}
