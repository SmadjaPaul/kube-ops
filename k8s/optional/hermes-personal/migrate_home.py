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


def audit_links(folder):
    root = folder.resolve()
    for current, directories, files in os.walk(folder, followlinks=False):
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


def ignore_special(folder, names):
    ignored = []
    for name in names:
        info = os.lstat(os.path.join(folder, name))
        if not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
            ignored.append(name)
    return ignored


def validate_sqlite(folder):
    for current, directories, files in os.walk(folder, followlinks=False):
        for name in files:
            path = pathlib.Path(current) / name
            if path.is_symlink() or not path.is_file():
                continue
            with path.open("rb") as stream:
                if stream.read(16) != b"SQLite format 3\x00":
                    continue
            connection = sqlite3.connect("file:" + str(path) + "?mode=ro", uri=True)
            try:
                result = connection.execute("PRAGMA quick_check").fetchone()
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
    if stage_info is not None:
        if (not stat.S_ISDIR(stage_info.st_mode) or stat.S_ISLNK(stage_info.st_mode)
                or stage_info.st_uid != os.geteuid()):
            raise SystemExit("refusing unsafe Hermes migration stage")
        progress_path = stage / stage_marker
        progress_info = inspect(progress_path)
        if (progress_info is None or not stat.S_ISREG(progress_info.st_mode)
                or progress_path.read_text() != stage_marker_content):
            raise SystemExit("refusing unmarked Hermes migration stage")
        shutil.rmtree(stage)

    audit_links(source)
    required_space = tree_bytes(source)
    minimum_free = required_space + max(required_space // 10, 16 * 1024 * 1024)
    if shutil.disk_usage(source).free < minimum_free:
        raise SystemExit("insufficient free space for bounded Hermes home copy")

    stage.mkdir(mode=0o700)
    (stage / stage_marker).write_text(stage_marker_content)
    for item in source.iterdir():
        if item.name in {"hermes-home", ".hermes-home-migration"}:
            continue
        target = stage / item.name
        mode = item.lstat().st_mode
        if stat.S_ISDIR(mode) and not stat.S_ISLNK(mode):
            shutil.copytree(item, target, symlinks=True, copy_function=shutil.copy2, ignore=ignore_special)
        elif stat.S_ISLNK(mode):
            target.symlink_to(os.readlink(item))
        elif stat.S_ISREG(mode):
            shutil.copy2(item, target, follow_symlinks=False)

    ensure_home(stage / "home")
    validate_sqlite(stage)
    (stage / marker).write_text("v2\n")
    os.rename(stage, destination)
    (destination / stage_marker).unlink()

if __name__ == "__main__":
    migrate()
