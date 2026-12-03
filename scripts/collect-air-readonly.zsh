#!/bin/zsh
# Portable read-only collector for the second Mac. Uses only shipped macOS tools.
set -eu
umask 077
task_root=${0:A:h}
task_stamp=$(/bin/date '+%Y%m%d-%H%M%S')
task_reports="${HOME}/UCGuard-Diagnostics"
/bin/mkdir -p "${task_reports}"
task_output=$(/usr/bin/mktemp -d "${task_reports}/${task_stamp}-Air-readonly-XXXXXX")

record() {
  local name="$1"
  shift
  local result=0
  "$@" > "${task_output}/${name}.stdout" 2> "${task_output}/${name}.stderr" || result=$?
  printf '%s\t%d\n' "$name" "$result" >> "${task_output}/exit-codes.tsv"
}

record macos /usr/bin/sw_vers
record hardware /usr/sbin/sysctl -n hw.model machdep.cpu.brand_string
record awdl /sbin/ifconfig awdl0
record vpn /usr/sbin/scutil --nc list
record proxy /usr/sbin/scutil --proxy
record power /usr/bin/pmset -g custom
record handoff /usr/bin/defaults export com.apple.coreservices.useractivityd -
task_wifi_interface=$(/usr/sbin/networksetup -listallhardwareports | /usr/bin/awk '/Hardware Port: Wi-Fi/{getline; print $2; exit}')
if [[ -n "${task_wifi_interface}" ]]; then
  record wifi-power /usr/sbin/networksetup -getairportpower "${task_wifi_interface}"
fi
record bluetooth /usr/sbin/system_profiler SPBluetoothDataType -detailLevel mini
record launchd /bin/launchctl print "gui/$(/usr/bin/id -u)/com.apple.ensemble"
for task_proc in UniversalControl rapportd sharingd SidecarRelay useractivityd; do
  record "process-${task_proc}" /usr/bin/pgrep -u "$(/usr/bin/id -u)" -x "$task_proc"
done
for task_domain in com.apple.universalcontrol com.apple.windowserver.displays; do
  record "${task_domain}-user" /usr/bin/defaults export "$task_domain" -
  record "${task_domain}-currentHost" /usr/bin/defaults -currentHost export "$task_domain" -
  for task_file in "$HOME/Library/Preferences/ByHost/${task_domain}."*.plist(N); do
    /bin/cp -p "$task_file" "${task_output}/disk-${task_file:t}"
    /bin/chmod 600 "${task_output}/disk-${task_file:t}"
  done
done
record unified-log /usr/bin/log show --last 15m --style ndjson --info --predicate 'process == "UniversalControl" OR subsystem == "com.apple.universalcontrol" OR (process == "rapportd" AND eventMessage CONTAINS "UniversalControl")'
print -r -- 'Read-only snapshot. Layout and connection success require user confirmation.' > "${task_output}/purpose.txt"
print -r -- "$task_output"
/usr/bin/ditto -c -k --keepParent "${task_output}" "${task_output}.zip"
print -r -- "诊断压缩包：${task_output}.zip"
print -r -- '采集完成：未修改偏好设置、未重启服务、未改变网络。'
