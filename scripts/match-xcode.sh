#!/bin/bash
# Runs after `xcodegen generate` (postGenCommand in project.yml).
# Rewrites the lines Xcode would rewrite itself, so the project stays clean in
# git and doesn't block `git pull`. If Xcode still changes a line, add it here
# and regenerate. Never add a DEVELOPMENT_TEAM: that lives in Local.xcconfig.
set -euo pipefail
cd "$(dirname "$0")/../ID4Energy.xcodeproj"

# App and widget products: Xcode wants explicitFileType, XcodeGen writes lastKnownFileType.
# XcodeGen also writes an empty DevelopmentTeam per target, which Xcode drops.
perl -ni -e '
  s/includeInIndex = 0; lastKnownFileType = ("wrapper\.app-extension"|wrapper\.application); /explicitFileType = $1; includeInIndex = 0; /;
  print unless /^\s*DevelopmentTeam = "";$/;
' project.pbxproj

# Scheme: Xcode writes format 1.3 and leaves out these two default values.
perl -0pi -e '
  s/version = "1\.7">/version = "1.3">/;
  s/\n\s*runPostActionsOnFailure = "NO"//g;
  s/\n\s*onlyGenerateCoverageForSpecifiedTargets = "NO"//g;
' xcshareddata/xcschemes/ID4Energy.xcscheme
