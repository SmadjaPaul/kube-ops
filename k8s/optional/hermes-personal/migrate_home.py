import os
import pathlib
import shutil
import sqlite3
import stat

marker = ".hermes-home-migration-complete"
stage_marker = ".hermes-home-migration-in-progress"
stage_marker_content = "v1\n"


def inspect(path):
    try:
        return path.lstat()
    except FileNotFoundError:
        return None


def audit_links(folder, exclude_root_names=()):
    root = folder.resolve()
    for current, directories, files in os.walk(folder, followlinks=False):
        if pathlib.Path(current) == folder:
            directories[:] = [name for name in directories if name not in exclude_root_names]
            files = [name for name in files if name not in exclude_root_names]
        for name in directories + files:
            path = pathlib.Path(current) / name
            info = path.lstat()
            if not stat.S_ISLNK(info.st_mode):
                continue
            raw_target = os.readlink(path)
            if os.path.isabs(raw_target):
                raise SystemExit("refusing absolute symlink in Hermes data")
            resolved = pathlib.Path(os.path.realpath(path))
            if os.path.commonpath((str(root), str(resolved))) != str(root):
                raise SystemExit("refusing escaping symlink in Hermes data")


def tree_bytes(folder):
    total = 0
    for current, directories, files in os.walk(folder, followlinks=False):
        for name in directories + files:
            path = pathlib.Path(current) / name
            info = path.lstat()
            if stat.S_ISREG(info.st_mode):
                total += info.st_size
    return total


def tree_entries(folder, strict_special=False, exclude_root_names=()):
    entries = {}
    for current, directories, files in os.walk(folder, followlinks=False):
        if pathlib.Path(current) == pathlib.Path(folder):
            directories[:] = [name for name in directories if name not in exclude_root_names]
            files = [name for name in files if name not in exclude_root_names]
        for name in directories + files:
            path = pathlib.Path(current) / name
            info = path.lstat()
            if stat.S_ISDIR(info.st_mode):
                kind = "directory"
            elif stat.S_ISREG(info.st_mode):
                kind = "file"
            elif stat.S_ISLNK(info.st_mode):
                kind = "symlink"
            elif strict_special:
                raise SystemExit("refusing special file in Hermes migration stage")
            else:
                continue
            entries[path.relative_to(folder).as_posix()] = (kind, path)
    return entries


def validate_stage_subset(source, stage):
    source_entries = tree_entries(source, exclude_root_names={"hermes-home", ".hermes-home-migration"})
    stage_entries = tree_entries(stage, strict_special=True)
    if "home" not in source_entries:
        home = stage_entries.get("home")
        if home is not None:
            if home[0] != "directory" or any(name.startswith("home/") for name in stage_entries):
                raise SystemExit("refusing invalid generated Hermes home in migration stage")
            stage_entries.pop("home")
    completed_path = stage / marker
    completed_info = inspect(completed_path)
    if completed_info is not None and (
            not stat.S_ISREG(completed_info.st_mode) or completed_path.read_text() != "v2\n"):
        raise SystemExit("refusing unknown migration completion marker")
    stage_entries.pop(stage_marker, None)
    stage_entries.pop(marker, None)
    for relative, (kind, staged_path) in stage_entries.items():
        expected = source_entries.get(relative)
        if expected is None or expected[0] != kind:
            raise SystemExit("refusing Hermes migration stage data absent from source")
        source_path = expected[1]
        if kind == "symlink" and os.readlink(staged_path) != os.readlink(source_path):
            raise SystemExit("refusing changed symlink in Hermes migration stage")
        if kind == "file":
            if staged_path.stat().st_size > source_path.stat().st_size:
                raise SystemExit("refusing oversized file in Hermes migration stage")
            with staged_path.open("rb") as staged, source_path.open("rb") as original:
                while True:
                    chunk = staged.read(1024 * 1024)
                    if not chunk:
                        break
                    if original.read(len(chunk)) != chunk:
                        raise SystemExit("refusing changed file in Hermes migration stage")


def remaining_copy_bytes(source, stage):
    source_entries = tree_entries(source, exclude_root_names={"hermes-home", ".hermes-home-migration"})
    stage_entries = tree_entries(stage, strict_special=True) if stage.exists() else {}
    stage_entries.pop(stage_marker, None)
    stage_entries.pop(marker, None)
    total = 0
    for relative, (kind, source_path) in source_entries.items():
        if kind != "file":
            continue
        staged = stage_entries.get(relative)
        if staged is None:
            total += source_path.stat().st_size
        elif staged[0] == "file":
            total += max(0, source_path.stat().st_size - staged[1].stat().st_size)
    return total


def validate_stage_complete(source, stage):
    source_entries = tree_entries(source, exclude_root_names={"hermes-home", ".hermes-home-migration"})
    stage_entries = tree_entries(stage, strict_special=True)
    stage_entries.pop(stage_marker, None)
    stage_entries.pop(marker, None)
    if "home" not in source_entries:
        home = stage_entries.pop("home", None)
        if home is None or home[0] != "directory" or any(name.startswith("home/") for name in stage_entries):
            raise SystemExit("refusing incomplete generated Hermes home")
    if set(stage_entries) != set(source_entries):
        raise SystemExit("Hermes migration stage does not match the preserved source")
    for relative, (kind, staged_path) in stage_entries.items():
        source_kind, source_path = source_entries[relative]
        if kind != source_kind:
            raise SystemExit("Hermes migration stage does not match the preserved source")
        if kind == "symlink" and os.readlink(staged_path) != os.readlink(source_path):
            raise SystemExit("Hermes migration stage does not match the preserved source")
        if kind == "file":
            with staged_path.open("rb") as staged, source_path.open("rb") as original:
                while True:
                    staged_chunk = staged.read(1024 * 1024)
                    original_chunk = original.read(1024 * 1024)
                    if staged_chunk != original_chunk:
                        raise SystemExit("Hermes migration stage does not match the preserved source")
                    if not staged_chunk:
                        break


