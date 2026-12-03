#!/usr/bin/env python3
"""Single research attempt. UC ByHost only; back up before TERM/import.

Not a production layout restore API. Never imports WindowServer preferences.
Requires a snapshot made on this same machine and macOS build.
"""
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
if sys.platform != "darwin" or len(sys.argv) not in (2, 3):
    sys.exit("Usage on macOS: restore-preference-experiment.py SNAPSHOT [--allow-kill|--freeze-before-import]")
if len(sys.argv) == 3 and sys.argv[2] not in {"--allow-kill", "--freeze-before-import"}:
    sys.exit("Unknown experiment mode")
source = Path(sys.argv[1]).resolve()
allow_kill = len(sys.argv) == 3 and sys.argv[2] == "--allow-kill"
freeze_before_import = len(sys.argv) == 3 and sys.argv[2] == "--freeze-before-import"
domain = "com.apple.universalcontrol"
records = []
paused = []


def command(argv, acceptable=(0,), timeout=30):
    p = subprocess.run(argv, capture_output=True, timeout=timeout)
    records.append({"at": datetime.datetime.now().astimezone().isoformat(), "argv": argv,
                    "exitCode": p.returncode, "stdout": p.stdout.decode(errors="replace"),
                    "stderr": p.stderr.decode(errors="replace")})
    if p.returncode not in acceptable:
        raise RuntimeError("Command failed: " + str(argv) + ": " + p.stderr.decode(errors="replace"))
    return p


def pids():
    p = command(["/usr/bin/pgrep", "-u", str(os.getuid()), "-x", "UniversalControl"], (0, 1))
    return [int(n) for n in p.stdout.split()]


os.umask(0o077)
evidence = ROOT / "evidence"
evidence.mkdir(mode=0o700, exist_ok=True)
# Separate manually requested experiments by at least 30 seconds, including
# failed TERM attempts. Never start overlapping experiments.
for previous in evidence.glob("*-restore-attempt/attempt.json"):
    prior = json.loads(previous.read_text())
    if any("action" in item for item in prior.get("records", [])):
        if time.time() - previous.stat().st_mtime < 30:
            sys.exit("Experiment cooldown active; no action performed")
lock = evidence / ".restore-experiment.lock"
try:
    lock.mkdir(mode=0o700)
except FileExistsError:
    sys.exit("Another experiment holds the lock; no action performed")
