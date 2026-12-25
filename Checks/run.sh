#!/bin/bash
# Logic checks for the shared model rules (episodes, game status, resume points, the Home button).
# Runs on a Mac with Xcode: ./Checks/run.sh
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
cp Checks/ModelChecks.swift "$out/main.swift"
xcrun swiftc -O -o "$out/checks" \
  Matinee/Stremio/MediaRules.swift Matinee/Stremio/Models.swift Matinee/Stremio/LibraryEntry.swift Matinee/Stremio/StreamTarget.swift \
  Matinee/Stremio/FileProbe.swift Matinee/Stremio/BestStream.swift Matinee/Stremio/Edition.swift Matinee/Stremio/CreditsFinder.swift \
  Matinee/Stremio/DropWatch.swift Matinee/Stremio/BetterStream.swift \
  Checks/Stubs.swift "$out/main.swift"
"$out/checks"
