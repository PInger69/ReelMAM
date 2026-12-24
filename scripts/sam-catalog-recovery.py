#!/usr/bin/env python3
"""Portable snapshots of S.A.M. editorial data. Keeps live SQLite/WAL on the host."""
import argparse
import contextlib
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import plistlib
import shutil
import signal
import sqlite3
import subprocess
import time
import tempfile
import uuid
import zipfile

CURRENT = "StradaXR MAM"
LEGACY = "StadaXR MAM"
REGISTRY = Path("Remote/Projects/Projects.sqlite")
RECEIPT = "Shared Proxy Storage.json"
CONFIG = "NEXIS Recovery.json"
STATUS = "NEXIS Recovery Status.json"
SLOTS = ("Catalogue-A.zip", "Catalogue-B.zip")
BUFFER = 4 * 1024 * 1024
SCRATCH = "sam-catalog-"
SPARE = 5 * 1000 ** 3
stopping = False


def stop(number, frame):
    """S.A.M. is quitting: unwind normally, so a half-made copy is removed instead of left on the disk."""
    global stopping
    signal.signal(number, signal.SIG_IGN)  # A second request must not interrupt the clean-up.
    stopping = True
    raise SystemExit(0)


def clear_leftovers():
    """Removes copies a crash or power loss left behind. The capture lock is held, so none is in use."""
    for path in Path(tempfile.gettempdir()).glob(SCRATCH + "*"):
        if path.is_dir() and not path.is_symlink() and path.stat().st_uid == os.getuid():
            shutil.rmtree(path, ignore_errors=True)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(stream):
    result = hashlib.sha256()
    for block in iter(lambda: stream.read(BUFFER), b""):
        result.update(block)
    return result.hexdigest()


def checksum(path):
    with path.open("rb") as stream:
        return digest(stream)


def store_json(path, value):
    scratch = path.with_name("." + str(uuid.uuid4()) + ".tmp")
    try:
        scratch.write_text(json.dumps(value, indent=2) + "\n")
        os.replace(scratch, path)
    finally:
        scratch.unlink(missing_ok=True)


def stamp(path):
    stat = path.stat()
    return [stat.st_size, stat.st_mtime_ns, stat.st_ino]


def support_folder(parent):
    old, new = parent / LEGACY, parent / CURRENT
    return old if old.exists() and not new.exists() else new


def read_db(path):
    return sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=10)


def database_files(support):
    registry = support / REGISTRY
    with contextlib.closing(read_db(registry)) as db:
        ids = [row[0] for row in db.execute("SELECT id FROM project")]
    files = [Path("Catalog.sqlite"), REGISTRY, REGISTRY.with_name("Source metadata.sqlite")]
    for project in ids:
        uuid.UUID(project)
        path = REGISTRY.with_name(project + ".sqlite")
        if (support / path).is_file():  # A newly created, unopened project has no catalogue yet.
            files.append(path)
    return files


def resources(support, movies):
    items = {}
    for prefix, directory in [("Support/People", support / "People"), ("Thumbnails", movies / "Thumbnails")]:
        for path in directory.rglob("*"):
            if path.is_file() and not path.is_symlink() and path.suffix.lower() in {".jpg", ".jpeg", ".png"}:
                require(directory.resolve() in path.resolve().parents, "Unexpected thumbnail path")
                items[prefix + "/" + path.relative_to(directory).as_posix()] = path
    for name in (RECEIPT, CONFIG):
        if (support / name).is_file():
            items["Support/" + name] = support / name
    return items


def db_check(db):
    db.set_progress_handler(lambda: stopping, 1_000_000)  # Lets a quit interrupt a long check.
    require(db.execute("PRAGMA quick_check").fetchall() == [("ok",)], "SQLite integrity check failed")
    require(db.execute("PRAGMA foreign_key_check").fetchone() is None, "Broken database relationship")


