#!/bin/zsh
# Builds SadeDisplay.app with the Command Line Tools alone; Xcode is not needed.
set -euo pipefail
cd "${0:A:h}"

app="build/SadeDisplay.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"

compile() {
  swiftc -O -swift-version 5 -parse-as-library \
    -target "$(uname -m)-apple-macos14.0" \
    -framework IOKit \
    "$@" \
    Sources/*.swift \
    -o "$app/Contents/MacOS/SadeDisplay"
}

# In the macOS 27 SDK, SwiftUI's @State is a macro whose compiler plugin ships
# only with Xcode. Without Xcode, build against the newest macOS 26 SDK instead.
if ! compile 2>/dev/null; then
  sdk=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk | sort -V | tail -1)
  echo "Default SDK needs Xcode; using ${sdk:t}"
  compile -sdk "$sdk"
fi

codesign --force --sign - "$app"
echo "Built $app"
