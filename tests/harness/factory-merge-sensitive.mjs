// PLT-1064 : sujets sensibles jugés sur le contenu du merge. Un cas retenu et un cas ordinaire par sujet, au moins.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import test from "node:test";
import { sensitive } from "../../scripts/optio/factory-merge-sensitive.mjs";

const APP = "k8s/applications/tools/demo";
const doc = (apiVersion, kind, rest = "", name = "demo") => `apiVersion: ${apiVersion}\nkind: ${kind}\nmetadata:\n  name: ${name}\n${rest}`;
const edit = (filename, before, after) => ({ filename, before, after, added: before === undefined, removed: after === undefined, additions: 1, deletions: 0 });
const manifest = (before, after, filename = `${APP}/app.yaml`) => sensitive([edit(filename, before, after)]);
const deploy = ({ image = "ghcr.io/x/demo:1.0", spec = "", env = "LOG_LEVEL", value = "info", cpu = "100m" } = {}) => doc("apps/v1", "Deployment",
  `spec:\n  template:\n    spec:\n      containers:\n        - name: demo\n          image: ${image}\n          resources: {requests: {cpu: ${cpu}}}\n          env: [{name: ${env}, value: "${value}"}]\n${spec}`);
const config = (text) => doc("v1", "ConfigMap", `data:\n  mode: ${text}\n`);
const kust = (rest) => `apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\n${rest}`;

test("parseur embarqué : js-yaml du fichier de verrouillage, non modifié", () => {
  const source = fs.readFileSync(new URL("../../scripts/optio/factory-merge-yaml.cjs", import.meta.url), "utf8");
  const lock = JSON.parse(fs.readFileSync(new URL("../../package-lock.json", import.meta.url), "utf8"));
  assert.match(source, new RegExp(`^/\\*! js-yaml ${lock.packages["node_modules/js-yaml"].version.replaceAll(".", "\\.")},`));
  assert.equal(crypto.createHash("sha256").update(source.slice(source.indexOf("\n") + 1)).digest("hex"), "51ab4b7f187cc9b410a061a2e28d5800cac6b43a69d4a5fa8f6ce6f02b2f83a1");
});

test("ordinaire : version d'image, ressources, variable courante, documentation, tests", () => {
  for (const change of [{ image: `ghcr.io/x/demo:1.1@sha256:${"a".repeat(64)}` }, { cpu: "200m" }, { value: "debug" }]) assert.deepEqual(manifest(deploy(), deploy(change)), []);
  assert.deepEqual(manifest(config("a"), config("b")), []);
  assert.deepEqual(manifest(deploy(), `# note\n${deploy()}`), []);
  assert.deepEqual(manifest("image: {tag: '1'}\nreplicas: 1\n", "image: {tag: '2'}\nreplicas: 2\n", `${APP}/values.yaml`), []);
  assert.deepEqual(sensitive([edit("docs/architecture/note.md", "a", "b"), edit("tests/harness/demo-test.sh", "a", "b"), edit("scripts/check-bash-tests.list", "a", "b")]), []);
});

