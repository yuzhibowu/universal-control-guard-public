#!/bin/zsh
set -eu
task_root=${0:A:h:h}
task_app="${task_root}/build/通用控制结界.app"
/bin/mkdir -p "${task_app}/Contents/MacOS" "${task_app}/Contents/Resources"
/usr/bin/xcrun swiftc -swift-version 5 -O -module-cache-path /private/tmp/ucguard-swift-cache \
  "${task_root}/app/CompanionProtocol.swift" "${task_root}/app/CompanionNetwork.swift" "${task_root}/app/CompanionSetup.swift" \
  "${task_root}/app/RecoveryHotKey.swift" \
  "${task_root}/app/EdgeRecovery.swift" \
  "${task_root}/app/Diagnostics.swift" \
  "${task_root}/app/ReverseIntentGate.swift" \
  "${task_root}/app/ConnectionEvidence.swift" "${task_root}/app/AutomaticRecovery.swift" "${task_root}/app/ConnectionStatus.swift" "${task_root}/app/Services.swift" "${task_root}/app/Coordinator.swift" "${task_root}/app/BarrierMark.swift" "${task_root}/app/ConnectionGuide.swift" "${task_root}/app/Main.swift" \
  -o "${task_app}/Contents/MacOS/UCGuard"
/usr/bin/xcrun swift -module-cache-path /private/tmp/ucguard-swift-cache \
  "${task_root}/scripts/build-icon.swift" "${task_root}/assets/barrier-logo.png" \
  "${task_app}/Contents/Resources/AppIcon.icns"
/usr/bin/python3 - "${task_app}" "${task_root}" <<'PY'
import plistlib,sys
from pathlib import Path
app,root=map(Path,sys.argv[1:])
info={'CFBundleExecutable':'UCGuard','CFBundleIdentifier':'local.ucguard.menubar',
      'CFBundleName':'通用控制结界','CFBundleDisplayName':'通用控制结界',
      'CFBundlePackageType':'APPL','CFBundleShortVersionString':'0.5.0','CFBundleVersion':'18',
      'CFBundleIconFile':'AppIcon.icns',
      'NSLocalNetworkUsageDescription':'寻找已配对的结界配套助手，协助两台电脑恢复通用控制。',
      'NSBonjourServices':['_ucguard._tcp'],
      'LSUIElement':True,'LSMinimumSystemVersion':'15.0'}
(app/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
import shutil
resources=app/'Contents/Resources'
(resources/'research').mkdir(parents=True,exist_ok=True)
(resources/'scripts').mkdir(parents=True,exist_ok=True)
for name in ['可行性报告.md','双机后续验证.md','reference-audit.json','Air-只读采集工具.zip']:
    shutil.copy2(root/'research'/name,resources/'research'/name)
shutil.copy2(root/'scripts/collect-air-readonly.zsh',resources/'scripts/collect-air-readonly.zsh')
shutil.copy2(root/'README.md',resources/'README.md')
shutil.copy2(root/'LICENSE',resources/'LICENSE')
helper=root/'build/结界配套助手.app'
(helper/'Contents/MacOS').mkdir(parents=True,exist_ok=True)
(helper/'Contents/Resources').mkdir(parents=True,exist_ok=True)
shutil.copy2(app/'Contents/MacOS/UCGuard',helper/'Contents/MacOS/UCGuard')
shutil.copy2(resources/'AppIcon.icns',helper/'Contents/Resources/AppIcon.icns')
helper_info=dict(info,CFBundleIdentifier='local.ucguard.companion',CFBundleName='结界配套助手',CFBundleDisplayName='结界配套助手')
(helper/'Contents/Info.plist').write_bytes(plistlib.dumps(helper_info))
import subprocess
subprocess.run(['/usr/bin/codesign','--force','--sign','-',str(helper)],check=True)
nested=resources/'结界配套助手.app'
if nested.exists(): shutil.rmtree(nested)
shutil.copytree(helper,nested)
PY
/usr/bin/codesign --force --sign - "${task_app}"
print -r -- "${task_app}"
