#!/usr/bin/env python3
"""Mirror verified StradaXR ingest batches to a mounted NEXIS workspace."""
import argparse
import contextlib
import ctypes
import datetime
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata
import uuid
from dataclasses import dataclass


STATION = Path.home() / "Library/Application Support/StradaXR Ingest"
CONFIG = "Ingest Station.json"
CHUNK = 4 * 1024 * 1024
JSON_LIMIT = 16 * 1024 * 1024
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
READ_FILE = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC
IPHONES = {"CAM01", "CAM02", "CAM03", "CAM IVAN", "CAM GHALIA"}
PYXIS = {"PYX01", "PYX02", "PYX03"}
UNSUPPORTED = {errno.ENOTSUP, errno.ENOSYS, errno.EINVAL}


class MirrorError(Exception):
    """A batch requires attention before it can publish."""


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode("utf-8")


def sync_directory(fd):
    try:
        os.fsync(fd)
    except OSError as error:
        # AvidUnityISIS implements file fsync and rejects directory fsync.
        if error.errno not in UNSUPPORTED | {errno.EISDIR}:
            raise


def atomic_json(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="wb", prefix=".mirror-", delete=False) as tmp:
        stage = Path(tmp.name)
        try:
            tmp.write(json_bytes(value))
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(stage, path)
            with opened(path.parent, DIRECTORY) as parent:
                sync_directory(parent)
        finally:
            stage.unlink(missing_ok=True)


def load_json(path):
    with opened(path, READ_FILE) as fd:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > JSON_LIMIT:
            raise MirrorError(f"Invalid JSON file {path.name}")
        with os.fdopen(os.dup(fd), "rb") as data:
            raw = data.read(JSON_LIMIT + 1)
    if len(raw) > JSON_LIMIT:
        raise MirrorError(f"JSON file too large: {path.name}")
    return json.loads(raw), digest(raw)


def components(path):
    if not isinstance(path, str) or "\0" in path or "\\" in path:
        raise MirrorError("Invalid receipt path")
    parts = tuple(path.split("/"))
    if any(part in {"", ".", ".."} for part in parts):
        raise MirrorError("Receipt path is not canonical")
    return parts


def batch_components(batch):
    parts = components(batch)
    iphone = len(parts) == 4 and parts[0] == "iPhones" and parts[1] in IPHONES
    pyxis = len(parts) == 3 and parts[0] in PYXIS
    if not (iphone or pyxis):
        raise MirrorError("Invalid ingest batch folder")
    try:
        date = datetime.date.fromisoformat(parts[-2])
        identifier = uuid.UUID(parts[-1])
    except ValueError as error:
        raise MirrorError("Invalid ingest batch date or ID") from error
    if date.isoformat() != parts[-2] or str(identifier) != parts[-1].lower():
        raise MirrorError("Noncanonical ingest batch date or ID")
    return parts


def file_key(parts):
    return tuple(unicodedata.normalize("NFC", part).casefold() for part in parts)


@dataclass(frozen=True)
class Volume:
    path: str
    identity: str

    @classmethod
    def decode(cls, value):
        if not isinstance(value, dict):
            raise MirrorError("Invalid station volume")
        path = value.get("path")
        identity = value.get("identity")
        if not isinstance(path, str) or not path.startswith("/Volumes/") or len(components(path[9:])) != 1:
            raise MirrorError("Expected a configured volume directly under /Volumes")
        if not isinstance(identity, str) or not identity.strip() or "\n" in identity:
            raise MirrorError("Invalid station volume identity")
        return cls(path, identity)


@dataclass(frozen=True)
class FileReceipt:
    volume: Volume
    suffix: tuple
    relative: tuple
    size: int
    sha256: str


