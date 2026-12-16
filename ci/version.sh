#!/bin/bash
# Watcher's version for the checked-out commit, the same on GitHub and on the Mac. Prints "VERSION BUILD":
#   BUILD    the number of commits plus 100 (above the old GitHub run numbers, so builds keep counting up)
#   VERSION  project.yml's MARKETING_VERSION with the build added: 1.1 -> 1.1.137
# The app shows it as "1.1 (137)".
set -euo pipefail
cd "$(dirname "$0")/.."
base=$(sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\([0-9.]*\)".*/\1/p' project.yml | head -1)
count=$(git rev-list --count HEAD 2>/dev/null || echo 0)
build=$((count + 100))
echo "${base:-1.0}.${build} ${build}"