// Sujet : [cas retenus], chacun [avant, après, fichier]. Le cas ordinaire voisin touche le même genre d'objet.
const cases = {
  acces: { held: [
    [undefined, doc("rbac.authorization.k8s.io/v1", "Role")], [undefined, doc("rbac.authorization.k8s.io/v1", "ClusterRoleBinding")],
    [doc("external-secrets.io/v1", "ExternalSecret", "spec: {a: 1}\n"), doc("external-secrets.io/v1", "ExternalSecret", "spec: {a: 2}\n")],
    [undefined, doc("external-secrets.io/v1", "ClusterSecretStore")], [undefined, doc("cilium.io/v2", "CiliumNetworkPolicy")],
    [undefined, doc("networking.k8s.io/v1", "NetworkPolicy")], [undefined, doc("v1", "Namespace")], [undefined, doc("v1", "ServiceAccount")],
    [deploy(), deploy({ env: "API_TOKEN" })], [deploy(), deploy({ spec: "      hostNetwork: true\n" })],
    [deploy(), deploy({ spec: "      serviceAccountName: other\n" })], [deploy(), deploy({ spec: "      securityContext: {runAsUser: 0}\n" })],
  ], ordinary: [deploy(), deploy({ env: "LOG_FORMAT" })] },
  donnees: { held: [
    [doc("v1", "PersistentVolumeClaim"), undefined], [doc("v1", "PersistentVolumeClaim", "spec: {a: 1}\n"), doc("v1", "PersistentVolumeClaim", "spec: {a: 2}\n")],
    [`${deploy()}---\n${doc("postgresql.cnpg.io/v1", "Cluster")}`, deploy()], [`${deploy()}---\n${doc("batch/v1", "CronJob")}`, deploy()],
    [undefined, doc("velero.io/v1", "Schedule")], [deploy(), deploy({ spec: "      volumes: [{name: data, emptyDir: {}}]\n" })],
    [doc("batch/v1", "CronJob", "spec: {suspend: false}\n", "demo-job"), doc("batch/v1", "CronJob", "spec: {suspend: true}\n", "demo-job")],
    [kust("resources: [a.yaml, b.yaml]\n"), kust("resources: [a.yaml]\n"), `${APP}/kustomization.yaml`],
  ], ordinary: [doc("batch/v1", "CronJob", "spec: {schedule: '0 1 * * *'}\n"), doc("batch/v1", "CronJob", "spec: {schedule: '0 2 * * *'}\n")] },
  exposition: { held: [
    [undefined, doc("gateway.networking.k8s.io/v1", "HTTPRoute")], [undefined, doc("networking.k8s.io/v1", "Ingress")], [undefined, doc("gateway.networking.k8s.io/v1", "Gateway")],
    [doc("v1", "Service", "spec: {type: ClusterIP}\n"), doc("v1", "Service", "spec: {type: LoadBalancer}\n")],
    ["ingress: {enabled: false}\n", "ingress: {enabled: true}\n", `${APP}/values.yaml`], [config("a"), config("https://demo.example/public")],
  ], ordinary: [doc("v1", "Service", "spec: {ports: [{port: 80}]}\n"), doc("v1", "Service", "spec: {ports: [{port: 81}]}\n")] },
  depenses: { held: [
    [undefined, doc("v1", "ResourceQuota")], [undefined, doc("v1", "LimitRange")], [deploy(), deploy({ env: "MONTHLY_BUDGET", value: "50" })],
    [deploy(), deploy({ value: "openrouter/large" })],
  ], ordinary: [deploy(), deploy({ cpu: "250m" })] },
  factory: { held: [
    [undefined, doc("argoproj.io/v1alpha1", "Application")], [undefined, doc("argoproj.io/v1alpha1", "AppProject")], [undefined, doc("kyverno.io/v1", "ClusterPolicy")],
    [undefined, doc("admissionregistration.k8s.io/v1", "ValidatingWebhookConfiguration")], ["a: 1\n", "a: 2\n", `${APP}/app-test.yaml`], ["a: 1\n", "a: 2\n", `${APP}/argocd-app.yaml`],
    ["a", "b", "scripts/demo.sh"], ["a", "b", "mise.toml"], ["a", "b", "policy/baseline.tsv"], ["a", undefined, "tests/harness/demo-test.sh"],
  ], ordinary: ["a", "b", "tests/harness/demo-test.sh"] },
  doute: { held: [
    [undefined, doc("example.org/v1", "Unknown")], [undefined, doc("serving.example.org/v1", "Service")], [undefined, "apiVersion: v1\nkind: List\nitems: []\n"],
    [deploy(), deploy({ image: "docker.io/other/demo:1.0" })], ["image: {repository: a}\n", "image: {repository: b}\n", `${APP}/values.yaml`],
    [config("|\n    a\n    b"), config("|\n    a\n    c")], ["a", "b", `${APP}/settings.conf`], ["a", "b", `${APP}/PROMPT.md`],
    [kust("images: [{name: a, newTag: '1'}]\n"), kust("images: [{name: a, newName: b}]\n"), `${APP}/kustomization.yaml`],
    [kust("helmCharts: [{name: a, version: '1'}]\n"), kust("helmCharts: [{name: a, version: '2'}]\n"), `${APP}/kustomization.yaml`],
    [kust("resources: [a.yaml]\n"), kust("resources: [a.yaml, dormant.yaml]\n"), `${APP}/kustomization.yaml`],
    [kust("resources: [a.yaml]\n"), kust("resources: [a.yaml, 'https://example.org/x.yaml']\n"), `${APP}/kustomization.yaml`],
    ["resources: [a.yaml]\n", "resources: [a.yaml, dormant.yaml]\n", `${APP}/kustomization.yaml`], // `kind` facultatif
  ], ordinary: [kust("images: [{name: a, newTag: '1'}]\n"), kust("images: [{name: a, newTag: '2'}]\n"), `${APP}/kustomization.yaml`] },
  illisible: { held: [
    [undefined, "a: [\n"], [undefined, "a: 1\na: 2\n"], [undefined, "- a\n"], [undefined, "a: !custom b\n"], [undefined, "a: \uFFFD\n"], [undefined, "kind: Deployment\n"],
    [undefined, "apiVersion: apps/v1\nkind: [Deployment]\n"], [undefined, `${config("a")}---\n${config("b")}`],
    [undefined, `a0: &a0 [x,x,x,x,x,x,x,x]\n${[1, 2, 3, 4, 5, 6].map((i) => `a${i}: &a${i} [${Array(8).fill(`*a${i - 1}`)}]\n`).join("")}`],
  ], ordinary: [config("a"), config("b")] },
};
for (const [subject, { held, ordinary }] of Object.entries(cases)) {
  test(`${subject} : cas retenus, et un cas ordinaire voisin`, () => {
    held.forEach(([before, after, name], i) => assert.ok(manifest(before, after, name).includes(subject), `${subject} ${i} : ${manifest(before, after, name)}`));
    assert.deepEqual(manifest(...ordinary), []);
  });
}