def parse_receipt(raw, roots):
    if not isinstance(raw, dict) or type(raw.get("version")) is not int or raw["version"] != 1:
        raise MirrorError("Unsupported mirror receipt version")
    batch = batch_components(raw.get("batch"))
    records = raw.get("files")
    if not isinstance(records, list) or not records:
        raise MirrorError("Mirror receipt contains no files")
    files = []
    used = set()
    for entry in records:
        if not isinstance(entry, dict):
            raise MirrorError("Malformed file receipt")
        relative = components(entry.get("relativePath"))
        if relative[:len(batch)] != batch or len(relative) <= len(batch):
            raise MirrorError("Receipt file is outside the assigned batch")
        source = entry.get("sourcePath")
        suffix = relative[len(batch):]
        matches = [volume for volume in roots if source == volume.path + "/" + "/".join(relative)]
        if len(matches) != 1:
            raise MirrorError("Receipt source is outside the configured ingest volumes")
        size, checksum = entry.get("size"), entry.get("sha256")
        if type(size) is not int or size < 0 or not isinstance(checksum, str) or not re.fullmatch(r"[0-9a-f]{64}", checksum):
            raise MirrorError("Invalid receipt size or SHA-256")
        key = file_key(suffix)
        if key in used:
            raise MirrorError("Duplicate destination name in receipt")
        used.add(key)
        files.append(FileReceipt(matches[0], suffix, relative, size, checksum))
    for key in used:
        if any(key[:n] in used for n in range(1, len(key))):
            raise MirrorError("Receipt has a file and folder at the same destination")
    if len({item.volume for item in files}) != 1:
        raise MirrorError("A verified batch must belong to one ingest volume")
    return batch, files