def ignore_special(folder, names):
    ignored = []
    for name in names:
        info = os.lstat(os.path.join(folder, name))
        if not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
            ignored.append(name)
    return ignored


def validate_sqlite(folder, exclude_root_names=()):
    for current, directories, files in os.walk(folder, followlinks=False):
        if pathlib.Path(current) == folder:
            directories[:] = [name for name in directories if name not in exclude_root_names]
            files = [name for name in files if name not in exclude_root_names]
        for name in files:
            path = pathlib.Path(current) / name
            if path.is_symlink() or not path.is_file():
                continue
            with path.open("rb") as stream:
                if stream.read(16) != b"SQLite format 3\x00":
                    continue
            connection = sqlite3.connect("file:" + str(path) + "?mode=ro", uri=True)
            try:
                try:
                    result = connection.execute("PRAGMA quick_check").fetchone()
                except sqlite3.DatabaseError as error:
                    raise SystemExit("SQLite integrity check failed for migrated Hermes data") from error
                if not result or result[0] != "ok":
                    raise SystemExit("SQLite integrity check failed for migrated Hermes data")
            finally:
                connection.close()


def ensure_home(home):
    info = inspect(home)
    if info is not None and (not stat.S_ISDIR(info.st_mode) or stat.S_ISLNK(info.st_mode)):
        raise SystemExit("refusing non-directory Hermes home/home path")
    home.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Keep personal Hermes data owner-only, including an existing target dir.
    os.chmod(home, stat.S_IRWXU)


def migrate():
    source = pathlib.Path(os.environ.get("HERMES_DATA_DIR", "/opt/data"))
    destination = source / "hermes-home"
    stage = source / ".hermes-home-migration"
    destination_info = inspect(destination)
    if destination_info is not None:
        marker_path = destination / marker
        marker_info = inspect(marker_path)
        if (stat.S_ISDIR(destination_info.st_mode) and not stat.S_ISLNK(destination_info.st_mode)
                and marker_info is not None and stat.S_ISREG(marker_info.st_mode)
                and marker_path.read_text() == "v2\n"):
            ensure_home(destination / "home")
            in_progress = inspect(destination / stage_marker)
            if in_progress is not None:
                progress_path = destination / stage_marker
                if (not stat.S_ISREG(in_progress.st_mode)
                        or progress_path.read_text() != stage_marker_content):
                    raise SystemExit("refusing unknown migration stage marker")
                progress_path.unlink()
            raise SystemExit(0)
        # jyje/hermes-agent-helm's prepare-hermes-home init container creates
        # this UID-owned subPath before custom init containers run. Replace only
        # that empty directory atomically; any unmarked data remains fail-closed.
        if (not stat.S_ISDIR(destination_info.st_mode) or stat.S_ISLNK(destination_info.st_mode)
                or destination_info.st_uid != os.geteuid() or any(destination.iterdir())):
            raise SystemExit("refusing existing Hermes home without migration marker")

    stage_info = inspect(stage)
    if inspect(source / marker) is not None or inspect(source / stage_marker) is not None:
        raise SystemExit("refusing Hermes source data using reserved migration marker path")
    audit_links(source, exclude_root_names={"hermes-home", ".hermes-home-migration"})
    validate_sqlite(source, exclude_root_names={"hermes-home", ".hermes-home-migration"})
    if stage_info is not None:
        if (not stat.S_ISDIR(stage_info.st_mode) or stat.S_ISLNK(stage_info.st_mode)
                or stage_info.st_uid != os.geteuid()):
            raise SystemExit("refusing unsafe Hermes migration stage")
        progress_path = stage / stage_marker
        progress_info = inspect(progress_path)
        if (progress_info is None or not stat.S_ISREG(progress_info.st_mode)
                or progress_path.read_text() != stage_marker_content):
            raise SystemExit("refusing unmarked Hermes migration stage")
        validate_stage_subset(source, stage)

    required_space = remaining_copy_bytes(source, stage)
    minimum_free = required_space + max(required_space // 10, 16 * 1024 * 1024)
    if shutil.disk_usage(source).free < minimum_free:
        raise SystemExit("insufficient free space for bounded Hermes home copy")

    if stage_info is None:
        stage.mkdir(mode=0o700)
        (stage / stage_marker).write_text(stage_marker_content)
    for item in sorted(source.iterdir(), key=lambda path: path.name):
        if item.name in {"hermes-home", ".hermes-home-migration"}:
            continue
        target = stage / item.name
        mode = item.lstat().st_mode
        if stat.S_ISDIR(mode) and not stat.S_ISLNK(mode):
            shutil.copytree(item, target, symlinks=True, dirs_exist_ok=True,
                            copy_function=shutil.copy2, ignore=ignore_special)
        elif stat.S_ISLNK(mode):
            if inspect(target) is None:
                target.symlink_to(os.readlink(item))
        elif stat.S_ISREG(mode):
            shutil.copy2(item, target, follow_symlinks=False)

    ensure_home(stage / "home")
    validate_sqlite(stage)
    validate_stage_complete(source, stage)
    (stage / marker).write_text("v2\n")
    os.rename(stage, destination)
    (destination / stage_marker).unlink()

if __name__ == "__main__":
    migrate()