result_folder = ROOT / "evidence" / (datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + "-restore-attempt")
result_folder.mkdir(mode=0o700, exist_ok=False)
status = "failed"
try:
    manifest = json.loads((source / "manifest.json").read_text())
    if manifest.get("schemaVersion") != 1:
        raise RuntimeError("Unknown snapshot schema")
    current_os = command(["/usr/bin/sw_vers"]).stdout
    if current_os != (source / "macos.stdout").read_bytes():
        raise RuntimeError("macOS build differs from saved layout")
    byhost = {p.stem for p in (Path.home() / "Library/Preferences/ByHost").glob(domain + ".*.plist")}
    saved_hosts = {x["name"].removeprefix("disk-") for x in manifest["files"]
                   if x["name"].startswith("disk-" + domain + ".")}
    if not byhost or byhost != saved_hosts:
        raise RuntimeError("Host identity/file set differs from snapshot")
    target = source / (domain + "-currentHost.plist")
    data = target.read_bytes()
    record = next(x for x in manifest["files"] if x["name"] == domain + "-currentHost")
    if hashlib.sha256(data).hexdigest() != record["sha256"]:
        raise RuntimeError("Saved snapshot hash mismatch")
    saved = plistlib.loads(data)
    if not isinstance(saved, dict) or set(saved) != {"Configuration", "ConfigurationID", "HasShownControlNotification"}:
        raise RuntimeError("Unexpected preference keys; inspect before writing")
    # Fresh full diagnostic backup, with all failures recorded by the probe.
    command(["/usr/bin/python3", str(ROOT / "scripts/uc_probe.py"), "snapshot", "pre-restore",
             "--note", "Immediately before single UC ByHost restore experiment"])
    live = command(["/usr/bin/defaults", "-currentHost", "export", domain, "-"]).stdout
    plistlib.loads(live)
    (result_folder / "rollback-currentHost.plist").write_bytes(live)
    old = pids()
    expected_path = "/System/Library/CoreServices/UniversalControl.app/Contents/MacOS/UniversalControl"
    for pid in old:
        actual = command(["/bin/ps", "-p", str(pid), "-o", "comm="]).stdout.decode().strip()
        if actual != expected_path:
            raise RuntimeError("Unexpected process executable; refusing signal")
    if freeze_before_import:
        for pid in old:
            os.kill(pid, signal.SIGSTOP)
            paused.append(pid)
            records.append({"action": "STOP_for_controlled_import", "pid": pid})
    else:
        for pid in old:
            os.kill(pid, signal.SIGTERM)
            records.append({"action": "TERM", "pid": pid})
        deadline = time.monotonic() + 4
        while any(pid in pids() for pid in old) and time.monotonic() < deadline:
            time.sleep(0.1)
        remaining = [pid for pid in old if pid in pids()]
        if remaining and not allow_kill:
            raise RuntimeError("Old process still present; no import or KILL attempted")
        for pid in remaining:
            actual = command(["/bin/ps", "-p", str(pid), "-o", "comm="]).stdout.decode().strip()
            if actual != expected_path:
                raise RuntimeError("Process identity changed before KILL")
            os.kill(pid, signal.SIGKILL)
            records.append({"action": "KILL_after_TERM_timeout", "pid": pid})
        deadline = time.monotonic() + 2
        while any(pid in pids() for pid in old) and time.monotonic() < deadline:
            time.sleep(0.1)
        if any(pid in pids() for pid in old):
            raise RuntimeError("Old process did not exit; import skipped")
    records.append({"processesImmediatelyBeforeImport": pids()})
    command(["/usr/bin/defaults", "-currentHost", "import", domain, str(target)])
    check = command(["/usr/bin/defaults", "-currentHost", "export", domain, "-"]).stdout
    (result_folder / "immediate-readback.plist").write_bytes(check)
    records.append({"immediateReadbackEqualsSaved": plistlib.loads(check) == saved})
    if freeze_before_import:
        if plistlib.loads(check) != saved:
            raise RuntimeError("Import did not read back as saved; no restart")
        for pid in list(paused):
            os.kill(pid, signal.SIGKILL)
            paused.remove(pid)
            records.append({"action": "KILL_after_controlled_import", "pid": pid})
        deadline = time.monotonic() + 2
        while any(pid in pids() for pid in old) and time.monotonic() < deadline:
            time.sleep(0.1)
    if not pids():
        command(["/usr/bin/open", "-g", "/System/Library/CoreServices/UniversalControl.app"])
    time.sleep(8)
    records.append({"processesAfterEightSeconds": pids()})
    check = command(["/usr/bin/defaults", "-currentHost", "export", domain, "-"]).stdout
    (result_folder / "after-eight-seconds.plist").write_bytes(check)
    records.append({"eightSecondReadbackEqualsSaved": plistlib.loads(check) == saved})
    status = "commands_completed_visual_and_pointer_verification_pending"
except Exception as e:
    records.append({"error": str(e)})
    print("Experiment failed:", e)
    try:
        if not pids():
            command(["/usr/bin/open", "-g", "/System/Library/CoreServices/UniversalControl.app"])
    except Exception as recovery_error:
        records.append({"relaunchError": str(recovery_error)})
finally:
    for pid in paused:
        try:
            actual = command(["/bin/ps", "-p", str(pid), "-o", "comm="], (0, 1)).stdout.decode().strip()
            if actual == expected_path:
                os.kill(pid, signal.SIGCONT)
                records.append({"action": "CONT_cleanup", "pid": pid})
        except ProcessLookupError:
            pass
    (result_folder / "attempt.json").write_text(json.dumps({"source": str(source), "status": status,
                                                             "records": records}, ensure_ascii=False, indent=2) + "\n")
    print(result_folder)
    print(status)
    lock.rmdir()
if status == "failed":
    sys.exit(1)
