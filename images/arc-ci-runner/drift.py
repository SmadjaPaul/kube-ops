#!/usr/bin/env python3
"""Derive des versions d'outils : fichiers de version d'un depot contre l'image arc-ci-runner.

  drift.py --local DIR [--manifest /etc/arc-ci-runner/tools.json]
      Lit les fichiers de version de DIR (checkout d'un job), compare a l'image
      et ecrit « outil telecharge, absent de l'image » dans $GITHUB_STEP_SUMMARY.
      Ne fait jamais echouer le job (fail-open).
  drift.py --image-toml images/arc-ci-runner/mise.toml --repo-dir DIR [--repo-dir ...] --json
      Liste les (outil, version) demandes par les depots et absentes du lock de l'image.

Sources : fichiers de versions, verrou mise (racine et .config/mise), pins de workflow/script, package.json,
et scripts/visual/playwright-version.txt. Les environnements d'application créés
par uv (ex. la version Python de Home Assistant) ne deviennent pas des outils image.
"""
import json, os, re, sys, tomllib

EXACT = re.compile(r"^v?(\d+\.\d+\.\d+)$")
ALIASES = {"nodejs": "node", "tofu": "opentofu"}

def norm(v):
    v = str(v).strip().lstrip("v")
    return v if re.fullmatch(r"\d+(\.\d+){2}", v) else None

RANGES = set()  # (outil, prefixe) pour les versions non exactes (ex. node 22)

def sibling_engine(lines, i):
    """Valeur de `engine:` dans le meme bloc (meme indentation) que la ligne i."""
    indent = len(lines[i]) - len(lines[i].lstrip())
    for step in (-1, 1):
        j = i + step
        while 0 <= j < len(lines):
            body = lines[j].strip()
            if body and not body.startswith("#"):
                depth = len(lines[j]) - len(lines[j].lstrip())
                if body.startswith("- ") and depth + len(body) - len(body[2:].lstrip()) == indent:
                    # premiere cle d'un element de liste : meme bloc, qui s'arrete ici
                    match = re.match(r"-\s+engine:\s*['\"]?([\w-]+)", body)
                    if step < 0 and match:
                        return match.group(1)
                    break
                if depth < indent:
                    break
                match = re.match(r"engine:\s*['\"]?([\w-]+)", body)
                if depth == indent and match:
                    return match.group(1)
            j += step
    return None

def without_block_scalars(text):
    """Vide le contenu des blocs `cle: |` ou `>` (scripts), sans decaler les lignes."""
    out, indent = [], None
    for line in text.split("\n"):
        if indent is not None and (not line.strip() or len(line) - len(line.lstrip()) > indent):
            out.append("")
            continue
        block = re.match(r"(\s*(?:-\s+)?)[\w.-]+:\s*[|>][-+0-9]*\s*(?:#.*)?$", line)
        indent = len(block.group(1)) if block else None
        out.append(line)
    return "\n".join(out)

def short(tool):
    name = tool.split(":")[-1]
    return ALIASES.get(name, name)

def contract(base, names, skip, add):
    """Projette le contrat mise de `base` (toml et lock) ; rend les outils declares."""
    lock = os.path.join(base, "mise.lock")
    has_lock = os.path.isfile(lock)
    # Keep selectors from mise.toml for pruning: the lock resolves a minor
    # selector (3.12 -> 3.12.13), but the selector still means that compatible
    # locked patch versions remain needed by that repository.
    declared = set()
    for f in names:
        p = os.path.join(base, f)
        if os.path.isfile(p):
            tools = tomllib.load(open(p, "rb")).get("tools", {})
            locked = {}
            if has_lock:
                lock_tools = tomllib.load(open(lock, "rb")).get("tools", {})
                # Two keys may share a short name (pnpm, npm:pnpm): merge them.
                for t, entries in lock_tools.items():
                    name = t.split(":")[-1]
                    locked.setdefault(ALIASES.get(name, name), set()).update(
                        norm(entry.get("version", ""))
                        for entry in (entries if isinstance(entries, list) else [entries])
                        if isinstance(entry, dict)
                    )
            for t, v in tools.items():
                name = short(t)
                declared.add(name)
                if name in skip:
                    continue
                for x in (v if isinstance(v, list) else [v]):
                    version = x["version"] if isinstance(x, dict) and "version" in x else x
                    exact = norm(version)
                    tool = t.split(":")[-1]
                    # Exact declarations must have an exact lock entry. Minor
                    # selectors (e.g. python=3.12) intentionally resolve via lock.
                    if has_lock and exact and exact not in locked.get(ALIASES.get(tool, tool), set()):
                        raise ValueError(f"mise.toml/lock divergent: {tool} {exact} absent de mise.lock dans {base}")
                    add(tool, version, include=not has_lock)
    if has_lock:
        # mise.lock is the resolved contract. mise.toml may intentionally use
        # selectors such as python = "3.12", which cannot be compared exactly.
        tools = tomllib.load(open(lock, "rb")).get("tools", {})
        for t, entries in tools.items():
            if short(t) in skip:
                continue
            for entry in (entries if isinstance(entries, list) else [entries]):
                if isinstance(entry, dict) and "version" in entry:
                    add(t.split(":")[-1], entry["version"])
    return declared

