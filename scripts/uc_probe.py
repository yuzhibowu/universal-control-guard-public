#!/usr/bin/env python3
"""Read-only UC research: versioned snapshots and structural diffs. No restore."""
import argparse
import datetime as dt
import difflib
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
DOMAINS = ("com.apple.universalcontrol", "com.apple.windowserver.displays")
PROCESSES = ("UniversalControl", "rapportd", "sharingd", "SidecarRelay", "useractivityd")


def run(argv, timeout=30):
    try:
        p = subprocess.run(argv, capture_output=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except (OSError, subprocess.TimeoutExpired) as e:
        return -1, b"", str(e).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def decode(value, depth=0):
    """Keep data fingerprints; recursively decode embedded plists for inspection."""
    if depth > 20:
        return {"$depthLimit": True}
    if isinstance(value, bytes):
        out = {"$dataLength": len(value), "$sha256": sha(value)}
        if value.startswith((b"bplist", b"<?xml", b"<plist")):
            try:
                out["$plist"] = decode(plistlib.loads(value), depth + 1)
            except (ValueError, plistlib.InvalidFileException, OverflowError) as e:
                out["$decodeError"] = str(e)
        return out
    if isinstance(value, dict):
        return {str(k): decode(v, depth + 1) for k, v in sorted(value.items())}
    if isinstance(value, (list, tuple)):
        return [decode(v, depth + 1) for v in value]
    if isinstance(value, plistlib.UID):
        return {"$uid": value.data}
    if isinstance(value, dt.datetime):
        return {"$date": value.isoformat()}
    return value


def write_json(path, obj):
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2, sort_keys=True) + "\n")
    path.chmod(0o600)


def snapshot(args):
    if sys.platform != "darwin":
        raise ValueError("Live capture requires macOS")
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,48}", args.label):
        raise ValueError("Use a simple label, such as baseline, A or B")
    now = dt.datetime.now(dt.timezone(dt.timedelta(hours=8)))
    folder = ROOT / "evidence" / (now.strftime("%Y%m%d-%H%M%S-%f") + "-" + args.label)
    folder.mkdir(mode=0o700, parents=True, exist_ok=False)
    manifest = {"schemaVersion": 1, "capturedAt": now.isoformat(), "label": args.label,
                "note": args.note, "purpose": "diagnostic; not proof of layout or connection",
                "readOnly": True, "commands": [], "files": [], "errors": []}

    def capture(name, argv, timeout=30):
        rc, out, err = run(argv, timeout)
        (folder / (name + ".stdout")).write_bytes(out)
        (folder / (name + ".stderr")).write_bytes(err)
        manifest["commands"].append({"name": name, "argv": argv, "exitCode": rc})
        if rc != 0:
            manifest["errors"].append({"name": name, "exitCode": rc,
                                       "stderr": err.decode(errors="replace")[:1500]})
        return rc, out

    def record_plist(name, data, source):
        entry = {"name": name, "source": source, "bytes": len(data), "sha256": sha(data)}
        (folder / (name + ".plist")).write_bytes(data)
        try:
            obj = plistlib.loads(data)
            write_json(folder / (name + ".decoded.json"), decode(obj))
            entry["keys"] = sorted(obj) if isinstance(obj, dict) else []
        except Exception as e:
            entry["parseError"] = str(e)
            manifest["errors"].append({"name": name, "parseError": str(e)})
        manifest["files"].append(entry)

    capture("macos", ["/usr/bin/sw_vers"])
    capture("hardware", ["/usr/sbin/sysctl", "-n", "hw.model", "machdep.cpu.brand_string"])
    capture("awdl", ["/sbin/ifconfig", "awdl0"])
    for proc in PROCESSES:
        capture("process-" + proc, ["/usr/bin/pgrep", "-u", str(os.getuid()), "-x", proc])
    capture("launchd-ensemble", ["/bin/launchctl", "print", "gui/%d/com.apple.ensemble" % os.getuid()])
    prefs = Path.home() / "Library/Preferences"
    for domain in DOMAINS:
        for scope in ("user", "currentHost"):
            name = domain + "-" + scope
            argv = ["/usr/bin/defaults"]
            if scope == "currentHost":
                argv.append("-currentHost")
            rc, out = capture(name, argv + ["export", domain, "-"])
            if rc == 0:
                record_plist(name, out, "defaults export (" + scope + ")")
        paths = [prefs / (domain + ".plist")]
        paths += sorted((prefs / "ByHost").glob(domain + ".*.plist"))
        for path in paths:
            if not path.exists():
                continue
            try:
                record_plist("disk-" + path.stem, path.read_bytes(), str(path))
            except OSError as e:
                manifest["errors"].append({"source": str(path), "readError": str(e)})
    # WindowServer is diagnostic only: never write or import this domain.
    for path in (Path("/Library/Preferences/com.apple.windowserver.plist"),
                 Path("/Library/Preferences/com.apple.windowserver.displays.plist")):
        if path.exists():
            try:
                record_plist("system-" + path.stem, path.read_bytes(), str(path))
            except OSError as e:
                manifest["errors"].append({"source": str(path), "readError": str(e)})
    if args.logs:
        predicate = ('subsystem == "com.apple.universalcontrol" OR '
                     '(process == "rapportd" AND (eventMessage CONTAINS[c] "AWDL" OR '
                     'eventMessage CONTAINS[c] "Endpoint state changed"))')
        capture("unified-log", ["/usr/bin/log", "show", "--last", str(args.minutes) + "m",
                                "--style", "ndjson", "--info", "--predicate", predicate], 60)
    for path in folder.iterdir():
        path.chmod(0o600)
    write_json(folder / "manifest.json", manifest)
    print(folder)
    print("Files:", len(manifest["files"]), "Read errors/missing processes:", len(manifest["errors"]))
    print("Layout restoration remains unverified. See manifest.json for all exit codes.")


def compare(args):
    a, b = Path(args.a), Path(args.b)
    for folder in (a, b):
        if not (folder / "manifest.json").is_file():
            raise ValueError("Not a probe snapshot: " + str(folder))
    names = sorted({p.name for folder in (a, b) for p in folder.glob("*.decoded.json")})
    count = 0
    for name in names:
        left = (a / name).read_text().splitlines(True) if (a / name).exists() else ["<not captured>\n"]
        right = (b / name).read_text().splitlines(True) if (b / name).exists() else ["<not captured>\n"]
        if left != right:
            count += 1
            sys.stdout.writelines(difflib.unified_diff(left, right, fromfile=str(a / name),
                                                       tofile=str(b / name)))
    print("Changed decoded snapshots:", count)
    print("A preference change is a candidate, not proof that restore works.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    snap = sub.add_parser("snapshot")
    snap.add_argument("label")
    snap.add_argument("--note", default="")
    snap.add_argument("--logs", action="store_true")
    snap.add_argument("--minutes", type=int, choices=range(1, 121), default=15)
    diff = sub.add_parser("diff")
    diff.add_argument("a")
    diff.add_argument("b")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        snapshot(args) if args.command == "snapshot" else compare(args)
    except Exception as e:
        parser.exit(1, "Probe failed: " + str(e) + "\n")


if __name__ == "__main__":
    main()