@contextlib.contextmanager
def opened(path, flags, mode=0o600, parent=None):
    fd = os.open(path, flags, mode, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def check_mount(volume):
    records = subprocess.check_output(["/sbin/mount"], text=True, timeout=10).splitlines()
    suffix = " on " + volume.path + " ("
    matching = [line.split(suffix, 1) for line in records if suffix in line]
    if len(matching) != 1:
        raise MirrorError(f"Waiting for {volume.path} to mount")
    if volume.identity.startswith("uuid:"):
        info = plistlib.loads(subprocess.check_output(
            ["/usr/sbin/diskutil", "info", "-plist", volume.path], timeout=10))
        actual = "uuid:" + str(info.get("VolumeUUID", ""))
        if actual.lower() != volume.identity.lower() or info.get("MountPoint") != volume.path:
            raise MirrorError(f"The mounted disk at {volume.path} has a different identity")
    elif matching[0][0] != volume.identity:
        raise MirrorError(f"The share at {volume.path} has a different identity")
    if volume.path == "/Volumes/SAM" and not matching[0][1].startswith("AvidUnityISIS,"):
        raise MirrorError("Waiting for the NEXIS SAM workspace at /Volumes/SAM")


@contextlib.contextmanager
def mounted(volume):
    check_mount(volume)
    with opened(volume.path, DIRECTORY) as fd:
        check_mount(volume)
        if os.fstat(fd).st_dev != os.stat(volume.path, follow_symlinks=False).st_dev:
            raise MirrorError(f"{volume.path} was remounted; retrying")
        yield fd


@contextlib.contextmanager
def walk_dir(root, parts, *, create=False):
    device = os.fstat(root).st_dev
    with contextlib.ExitStack() as stack:
        fd = root
        for part in parts:
            if create:
                try:
                    os.mkdir(part, 0o700, dir_fd=fd)
                    sync_directory(fd)
                except FileExistsError:
                    pass
            fd = stack.enter_context(opened(part, DIRECTORY, parent=fd))
            if os.fstat(fd).st_dev != device:
                raise MirrorError("A path crosses into a different mounted volume")
        yield fd


def file_info(fd, device, size):
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_dev != device or info.st_size != size:
        raise MirrorError("Expected a regular file with the receipt size")
    return info


def signature(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def no_cache(fd):
    if sys.platform == "darwin":
        with contextlib.suppress(OSError):
            fcntl.fcntl(fd, 48, 1)  # F_NOCACHE


def check_data(directory, name, entry):
    with opened(name, READ_FILE, parent=directory) as fd:
        no_cache(fd)
        info = file_info(fd, os.fstat(directory).st_dev, entry.size)
        sha = hashlib.sha256()
        while data := os.read(fd, CHUNK):
            sha.update(data)
        current = os.stat(name, dir_fd=directory, follow_symlinks=False)
        if sha.hexdigest() != entry.sha256 or signature(current) != signature(info):
            raise MirrorError(f"Checksum or file identity changed: {'/'.join(entry.relative)}")


def read_prefix(fd, length):
    result = bytearray()
    while len(result) < length:
        chunk = os.read(fd, length - len(result))
        if not chunk:
            break
        result.extend(chunk)
    return result


def write_all(fd, data):
    pending = memoryview(data)
    while pending:
        written = os.write(fd, pending)
        if written == 0:
            raise MirrorError("Short write staging the mirror")
        pending = pending[written:]


def exists(parent, name):
    try:
        os.stat(name, dir_fd=parent, follow_symlinks=False)
        return True
    except FileNotFoundError:
        return False


def publish(source_fd, source_name, target_fd, target_name):
    # Darwin supports atomic exclusive renames on local filesystems. Some NEXIS
    # deployments only accept an ordinary rename. The fallback is used inside
    # private staging or to publish a UUID batch; it cannot replace a nonempty batch.
    if exists(target_fd, target_name):
        raise MirrorError(f"Destination already exists: {target_name}")
    if sys.platform == "darwin":
        call = getattr(ctypes.CDLL(None, use_errno=True), "renameatx_np", None)
        if call:
            call.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
            call.restype = ctypes.c_int
            if call(source_fd, os.fsencode(source_name), target_fd, os.fsencode(target_name), 4) == 0:
                sync_directory(target_fd)
                return
            code = ctypes.get_errno()
            if code not in UNSUPPORTED:
                raise OSError(code, os.strerror(code), target_name)
    if exists(target_fd, target_name):
        raise MirrorError(f"Destination already exists: {target_name}")
    os.rename(source_name, target_name, src_dir_fd=source_fd, dst_dir_fd=target_fd)
    sync_directory(target_fd)


def stage_file(source_root, batch_fd, scratch_fd, entry):
    with walk_dir(batch_fd, entry.suffix[:-1], create=True) as dest:
        name = entry.suffix[-1]
        if exists(dest, name):
            check_data(dest, name, entry)
            return signature(os.stat(name, dir_fd=dest, follow_symlinks=False))
        partial = digest("/".join(entry.suffix).encode("utf-8")) + ".partial"
        with walk_dir(source_root, entry.relative[:-1]) as source_parent:
            base = entry.relative[-1]
            with opened(base, READ_FILE, parent=source_parent) as source:
                original = file_info(source, os.fstat(source_root).st_dev, entry.size)
                flags = os.O_RDWR | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC
                if not exists(scratch_fd, partial):
                    flags |= os.O_CREAT | os.O_EXCL
                with opened(partial, flags, parent=scratch_fd) as target:
                    current = os.fstat(target)
                    if not stat.S_ISREG(current.st_mode) or current.st_dev != os.fstat(scratch_fd).st_dev or current.st_size > entry.size or current.st_nlink != 1:
                        raise MirrorError("Invalid mirror staging file")
                    sha = hashlib.sha256()
                    remaining = current.st_size
                    written = 0
                    while data := os.read(source, CHUNK):
                        if written + len(data) > entry.size:
                            raise MirrorError(f"The ingest source grew: {'/'.join(entry.relative)}")
                        sha.update(data)
                        overlap = min(len(data), remaining)
                        if overlap and read_prefix(target, overlap) != data[:overlap]:
                            raise MirrorError(f"The partial copy differs: {'/'.join(entry.relative)}")
                        remaining -= overlap
                        write_all(target, data[overlap:])
                        written += len(data)
                    read_back_source = os.stat(base, dir_fd=source_parent, follow_symlinks=False)
                    if remaining or written != entry.size or sha.hexdigest() != entry.sha256 or signature(read_back_source) != signature(original):
                        raise MirrorError(f"The ingest source differs from its receipt: {'/'.join(entry.relative)}")
                    os.fsync(target)
                check_data(scratch_fd, partial, entry)
                # Files move only within this job's private staging tree. The
                # operator-facing destination is published as one directory.
                publish(scratch_fd, partial, dest, name)
                return signature(os.stat(name, dir_fd=dest, follow_symlinks=False))


def verify_batch(directory, entries, progress, *, prefix):
    for number, entry in enumerate(entries, 1):
        progress(f"{prefix} {number}/{len(entries)}", "/".join(entry.relative))
        with walk_dir(directory, entry.suffix[:-1]) as parent:
            check_data(parent, entry.suffix[-1], entry)


def mirror_batch(raw, roots, target, progress, *, mount=mounted, verify_mount=check_mount):
    batch, files = parse_receipt(raw, roots)
    job_key = digest(json_bytes(raw))
    with mount(target) as mirror:
        # Check for an already-published batch before touching the source. A job
        # that was interrupted after publication can complete after the disk ejects.
        with walk_dir(mirror, batch[:-1], create=True) as final_parent:
            if exists(final_parent, batch[-1]):
                with walk_dir(final_parent, batch[-1:]) as final:
                    verify_batch(final, files, progress, prefix="Checking published file")
                return
        with mount(files[0].volume) as source:
            with walk_dir(mirror, (".strada-mirror-stage", job_key), create=True) as job:
                with walk_dir(job, ("batch",), create=True) as staged, walk_dir(job, ("parts",), create=True) as scratch:
                    verified = []
                    for number, entry in enumerate(files, 1):
                        progress(f"Copying and verifying {number}/{len(files)}", "/".join(entry.relative))
                        verified.append(stage_file(source, staged, scratch, entry))
                    for entry, stamp in zip(files, verified):
                        with walk_dir(staged, entry.suffix[:-1]) as directory:
                            current = os.stat(entry.suffix[-1], dir_fd=directory, follow_symlinks=False)
                            if signature(current) != stamp:
                                raise MirrorError("A verified staged file changed before publication")
                # Recheck mount identity and publish all checked files together.
                verify_mount(target)
                if os.fstat(mirror).st_dev != os.stat(target.path, follow_symlinks=False).st_dev:
                    raise MirrorError("The NEXIS workspace was remounted; retrying")
                with walk_dir(mirror, batch[:-1]) as final_parent:
                    publish(job, "batch", final_parent, batch[-1])
                with contextlib.suppress(OSError):
                    os.rmdir("parts", dir_fd=job)
            with contextlib.suppress(OSError):
                with walk_dir(mirror, (".strada-mirror-stage",)) as staging:
                    os.rmdir(job_key, dir_fd=staging)


def station_layout(path):
    raw, _ = load_json(path)
    if not isinstance(raw, dict) or not isinstance(raw.get("roots"), list) or not raw["roots"]:
        raise MirrorError("The ingest station configuration has no ingest volumes")
    roots = [Volume.decode(root) for root in raw["roots"]]
    target = Volume.decode(raw.get("mirrorRoot"))
    if target != Volume("/Volumes/SAM", "ATMOS:SAM"):
        raise MirrorError("The configured mirror must be ATMOS:SAM at /Volumes/SAM")
    if len({root.path for root in roots}) != len(roots) or any(root.path == target.path for root in roots):
        raise MirrorError("The station configuration has overlapping ingest and mirror destinations")
    return roots, target


def drain(station):
    queue = station / "Mirror Queue"
    completed = station / "Mirror Completed"
    status = station / "Mirror Status.json"
    try:
        roots, target = station_layout(station / CONFIG)
    except (OSError, ValueError, MirrorError, subprocess.SubprocessError) as error:
        atomic_json(status, {"checkedAt": now(), "state": "waiting", "error": str(error)})
        return
    queue.mkdir(exist_ok=True)
    completed.mkdir(exist_ok=True)
    problems = []
    mirrored = 0
    jobs = sorted(queue.glob("*.json"))
    already_mirrored = 0
    for job in jobs:
        receipt = completed / job.name
        try:
            raw, job_digest = load_json(job)
            if receipt.is_file():
                recorded, _ = load_json(receipt)
                if isinstance(recorded, dict) and recorded.get("receiptSHA256") == job_digest:
                    already_mirrored += 1
                    continue

            def report(phase, file):
                atomic_json(status, {"checkedAt": now(), "state": "working", "batch": raw["batch"],
                                     "currentFile": file, "phase": phase})

            mirror_batch(raw, roots, target, report)
            atomic_json(receipt, {"version": 1, "receiptSHA256": job_digest, "verifiedAt": now(),
                                  "batch": raw["batch"], "files": raw["files"]})
            mirrored += 1
        except (OSError, ValueError, MirrorError, subprocess.SubprocessError) as error:
            problems.append({"receipt": job.name, "error": str(error)})
    atomic_json(status, {"checkedAt": now(), "state": "waiting" if problems else "idle",
                         "receiptCount": len(jobs), "mirroredCount": already_mirrored + mirrored,
                         "mirroredThisPass": mirrored, "pendingErrors": len(problems), "errors": problems[:20]})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", type=Path, default=STATION)
    parser.add_argument("--once", action="store_true")
    parser.add_argument("--interval", type=float, default=10)
    args = parser.parse_args()
    if args.interval < 1:
        parser.error("--interval must be at least one second")
    os.umask(0o077)
    station = args.state.expanduser()
    station.mkdir(mode=0o700, parents=True, exist_ok=True)
    with opened(station / "Mirror Worker.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC) as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        while True:
            drain(station)
            if args.once:
                return
            time.sleep(args.interval)


if __name__ == "__main__":
    main()
