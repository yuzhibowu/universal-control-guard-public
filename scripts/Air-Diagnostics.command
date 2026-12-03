#!/bin/zsh
set -eu
task_root=${0:A:h}
/bin/zsh "${task_root}/collect-air-readonly.zsh"