def wanted(d):
    out = set()
    def add(t, v, include=True):
        t = ALIASES.get(t, t)
        r = re.fullmatch(r'v?(\d+(?:\.\d+)?)(?:\.[x*])?', str(v).strip())
        if r:
            RANGES.add((t, r.group(1) + '.'))
        v = norm(v)
        if v and include:
            out.add((t, v))
    for f, t in ((".node-version", "node"), (".nvmrc", "node"), (".terraform-version", "terraform")):
        p = os.path.join(d, f)
        if os.path.isfile(p):
            txt = open(p).read().split()
            add(t, txt[0] if txt else "")
    p = os.path.join(d, ".tool-versions")
    if os.path.isfile(p):
        for line in open(p):
            parts = line.split("#")[0].split()
            for v in parts[1:2]:
                add(parts[0], v)
    # The root contract first, then the shared template in .config/mise: mise reads
    # both, and a tool declared at the root replaces the template's version.
    shared = os.path.join(d, ".config", "mise")
    overrides = set()
    for base, names in ((d, ("mise.toml", ".mise.toml")), (shared, ("config.toml",))):
        overrides |= contract(base, names, overrides, add)
    p = os.path.join(d, "package.json")
    if os.path.isfile(p):
        pkg = json.load(open(p, encoding="utf-8"))
        eng = pkg.get("engines", {}).get("node")
        if eng:
            add("node", eng)
        # packageManager est le pnpm reellement execute : jamais retire de l'image.
        manager = re.match(r"pnpm@([^+]+)", str(pkg.get("packageManager", "")))
        if manager:
            add("pnpm", manager.group(1))
    playwright = os.path.join(d, "scripts/visual/playwright-version.txt")
    if os.path.isfile(playwright):
        version = open(playwright, encoding="utf-8").read().strip()
        add("playwright", version)
    workflow_dirs = (os.path.join(d, "workflows"), os.path.join(d, ".github", "workflows"))
    for workflows in workflow_dirs:
        if not os.path.isdir(workflows):
            continue
        for name in sorted(os.listdir(workflows)):
            if not name.endswith((".yml", ".yaml")):
                continue
            text = without_block_scalars(open(os.path.join(workflows, name), encoding="utf-8").read())
            # Only explicit tool-version inputs are projected. Application
            # installs such as `uv venv --python 3.14` remain workload versions.
            for key, tool in (("node-version", "node"), ("python-version", "python"),
                              ("terraform_version", "terraform"), ("terraform-version", "terraform"),
                              ("opentofu_version", "opentofu"), ("opentofu-version", "opentofu")):
                for match in re.finditer(rf"(?m)^\s*{re.escape(key)}:\s*['\"]?(v?\d+\.\d+\.\d+)['\"]?\s*(?:#.*)?$", text):
                    name_of_tool = tool
                    if tool == "terraform":
                        # Le workflow IaC partage nomme son entree terraform_version
                        # quel que soit le moteur ; `engine:` dit lequel.
                        line = text.count("\n", 0, match.start(1))
                        engine = sibling_engine(text.split("\n"), line)
                        if ALIASES.get(engine, engine) == "opentofu":
                            name_of_tool = "opentofu"
                    add(name_of_tool, match.group(1))
    script = os.path.join(d, "scripts/agent-iac.sh")
    if os.path.isfile(script):
        text = re.sub(r"(?m)^[ \t]*#.*$", "", open(script, encoding="utf-8").read())
        # An arm ends at the first `;;`, wherever it is on the line, or at `esac`.
        for arm in re.finditer(r"(?ms)^[ \t]*(?:opentofu|terraform):[^\n]*?\)(.*?)(?:;;|^[ \t]*esac\b)", text):
            body = arm.group(1)
            tool = re.search(r"(?m)^\s*tool=(['\"]?)(tofu|terraform)\1\s*$", body)
            version = re.search(r"(?m)^\s*version=(['\"]?)(\d+\.\d+\.\d+)\1\s*$", body)
            if tool and version:
                add(tool.group(2), version.group(2))
    return out

