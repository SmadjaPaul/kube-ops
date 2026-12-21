// PLT-683 : fonctions pures partagées par review-runner.mjs et review-runner-io.mjs (module sans top-level await,
// pour éviter un import circulaire).
import crypto from "node:crypto";
const sha256 = (value) => crypto.createHash("sha256").update(value, "utf8").digest("hex");

// Nom du Job de revue : identique à review-job-render.sh. Verrou de déduplication : un seul Job par
// (dépôt, PR, tête), le serveur répond 409 à toute seconde création, d'où qu'elle vienne (CronJob ou Job manuel).
export function reviewJobName(repo, number, head) {
  return `review-${number}-${String(head).slice(0, 12)}-${sha256(String(repo).toLowerCase()).slice(0, 8)}`;
}

// Checks verts avant une revue. Même exception que factory-merge : un run annulé (concurrence) ne juge rien
// si un run plus récent du même nom, de la même App, sur la même tête, a réussi. Un annulé seul, un échec ou
// un run en cours bloquent ; une liste vide ou incomplète aussi.
export function checksGreen(checks, head) {
  const runs = checks?.check_runs;
  if (!Array.isArray(runs) || runs.length === 0 || checks.total_count !== runs.length) return false;
  const superseded = (run) => run.status === "completed" && run.conclusion === "cancelled" && run.app?.id != null &&
    runs.some((other) => other.id > run.id && other.name === run.name && other.app?.id === run.app.id &&
      other.head_sha === head && other.status === "completed" && other.conclusion === "success");
  return runs.every((run) => (run.status === "completed" && ["success", "neutral", "skipped"].includes(run.conclusion)) ||
    superseded(run));
}

// Auteurs et préfixes de branche admis à la revue : les workers de la Factory (branche branch_prefix), plus la
// liste explicite `review_scope` de la politique (qualification du relecteur sur des PR existantes). La liste
// n'élargit que la revue : pi-merge.sh continue d'exiger un worker pour tout merge.
export function reviewScope(policy) {
  const extra = policy.review_scope || {};
  const authors = [...policy.workers, ...(extra.authors || [])].map((login) => String(login).toLowerCase());
  const prefixes = [policy.branch_prefix, ...(extra.branch_prefixes || [])].filter((p) => typeof p === "string" && p);
  return { authors: new Set(authors), prefixes };
}

// 5. Registre des revues approuvées, écrit par le runner seul après publication (ConfigMap
//    factory-review-registry de factory-review-control). Lu par le dispatcher (dispatch.sh --pi-merge-registry).
//    Format : tableau JSON, un objet par revue, champs tous obligatoires :
//    {repo (nom court), pr, head, base_sha, review_task_id, envelope_sha256, envelope_nonce, expires_at (ISO, Z)}.
export const REGISTRY_TTL_S = 6 * 3600;
export function registryEntry({ repo, number, head, mergeBase, jobName, envelope, now }) {
  const body = String(envelope).match(/^FACTORY_ROLE_ENVELOPE=v1\.([A-Za-z0-9_-]+)\./)?.[1];
  if (!body) throw new Error("envelope malformed");
  const nonce = JSON.parse(Buffer.from(body, "base64url").toString("utf8")).nonce;
  return { repo: String(repo).split("/").pop().toLowerCase(), pr: number, head, base_sha: mergeBase, review_task_id: jobName,
    envelope_sha256: sha256(envelope), envelope_nonce: nonce,
    expires_at: new Date((now + REGISTRY_TTL_S) * 1000).toISOString().replace(/\.\d{3}Z$/, "Z") };
}
// Fusion : retire les entrées expirées et l'ancienne entrée de la même (repo, PR, tête), ajoute la nouvelle.
export function mergeRegistry(entries, entry, now) {
  const live = (Array.isArray(entries) ? entries : []).filter((e) => Date.parse(e.expires_at) > now * 1000 &&
    !(e.repo === entry.repo && e.pr === entry.pr && e.head === entry.head));
  return [...live, entry];
}


// Dépôts relus par le runner : factory_merge "policy" ET dans scope_repos de la politique (dépôts où l'App relecteur est
// installée). Un dépôt sans installation (404) ne doit pas faire échouer tout le passage.
export function reviewableRepos(release, policy) {
  // Échec fermé : sans scope_repos (absent, mal typé), aucun dépôt n'est relu.
  const scope = new Set((Array.isArray(policy.scope_repos) ? policy.scope_repos : []).map((name) => String(name).toLowerCase()));
  return release.repos
    .filter((entry) => entry.factory_merge === "policy" && scope.has(entry.name.toLowerCase()))
    .map((entry) => `${release.owner}/${entry.name}`);
}
