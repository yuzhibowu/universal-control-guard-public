#!/usr/bin/env python3
"""Install an already-built mini update, preserving data and UC processes."""
from pathlib import Path
import datetime, json, os, plistlib, signal, subprocess, time, shutil

root = Path(__file__).resolve().parents[1]
source = root / 'build/通用控制结界.app'
target = Path('/Applications/通用控制结界.app')
info = plistlib.loads((source / 'Contents/Info.plist').read_bytes())
assert info['CFBundleIdentifier'] == 'local.ucguard.menubar'
assert target.is_dir(), 'Use this script only to update an existing installation'
log = Path.home() / 'Library/Application Support/通用控制结界/runtime/app.ndjson'
entries = [json.loads(line) for line in log.read_text().splitlines() if line.strip()]
starts = [i for i, entry in enumerate(entries) if entry.get('event') == 'manualRecoveryStarted']
if starts:
    index = starts[-1]
    elapsed = datetime.datetime.now(datetime.timezone.utc) - datetime.datetime.fromisoformat(entries[index]['time'].replace('Z', '+00:00'))
    completed = any(e.get('event') in ('restartFinished', 'recoveryFailed') for e in entries[index + 1:])
    if not completed and elapsed.total_seconds() < 130:
        raise RuntimeError('Recovery is active; update postponed')

def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True)

def identity(pid):
    result = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'uid=,lstart=,comm='], capture_output=True, text=True)
    text = result.stdout.strip()
    if result.returncode != 0 or not text:
        return None
    if text.split()[0] == str(os.getuid()) and text.endswith(str(target / 'Contents/MacOS/UCGuard')):
        return text
    return None

run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(source))
pids = subprocess.run(['/usr/bin/pgrep', '-u', str(os.getuid()), '-x', 'UCGuard'], capture_output=True, text=True).stdout.split()
own = {int(pid): identity(int(pid)) for pid in pids}
own = {pid: value for pid, value in own.items() if value}
stamp = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).strftime('%Y%m%d-%H%M%S')
version = plistlib.loads((target / 'Contents/Info.plist').read_bytes())['CFBundleShortVersionString']
backup = root / f'build/previous-installations/{version}-{stamp}.app'
staged = Path('/Applications') / f'.ucguard-stage-{stamp}.app'
previous = Path('/Applications') / f'.ucguard-previous-{stamp}.app'
assert not staged.exists() and not previous.exists()
backup.parent.mkdir(parents=True, exist_ok=True)
run('/usr/bin/ditto', str(target), str(backup))
run('/usr/bin/ditto', str(source), str(staged))
run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(staged))

def uc_pids():
    return subprocess.run(['/usr/bin/pgrep', '-u', str(os.getuid()), '-x', 'UniversalControl'], capture_output=True, text=True).stdout.strip()

uc_before = uc_pids()
for pid, value in own.items():
    if identity(pid) != value:
        continue
    os.kill(pid, signal.SIGTERM)
    end = time.monotonic() + 4
    while time.monotonic() < end:
        if identity(pid) != value:
            break
        time.sleep(0.1)
    else:
        raise RuntimeError('App did not exit; existing installation retained')
os.rename(target, previous)
try:
    os.rename(staged, target)
except BaseException:
    os.rename(previous, target)
    raise
shutil.rmtree(previous)
target.touch()
run('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister', '-f', str(target))
run('/usr/bin/mdimport', str(target))
run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(target))
print(json.dumps({'installedVersion': info['CFBundleShortVersionString'], 'backup': str(backup), 'UCBefore': uc_before, 'UCAfter': uc_pids(), 'pairingDataChanged': False}, ensure_ascii=False))