test("alias imbriqués : refusés avant toute comparaison, quel que soit le type", () => {
  const nested = `a0: &a0 [x,x,x,x,x,x,x,x]\n${[1, 2, 3, 4, 5, 6].map((i) => `a${i}: &a${i} [${Array(8).fill(`*a${i - 1}`)}]\n`).join("")}`;
  assert.deepEqual(manifest(undefined, doc("gateway.networking.k8s.io/v1", "HTTPRoute", nested)), ["illisible"]);
});

test("l'écriture YAML ne change pas le jugement : ancre, échappement, valeur à la ligne, JSON, nom neutre", () => {
  const head = "apiVersion: rbac.authorization.k8s.io/v1\nmetadata: {name: demo}\n";
  for (const kind of ["kind: &x ClusterRole", 'kind: "Cluster\\x52ole"', "kind:\n  ClusterRole", "x: &k ClusterRole\nkind: *k", '"kind": ClusterRole', "kind: !!str ClusterRole"]) {
    assert.deepEqual(manifest(undefined, `${head}${kind}\n`), ["acces"], kind);
  }
  assert.deepEqual(manifest(undefined, JSON.stringify({ apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: { name: "x" } }), `${APP}/a.json`), ["acces"]);
});

test("un manifeste ajouté par la PR peut être enregistré ; le contenu absent retient ; un objet sensible inchangé ne retient pas", () => {
  const add = edit(`${APP}/kustomization.yaml`, kust("resources: [a.yaml]\n"), kust("resources: [a.yaml, b.yaml]\n"));
  assert.deepEqual(sensitive([add, edit(`${APP}/b.yaml`, undefined, config("a"))]), []);
  assert.deepEqual(sensitive([add, edit(`${APP}/b.yaml`, config("a"), config("b"))]), ["doute"]);
  assert.deepEqual(sensitive([{ filename: `${APP}/a.yaml`, removed: false }]), ["illisible"]);
  const route = doc("gateway.networking.k8s.io/v1", "HTTPRoute");
  assert.deepEqual(manifest(`${config("a")}---\n${route}`, `${config("b")}---\n${route}`), []);
});