def stage_databases(support, stage, files):
    staged = {}
    # Pin a short-lived read snapshot in every source before copying any of them.
    with contextlib.ExitStack() as stack:
        sources = {}
        for name in files:
            db = stack.enter_context(contextlib.closing(read_db(support / name)))
            db.execute("BEGIN")
            db.execute("SELECT count(*) FROM sqlite_master").fetchone()
            sources[name] = db
        for name, source in sources.items():
            member = "Support/" + name.as_posix()
            dest = stage / member
            dest.parent.mkdir(parents=True, exist_ok=True)
            with contextlib.closing(sqlite3.connect(dest)) as copy:
                source.backup(copy, pages=20_000)  # In parts, so a quit is noticed between them.
                copy.execute("PRAGMA journal_mode=DELETE").fetchone()
                db_check(copy)
            staged[member] = dest
    return staged


def expected_member(name):
    # No arbitrary files or paths can be installed by restoring an archive.
    return (name in {"Support/Catalog.sqlite", "Support/" + RECEIPT, "Support/" + CONFIG, "Support/" + REGISTRY.as_posix(),
                     "Support/Remote/Projects/Source metadata.sqlite"} or
            re.fullmatch(r"Support/Remote/Projects/[0-9a-fA-F-]{36}\.sqlite", name) or
            (name.startswith(("Support/People/", "Thumbnails/")) and
             all(s not in ("", ".", "..") for s in name.split("/")) and
             Path(name).suffix.lower() in {".jpg", ".jpeg", ".png"}))


def unpack(archive, stage):
    with zipfile.ZipFile(archive) as z:
        manifest = json.loads(z.read("Manifest.json"))
        require(manifest.get("format") == 1, "Unsupported recovery archive")
        entries = manifest["files"]
        require(len(z.namelist()) == len(entries) + 1 and set(z.namelist()) == set(entries) | {"Manifest.json"},
                "Recovery archive contents differ from the manifest")
        for name, wanted in entries.items():
            require(expected_member(name), "Unexpected archive member: " + name)
            path = stage / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with z.open(name) as src, path.open("xb") as dest:
                shutil.copyfileobj(src, dest, BUFFER)
            require(checksum(path) == wanted, "Checksum mismatch for " + name)
            if name.endswith(".sqlite"):
                with contextlib.closing(read_db(path)) as db:
                    db_check(db)
        base = stage / "Support"
        for name in database_files(base):
            require("Support/" + name.as_posix() in entries, "Missing database: " + str(name))
    return manifest