def image_set_from_toml(path):
    # Compare against the exact versions the image build installs, not broad
    # selectors in mise.toml.
    lock = os.path.join(os.path.dirname(path), "mise.lock")
    source = lock if os.path.isfile(lock) else path
    tools = tomllib.load(open(source, "rb")).get("tools", {})
    s = set()
    for t, v in tools.items():
        for x in (v if isinstance(v, list) else [v]):
            n = norm(x.get("version") if isinstance(x, dict) else x)
            if n:
                s.add((ALIASES.get(t.split(":")[-1], t.split(":")[-1]), n))
    env = tomllib.load(open(path, "rb")).get("env", {})
    playwright = norm(env.get("PLAYWRIGHT_VERSION", ""))
    if not playwright:
        # Compatibility with already-pinned images built before the projection
        # moved from Dockerfile ARG into mise.toml [env].
        dockerfile = os.path.join(os.path.dirname(path), "Dockerfile")
        if os.path.isfile(dockerfile):
            text = open(dockerfile, encoding="utf-8").read()
            match = re.search(r"(?m)^ARG PLAYWRIGHT_VERSION=(\d+\.\d+\.\d+)\s*$", text)
            if match:
                playwright = norm(match.group(1))
    if playwright:
        s.add(("playwright", playwright))
    return s

def image_set_from_manifest(path):
    data = json.load(open(path))
    s = set()
    for t, items in data.items():
        for it in items:
            n = norm(it.get("version", ""))
            if n:
                s.add((ALIASES.get(t.split(":")[-1], t.split(":")[-1]), n))
    return s

def changed_tools(before_toml, after_toml):
    """List tool keys whose declarations changed, so lock refreshes stay scoped."""
    before = tomllib.load(open(before_toml, "rb")).get("tools", {})
    after = tomllib.load(open(after_toml, "rb")).get("tools", {})
    return sorted(tool for tool in before.keys() | after.keys() if before.get(tool) != after.get(tool))

def drop_lock_entries(lock_path, dropped):
    """Retire du lock les blocs entiers des couples (cle, version) elagues.
    `mise lock --platform` n'elague que les plateformes visees : le bloc restant
    ferait echouer la construction de l'image (verify-install.py)."""
    if not dropped or not os.path.isfile(lock_path):
        return
    blocks = re.split(r"(?m)^(?=\[\[)", open(lock_path, encoding="utf-8").read())

    # mise verrouille un alias sous son nom canonique (nodejs -> node).
    def canon(key):
        return ALIASES.get(key.strip('"'), key.strip('"'))

    gone = {(canon(key), version) for key, version in dropped}

    def stale(block):
        head = re.match(r'\[\[tools\.(.+)\]\]\nversion = "([^"]+)"', block)
        return bool(head) and (canon(head.group(1)), head.group(2)) in gone

    open(lock_path, "w", encoding="utf-8").write("".join(b for b in blocks if not stale(b)))

