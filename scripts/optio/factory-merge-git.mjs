// PLT-694 : résultat réel du merge, calculé dans le pod (git >= 2.38) au lieu du commit de test de GitHub, périmé
// dès que main avance. Dépôt nu neuf, sans gabarit ni hook, lecture anonyme sauf dépôt privé (gitEnv), aucune
// configuration système ou utilisateur : sans elle, un .gitattributes de la PR ne peut nommer aucun programme.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const SHA = /^[0-9a-f]{40}$/;
// Limite de fichiers de pr-gate.sh --strict, qui refuse au-delà : le contenu n'est alors pas lu.
const MAX_FILES = 15;

// Recouvrement : `main` a modifié, depuis la base de fusion, un fichier que la PR modifie. `--no-renames` : les deux
// chemins d'un renommage comptent. `git` rend la sortie et lève une erreur sur échec. Partagé avec la porte.
// Exception : ces deux listes, où presque chaque PR ajoute son test, quand les deux côtés n'y ont qu'ajouté des lignes.
const APPEND_ONLY = ["scripts/check-bash-tests.list", "scripts/check-bash-tests-ci.list"];
export function overlaps(git, main, head) {
  const appended = (from, to, name) => {
    const diff = (format) => git("diff-tree", "-r", "--no-renames", "--no-ext-diff", "--no-textconv", format, from, to, "--", name);
    return /^:100644 100644 \S+ \S+ M\t/.test(diff("--raw")) && /^\d+\t0\t/.test(diff("--numstat"));
  };
  const changed = (from, to) => git("diff-tree", "-r", "-z", "--name-only", "--no-renames", from, to).split("\0").filter(Boolean);
  return git("merge-base", "--all", main, head).trim().split("\n").some((base) => {
    const mine = new Set(changed(base, head));
    return changed(base, main).some((name) => mine.has(name) &&
      !(APPEND_ONLY.includes(name) && appended(base, head, name) && appended(base, main, name)));
  });
}

// Environnement de git. `token` (dépôt privé, PLT-639) : jeton d'installation du dépôt, en en-tête limité à
// https://github.com/ et passé par GIT_CONFIG_* (jamais en argument : visible dans la liste des processus), sans
// suivre de redirection. Aucun assistant d'identifiants ; un échec ne rend que `git_failed`.
export function gitEnv(home, token) {
  const env = { PATH: process.env.PATH, HOME: home, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null",
    GIT_ATTR_NOSYSTEM: "1", GIT_TERMINAL_PROMPT: "0" };
  if (token === undefined) return env;
  if (!/^[\w.-]+$/.test(String(token))) throw new Error("token_invalid");
  const basic = Buffer.from(`x-access-token:${token}`).toString("base64");
  return { ...env, GIT_CONFIG_COUNT: "3", GIT_CONFIG_KEY_0: "http.https://github.com/.extraheader",
    GIT_CONFIG_VALUE_0: `AUTHORIZATION: basic ${basic}`, GIT_CONFIG_KEY_1: "http.followRedirects", GIT_CONFIG_VALUE_1: "false",
    GIT_CONFIG_KEY_2: "credential.helper", GIT_CONFIG_VALUE_2: "" };
}

// null = conflit. Sinon les fichiers que le merge change dans main. `--no-renames` : un renommage apparaît comme
// suppression et ajout, donc les deux chemins sont jugés.
export function mergeTree({ remote, main, head, token }) {
  if (!SHA.test(main) || !SHA.test(head)) throw new Error("head_unreadable");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "factory-merge-git-"));
  const env = gitEnv(dir, token);
  const git = (...args) => spawnSync("git", ["--git-dir", path.join(dir, "repo"), "-c", "core.hooksPath=/dev/null", ...args],
    { env, encoding: "utf8", timeout: 60_000, maxBuffer: 16 * 1024 * 1024 });
  const read = (result) => {
    if (result.status !== 0) throw new Error("git_failed");
    return result.stdout;
  };
  try {
    read(git("init", "-q", "--bare", "--template="));
    read(git("fetch", "-q", "--no-tags", "--no-recurse-submodules", remote, main, head));
    const merged = git("merge-tree", "--write-tree", "--no-messages", main, head);
    if (merged.status === 1) return null;
    const tree = read(merged).split("\n")[0];
    const diff = (format) => {
      const out = read(git("diff-tree", "-r", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", format, main, tree));
      // Deux noms non UTF-8 se décodent pareil : la taille et le drapeau binaire de l'un iraient à l'autre.
      if (out.includes("\uFFFD")) throw new Error("path_not_utf8");
      return out.split("\0").filter(Boolean);
    };
    const sizes = new Map(diff("--numstat").map((line) => {
      const [additions, deletions, ...name] = line.split("\t");
      return [name.join("\t"), { additions, deletions }];
    }));
    const raw = diff("--raw"); // paires « :ancien nouveau oid oid statut », chemin
    const files = [];
    for (let i = 0; i < raw.length; i += 2) {
      // `baseMode` : mode du fichier dans main (000000 si ajouté).
      const [base, mode, oldId, newId, status] = raw[i].split(" ");
      const filename = raw[i + 1];
      const { additions, deletions } = sizes.get(filename);
      // `patch` d'un manifeste : fichier entier en contexte, pour que son contenu soit jugé, pas les seules lignes changées.
      const patch = raw.length / 2 <= MAX_FILES && /\.(ya?ml|json)$/i.test(filename) ? read(git("--literal-pathspecs", "diff-tree", "-r", "-p", "--no-commit-id", "--no-renames",
        "--no-ext-diff", "--no-textconv", "--no-color", "--unified=1000000", main, tree, "--", filename)) : undefined;
      // `before`, `after` : texte entier, pour juger le contenu (factory-merge-sensitive.mjs). Absent = illisible.
      const text = (id) => (patch === undefined || /^0+$/.test(id) ? undefined : read(git("cat-file", "blob", id)));
      files.push({ filename, removed: status === "D", added: status === "A", before: text(oldId), after: text(newId), mode, baseMode: base.slice(1), binary: additions === "-",
        additions: Number(additions) || 0, deletions: Number(deletions) || 0, ...(patch === undefined ? {} : { patch }) });
    }
    return { files, overlap: overlaps((...args) => read(git(...args)), main, head) };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
