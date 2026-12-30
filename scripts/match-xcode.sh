#!/bin/bash
# Runs after `xcodegen generate` (postGenCommand in project.yml).
# Rewrites the lines Xcode would rewrite itself on opening the project, so
# project.pbxproj stays clean in git and doesn't block `git pull`.
# If Xcode still dirties the file, add that line's rewrite here and regenerate.
set -euo pipefail
cd "$(dirname "$0")/.."

# Widget extension product: Xcode wants explicitFileType, XcodeGen writes lastKnownFileType.
perl -pi -e 's/\{isa = PBXFileReference; includeInIndex = 0; lastKnownFileType = "wrapper\.app-extension"; /{isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; includeInIndex = 0; /' \
  ID4Energy.xcodeproj/project.pbxproj