def apply(toml_path, miss, prune_unused=None):
    """Ajoute les versions manquantes a mise.toml (liste si l'outil a deja une version).
    Un outil que l'image n'embarque dans aucune version est ignore et renvoye :
    l'ajouter est un choix humain, il ne bloque pas les autres montees.
    prune_unused : ensemble (outil, version) encore demandes ; si fourni, retire des
    listes les versions que plus aucun depot n'utilise (jamais la derniere)."""
    lines = open(toml_path).read().split("\n")
    skipped = []
    dropped = set()
    for tool, ver in miss:
        if tool == "playwright":
            in_env = False
            for i, line in enumerate(lines):
                if line.startswith("["):
                    in_env = line.strip() == "[env]"
                if in_env and re.match(r'^PLAYWRIGHT_VERSION\s*=', line):
                    lines[i] = f'PLAYWRIGHT_VERSION = "{ver}"'
                    break
            else:
                sys.exit(f"env.PLAYWRIGHT_VERSION absent de {toml_path} : a ajouter a la main")
            continue
        for i, l in enumerate(lines):
            m = re.match(r'^("?[\w:.-]+"?)\s*=\s*(.*?)(\s*#.*)?$', l)
            if not m or m.group(1).strip('"').split(":")[-1] != tool:
                continue
            val = m.group(2).strip()
            cur = re.findall(r'"([^"]+)"', val)
            if ver not in cur:
                cur.append(ver)
            lines[i] = f'{m.group(1)} = [' + ", ".join(f'"{c}"' for c in cur) + "]" + (m.group(3) or "")
            break
        else:
            skipped.append((tool, ver))
    if prune_unused is not None:
        for i, l in enumerate(lines):
            m = re.match(r'^("?[\w:.-]+"?)\s*=\s*\[(.*)\](\s*#.*)?$', l)
            if not m:
                continue
            name = m.group(1).strip('"').split(":")[-1]
            tool = ALIASES.get(name, name)  # les demandes et RANGES sont canoniques
            cur = re.findall(r'"([^"]+)"', m.group(2))
            keep = [c for c in cur if (tool, c) in prune_unused or any(tool == t and (c == p[:-1] or c.startswith(p)) for t, p in RANGES)] or cur[-1:]
            if keep == cur:
                continue  # rien a retirer : une reecriture seule serait une derive permanente
            dropped.update((m.group(1), c) for c in cur if c not in keep)
            # Une seule version : chaine simple (le Dockerfile lit ainsi la version de pnpm).
            value = f'"{keep[0]}"' if len(keep) == 1 else "[" + ", ".join(f'"{c}"' for c in keep) + "]"
            lines[i] = f'{m.group(1)} = {value}' + (m.group(3) or "")
    open(toml_path, "w").write("\n".join(lines))
    drop_lock_entries(os.path.join(os.path.dirname(toml_path), "mise.lock"), dropped)
    return skipped

def report_skipped(skipped):
    """Sur stderr : la sortie standard reste le JSON lu par le workflow."""
    if not skipped:
        return
    names = ", ".join(f"{t} {v}" for t, v in skipped)
    print(f"::warning title=ARC_DRIFT_HORS_IMAGE::outils absents de l'image, non ajoutes : {names}", file=sys.stderr)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write(f"Outils hors image, non ajoutes (ajout manuel si voulu) : {names}\n")

def main(a):
    if "--changed-tools" in a:
        before = a[a.index("--before-toml") + 1]
        after = a[a.index("--image-toml") + 1]
        print("\n".join(changed_tools(before, after)))
        return 0
    if "--apply" in a:
        toml = a[a.index("--image-toml") + 1]
        dirs = [a[i + 1] for i, x in enumerate(a) if x == "--repo-dir"]
        want = set().union(*[wanted(d) for d in dirs])
        img = image_set_from_toml(toml)
        miss = sorted(want - img)
        skipped = apply(toml, miss, want if "--prune" in a else None)
        report_skipped(skipped)
        print(json.dumps([{"tool": t, "version": v} for t, v in miss if (t, v) not in skipped]))
        return 0
    if "--local" in a:
        d = a[a.index("--local") + 1]
        man = a[a.index("--manifest") + 1] if "--manifest" in a else "/etc/arc-ci-runner/tools.json"
        try:
            img = image_set_from_manifest(man)
            miss = sorted(wanted(d) - img)
        except Exception as e:  # fail-open
            print(f"drift: ignore ({e})")
            return 0
        if miss:
            msg = "\n".join(f"- {t} {v}: outil telecharge, absent de l'image arc-ci-runner" for t, v in miss)
            print(msg)
            s = os.environ.get("GITHUB_STEP_SUMMARY")
            if s:
                with open(s, "a") as f:
                    f.write("### Derive de l'image arc-ci-runner\n" + msg + "\n")
        return 0
    toml = a[a.index("--image-toml") + 1]
    dirs = [a[i + 1] for i, x in enumerate(a) if x == "--repo-dir"]
    img = image_set_from_toml(toml)
    miss = sorted(set().union(*[wanted(d) for d in dirs]) - img)
    print(json.dumps([{"tool": t, "version": v} for t, v in miss]))
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