def capture(opts):
    home = Path.home()
    support = support_folder(home / "Library/Application Support")
    movies = support_folder(home / "Movies")
    vault, mount = opts.directory.absolute(), opts.mount.absolute()
    lines = subprocess.check_output(["/sbin/mount"], text=True).splitlines()
    require(mount.is_mount() and any(line.startswith(opts.volume + " on " + str(mount) + " (AvidUnityISIS,") for line in lines),
            "The expected Avid NEXIS workspace is offline")
    require(mount in vault.resolve().parents, "Recovery directory must be inside the mounted workspace")
    vault.mkdir(mode=0o700, parents=True, exist_ok=True)
    platform = plistlib.loads(subprocess.check_output(["/usr/sbin/ioreg","-rd1","-c","IOPlatformExpertDevice","-a"]))[0]
    writer = hashlib.sha256(platform["IOPlatformUUID"].encode()).hexdigest()
    owner = vault / ".sam-recovery-writer"
    try:
        with owner.open("x") as stream:
            stream.write(writer)
    except FileExistsError:
        require(owner.read_text() == writer, "This recovery folder belongs to another Mac; select a separate host folder")
    state = home / "Library/Caches/com.stradaxr.sam.recovery"
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (state / "capture.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        files = database_files(support)
        extras = resources(support, movies)
        watch = list(extras.values())
        for name in files:
            path = support / name
            watch.append(path)
            wal = Path(str(path) + "-wal")
            if wal.exists():
                watch.append(wal)
        fingerprint = {str(p):stamp(p) for p in watch}
        latest = vault / "Latest.json"
        previous = json.loads(latest.read_text()) if latest.exists() else {}
        slot = previous.get("archive")
        require(slot is None or slot in SLOTS, "Invalid recovery pointer")
        prior = state / "last-capture.json"
        if not opts.force and slot and (vault / slot).is_file() and prior.is_file():
            local = json.loads(prior.read_text())
            if (local.get("files") == fingerprint and local.get("generation") == previous.get("generation")
                    and local.get("archiveStamp") == stamp(vault / slot)):
                print("NEXIS already holds the latest committed catalogue.")
                return
        clear_leftovers()
        # The copy and its archive sit side by side. Never start one that would fill the disk renders also need.
        needed = 2 * sum(path.stat().st_size for path in watch) + SPARE
        free = shutil.disk_usage(tempfile.gettempdir()).free
        require(free >= needed, "This Mac needs %d GB free to back up the catalogue; %d GB is available"
                % (-(-needed // 1000 ** 3), free // 1000 ** 3))
        with tempfile.TemporaryDirectory(prefix=SCRATCH) as scratch:
            tmp = Path(scratch)
            members = stage_databases(support, tmp / "capture", files)
            for name, source in extras.items():
                dest = tmp / "capture" / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, dest)
                members[name] = dest
            with contextlib.closing(read_db(members["Support/" + REGISTRY.as_posix()])) as registry:
                project_ids = [row[0] for row in registry.execute("SELECT id FROM project")]
                require(set(project_ids) == {row[0] for row in project_rows(support / REGISTRY)}, "Project list changed during backup; retry")
                require(all(not (support / REGISTRY.with_name(i + ".sqlite")).exists() or
                            ("Support/" + REGISTRY.with_name(i + ".sqlite").as_posix()) in members for i in project_ids),
                        "A project opened during backup; retry")
                sources = [dict(zip(("project","path","status","catalogued","skipped"), row)) for row in
                           registry.execute("SELECT projectID,path,status,listed,skipped FROM source ORDER BY path")]
            report = {"format":1, "generation":str(uuid.uuid4()), "captured":dt.datetime.now(dt.timezone.utc).isoformat(),
                      "sources":sources, "files":{name:checksum(path) for name,path in members.items()}}
            archive = tmp / "Catalogue.zip"
            with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as z:
                for name, path in members.items():
                    z.write(path, name)
                z.writestr("Manifest.json", json.dumps(report, indent=2))
            slot = SLOTS[1] if slot == SLOTS[0] else SLOTS[0]
            staged = vault / (".catalogue-" + report["generation"] + ".partial")
            try:
                with archive.open("rb") as src, staged.open("xb") as dest:
                    shutil.copyfileobj(src, dest, BUFFER)
                    dest.flush()
                    os.fsync(dest.fileno())
                sha = checksum(archive)
                require(checksum(staged) == sha, "NEXIS read-back differs from the source archive")
                # Only recycle one of this tool's own two slots. Preserve any unrelated file.
                if (vault / slot).exists():
                    with zipfile.ZipFile(vault / slot) as old:
                        require(json.loads(old.read("Manifest.json")).get("format") == 1, "Unexpected file in recovery slot")
                os.replace(staged, vault / slot)
                pointer = {k:report[k] for k in ("generation","captured","sources")}
                pointer.update(archive=slot,sha256=sha)
                if previous:
                    pointer["previous"] = {key:previous[key] for key in ("archive","sha256","generation","captured")}
                store_json(latest,pointer)
                store_json(prior,dict(files=fingerprint,generation=report["generation"],archiveStamp=stamp(vault / slot)))
                print("Published and verified", vault / slot, report["captured"], flush=True)
            finally:
                staged.unlink(missing_ok=True)


def project_rows(registry):
    with contextlib.closing(read_db(registry)) as db:
        return db.execute("SELECT id FROM project").fetchall()


def restore(opts):
    vault = opts.directory.resolve()
    latest = json.loads((vault / "Latest.json").read_text())
    if opts.previous:
        require("previous" in latest, "No previous recovery snapshot is available yet")
        latest = latest["previous"]
    require(latest["archive"] in SLOTS, "Unknown recovery slot")
    # Copy once before checking: a subsequent scheduled backup can recycle an older slot.
    with tempfile.TemporaryDirectory(prefix="sam-restore-") as scratch:
        archive = Path(scratch) / "Catalogue.zip"
        shutil.copyfile(vault / latest["archive"], archive)
        require(checksum(archive) == latest["sha256"], "Archive checksum changed; retry or verify the previous slot")
        tree = Path(scratch) / "unpacked"
        manifest = unpack(archive, tree)
        require(manifest["generation"] == latest["generation"], "Recovery generation mismatch")
        if opts.command == "restore":
            home = opts.to.expanduser().resolve()
            if (tree/"Thumbnails").is_dir():
                (tree/"Movies").mkdir()
                (tree/"Thumbnails").rename(tree/"Movies"/"Thumbnails")
            destinations = [(tree/"Support", home/"Library/Application Support"/CURRENT),
                            (tree/"Movies", home/"Movies"/CURRENT)]
            for src,dest in destinations:
                parent = dest.parent
                require(not (parent/LEGACY).exists() and not (parent/CURRENT).exists(), "Restore needs a fresh S.A.M. location: " + str(parent))
            # Prepare on the target filesystem and publish only complete directory trees.
            with contextlib.ExitStack() as cleanup:
                ready = []
                for src,dest in destinations:
                    if not src.exists():
                        continue
                    dest.parent.mkdir(parents=True,exist_ok=True)
                    tmp = Path(cleanup.enter_context(tempfile.TemporaryDirectory(dir=dest.parent, prefix=".sam-restore-")))
                    shutil.copytree(src,tmp/"ready")
                    ready.append((tmp/"ready",dest))
                installed = []
                try:
                    for src,dest in ready:
                        require(not dest.exists(), "Destination appeared during restore")
                        src.rename(dest)
                        installed.append((src,dest))
                except BaseException:
                    for src,dest in reversed(installed):
                        dest.rename(src)
                    raise
            print("Restored S.A.M. editorial data under",home)
        print("Verified",len(manifest["files"]),"members of",latest["archive"],"captured",latest["captured"])


def watch(opts):
    support = support_folder(Path.home() / "Library/Application Support")
    status = support / STATUS
    config = json.loads((support / CONFIG).read_text())
    host = subprocess.check_output(["/usr/sbin/scutil","--get","LocalHostName"],text=True).strip()
    require(re.fullmatch(r"[A-Za-z0-9.-]+", host) and host not in (".",".."), "Invalid recovery host name")
    directory = Path(config["root"]) / host
    args = argparse.Namespace(directory=directory, mount=Path(config["mount"]),volume=config["volume"],force=False)
    while True:
        try:
            os.kill(opts.pid,0)
        except ProcessLookupError:
            return
        update = {"directory":str(directory),"checked":dt.datetime.now(dt.timezone.utc).isoformat()}
        try:
            capture(args)
            update["captured"] = json.loads((directory/"Latest.json").read_text())["captured"]
        except Exception as err:
            if stopping:
                return
            update["error"] = str(err)
            if status.is_file():
                update["captured"] = json.loads(status.read_text()).get("captured")
        store_json(status,update)
        for _ in range(30):
            time.sleep(10)
            try:
                os.kill(opts.pid,0)
            except ProcessLookupError:
                return


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    actions=parser.add_subparsers(dest="command",required=True)
    watcher=actions.add_parser("watch")
    watcher.add_argument("--pid",type=int,required=True)
    for name in ("backup","verify","restore"):
        action=actions.add_parser(name)
        action.add_argument("--directory",required=True,type=Path,help="This host's NEXIS recovery folder")
        if name=="backup":
            action.add_argument("--mount",required=True,type=Path)
            action.add_argument("--volume",required=True,help="Avid filesystem name, e.g. ATMOS:XR")
        if name=="backup":
            action.add_argument("--force",action="store_true")
        if name in ("restore","verify"):
            action.add_argument("--previous",action="store_true",help="Use the previous verified generation")
        if name=="restore":
            action.add_argument("--to",required=True,type=Path,help="Home directory with no existing S.A.M. installation data")
    opts=parser.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, stop)
    {"backup":capture, "watch":watch, "verify":restore, "restore":restore}[opts.command](opts)


if __name__ == "__main__":
    main()
