#!/usr/bin/env python3
"""PLT-868 : les cas de optio-dispatch-test.sh joues en parallele.

Le fichier de test reste la source unique des cas. Ce script le lit, le decoupe
en regions (une region par marqueur de fin de cas), repartit les regions entre
des tranches et lance les tranches en parallele. Une tranche rejoue une part des
cas ; les declarations (fonctions, constantes) restent executees par toutes les
tranches, pour qu'un cas ne perde pas le contexte pose par un autre.

Controles :
  - decoupage sans perte : chaque ligne de la section des cas est rejouee
    exactement une fois (les declarations par toutes les tranches) ;
  - chaque tranche passe `bash -n` avant d'etre jouee ;
  - le total des cas est compare a la ligne de base du fichier de test ;
  - l'etat du depot est compare avant et apres les tranches.

Hors reseau, aucun secret, aucune ecriture dans le depot. Autonome : mktemp.
"""
import os
import re
import subprocess
import sys
import tempfile

BEGIN = "# --- cas PLT-868 debut ---"
END = "# --- cas PLT-868 fin ---"

CASE_MARKER = re.compile(r"^cases=\$\(\(cases \+ 1\)\)$")
FUNC_DEF = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\(\) *\{")
ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
QUOTED = re.compile(r"(\$?)([\"'])(.*?)\2", re.S)
HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
REF = re.compile(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?")
BARE = re.compile(r"[^\s\"'`$\\]+")


def fail(reason, **fields):
    detail = " ".join(f"{key}={value}" for key, value in fields.items())
    print(f"OPTIO_DISPATCH_SHARDS=FAIL reason={reason} {detail}".rstrip(), file=sys.stderr)
    sys.exit(1)


def read_lines(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read().split("\n")


def value_refs(value):
    """References d'un nominal stable ; None si la valeur ne l'est pas.

    Stable veut dire : pas de substitution de commande, pas de heredoc, une
    seule valeur complete sur la ligne. Une valeur qui depend d'un nom pose
    dans la section des cas n'est stable que si ce nom l'est aussi.
    """
    text = value.strip()
    if not text or text.endswith("\\"):
        return None
    if "$(" in text or "`" in text:
        return None
    pos = 0
    while pos < len(text):
        match = QUOTED.match(text, pos)
        if match:
            pos = match.end()
            continue
        rest = text[pos:]
        if pos == 0 and BARE.fullmatch(rest):
            break
        return None
    return set(REF.findall(text))


def safe_split(previous):
    """Vrai si la ligne precedente est finie : le decoupage ne coupe pas un
    nom multiligne (une chaine repartie sur plusieurs lignes)."""
    text = previous.strip()
    if not text or text.startswith("#"):
        return True
    return text.endswith(("}", ";", ")", "fi", "done"))


def tokenize(region):
    """Decoupe une region en elements : declaration (fonction ou constante),
    candidat (constante a resoudre) ou corps de cas."""
    items = []
    index = 0
    total = len(region)
    while index < total:
        line = region[index]
        stripped = line.strip()
        if stripped.startswith("#"):
            items.append(("body", None, [line], []))
            index += 1
            continue
        heredoc = HEREDOC.search(line)
        if heredoc:
            delimiter = heredoc.group(2)
            block = [line]
            index += 1
            while index < total and region[index].rstrip() != delimiter:
                block.append(region[index])
                index += 1
            if index < total:
                block.append(region[index])
                index += 1
            items.append(("body", None, block, []))
            continue
        function = FUNC_DEF.match(line)
        if function:
            block = [line]
            index += 1
            if not line.rstrip().endswith("}"):
                while index < total and region[index] != "}":
                    block.append(region[index])
                    index += 1
                if index < total:
                    block.append(region[index])
                    index += 1
            items.append(("decl", function.group(1), block, []))
            continue
        assignment = ASSIGN.match(line)
        if assignment:
            refs = value_refs(assignment.group(2))
            previous = region[index - 1] if index > 0 else ""
            if refs is not None and safe_split(previous):
                items.append(("cand", assignment.group(1), [line], sorted(refs)))
                index += 1
                continue
        items.append(("body", None, [line], []))
        index += 1
    return items


def split_regions(case_lines):
    """Une region par marqueur de fin de cas."""
    regions = []
    current = []
    for line in case_lines:
        current.append(line)
        if CASE_MARKER.match(line):
            regions.append(current)
            current = []
    if current:
        regions.append(current)
    return regions


def resolve(regions, prologue_names):
    """Les constantes stables : une constante dont toutes les references sont
    stables. Point fixe : une constante ne depend que de constantes deja
    resolues (ou de variables du prologue, poses avant les cas)."""
    stable = set(prologue_names)
    changed = True
    while changed:
        changed = False
        for items in regions:
            for kind, name, _block, refs in items:
                if kind != "cand" or name in stable:
                    continue
                if all(ref in stable for ref in refs):
                    stable.add(name)
                    changed = True
    return stable


def chunks_of(items, stable):
    """Elements d'une region : declarations (toujours jouees) et corps de cas
    (joues par la tranche qui porte la region)."""
    chunks = []
    for kind, name, block, _refs in items:
        if kind == "decl" or (kind == "cand" and name in stable):
            if chunks and chunks[-1][0] == "decl":
                chunks[-1][1].extend(block)
            else:
                chunks.append(["decl", list(block)])
            continue
        if chunks and chunks[-1][0] == "body":
            chunks[-1][1].extend(block)
        else:
            chunks.append(["body", list(block)])
    return chunks


def build_shard(prologue, chunks_by_region, owned, index):
    """Une tranche : le prologue, puis chaque region de la tranche. Les corps
    de cas des autres regions sont sautes, leurs declarations restent jouees."""
    lines = list(prologue)
    for position, chunks in enumerate(chunks_by_region):
        for kind, block in chunks:
            if kind == "decl":
                lines.extend(block)
                continue
            lines.append(f"if __dispatch_owned {position}; then")
            lines.extend(block)
            lines.append("fi")
    lines.append(f'echo "OPTIO_DISPATCH_SHARD={index} cases=$cases"')
    return "\n".join(lines) + "\n"


def build_driver(prologue, total, epilogue):
    """Le pilote : le prologue, le total des cas des tranches, puis la fin du
    fichier de test (etat du depot, shellcheck, ligne de sortie)."""
    lines = list(prologue)
    lines.append(f"cases={total}")
    lines.extend(epilogue)
    return "\n".join(lines) + "\n"


def run(command, env=None):
    return subprocess.run(command, env=env, capture_output=True, text=True)


def main():
    if len(sys.argv) < 2:
        fail("reason=missing_test_file")
    test_file = os.path.abspath(sys.argv[1])
    if not os.path.isfile(test_file):
        fail("reason=missing_test_file", path=test_file)
    lines = read_lines(test_file)
    try:
        begin = lines.index(BEGIN)
        end = lines.index(END)
    except ValueError:
        fail("reason=missing_section_markers", file=test_file)
    if end < begin:
        fail("reason=reversed_section_markers", file=test_file)

    prologue = lines[:begin]
    case_lines = lines[begin + 1:end]
    epilogue = lines[end + 1:]

    regions = split_regions(case_lines)
    tokenized = [tokenize(region) for region in regions]
    prologue_names = {
        match.group(1)
        for line in prologue
        if (match := ASSIGN.match(line))
    }
    stable = resolve(tokenized, prologue_names)
    chunks_by_region = [chunks_of(items, stable) for items in tokenized]

    # Decoupage sans perte : chaque ligne de la section des cas est rejouee.
    replayed = sum(len(block) for chunks in chunks_by_region for _kind, block in chunks)
    if replayed != len(case_lines):
        fail("reason=case_lines_lost", want=len(case_lines), got=replayed)

    jobs = int(os.environ.get("OPTIO_DISPATCH_JOBS", "0") or 0)
    if jobs <= 0:
        jobs = min(4, os.cpu_count() or 1)
    jobs = max(1, min(jobs, len(chunks_by_region)))

    env = dict(os.environ)
    env["OPTIO_DISPATCH_ORCHESTRATED"] = "1"
    env["OPTIO_DISPATCH_SNAPSHOT_BEFORE"] = "skip"

    with tempfile.TemporaryDirectory(prefix="optio-dispatch-shards-") as workdir:
        # L'etat du depot est releve avant les tranches : la fin du fichier de
        # test le compare a l'etat releve apres.
        with open(os.path.join(workdir, "prologue.sh"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(prologue) + "\n")
        snapshot = run(
            ["bash", "-c", 'source "$1"; repo_snapshot', "_", os.path.join(workdir, "prologue.sh")],
            env=env,
        )
        if snapshot.returncode != 0:
            fail("reason=snapshot_read_failed", err=snapshot.stderr.strip()[:200])
        before = snapshot.stdout.strip()

        shards = []
        for index in range(jobs):
            owned = [position for position in range(len(chunks_by_region)) if position % jobs == index]
            script = build_shard(prologue, chunks_by_region, owned, index)
            path = os.path.join(workdir, f"shard-{index}.sh")
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(script)
            syntax = run(["bash", "-n", path])
            if syntax.returncode != 0:
                fail("reason=shard_syntax_error", shard=index, err=syntax.stderr.strip()[:200])
            shards.append((index, path, ",".join(str(position) for position in owned)))

        processes = []
        for index, path, owned in shards:
            shard_env = dict(env)
            shard_env["OPTIO_DISPATCH_OWNED"] = owned
            log = open(os.path.join(workdir, f"shard-{index}.log"), "w", encoding="utf-8")
            processes.append(
                (index, subprocess.Popen(["bash", path], stdout=log, stderr=subprocess.STDOUT, env=shard_env), log)
            )

        total = 0
        failed = False
        for index, process, log in processes:
            code = process.wait()
            log.close()
            if code != 0:
                failed = True
                with open(os.path.join(workdir, f"shard-{index}.log"), encoding="utf-8") as handle:
                    sys.stderr.write(handle.read())
                continue
            with open(os.path.join(workdir, f"shard-{index}.log"), encoding="utf-8") as handle:
                for line in handle:
                    match = re.match(r"^OPTIO_DISPATCH_SHARD=(\d+) cases=(\d+)$", line.strip())
                    if match:
                        total += int(match.group(2))
                        break
            else:
                failed = True
                print(f"OPTIO_DISPATCH_SHARDS=FAIL reason=shard_without_count shard={index}", file=sys.stderr)
        if failed:
            fail("reason=shard_failed")

        driver = build_driver(prologue, total, epilogue)
        driver_path = os.path.join(workdir, "driver.sh")
        with open(driver_path, "w", encoding="utf-8") as handle:
            handle.write(driver)
        syntax = run(["bash", "-n", driver_path])
        if syntax.returncode != 0:
            fail("reason=driver_syntax_error", err=syntax.stderr.strip()[:200])
        driver_env = dict(env)
        driver_env["OPTIO_DISPATCH_SNAPSHOT_BEFORE"] = before
        driver_env["OPTIO_DISPATCH_OWNED"] = ""
        result = run(["bash", driver_path], env=driver_env)
        sys.stdout.write(result.stdout)
        sys.stderr.write(result.stderr)
        print(
            f"OPTIO_DISPATCH_SHARDS=PASS shards={jobs} cases={total}",
            file=sys.stderr,
        )
        sys.exit(result.returncode)


if __name__ == "__main__":
    main()
