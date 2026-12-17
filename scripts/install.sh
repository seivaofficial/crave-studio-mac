#!/bin/bash
# New installations only. Keep an existing signed app and its Keychain ACL intact.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
app="$HOME/Applications/Crave Studio Mac.app"
name=io.github.seivaofficial.cravestudiomac
agent="$HOME/Library/LaunchAgents/$name.plist"
test ! -e "$app" && test ! -e "$agent" || { echo "Crave Studio Mac is already installed" >&2; exit 1; }
codesign --verify --strict ".build/Crave Studio Mac.app"
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
ditto ".build/Crave Studio Mac.app" "$app"
codesign --verify --strict "$app"
/usr/libexec/PlistBuddy \
  -c "Add :Label string $name" \
  -c 'Add :ProgramArguments array' \
  -c "Add :ProgramArguments:0 string $app/Contents/MacOS/CraveStudioMac" \
  -c "Add :ProgramArguments:1 string --agent" \
  -c "Add :RunAtLoad bool true" \
  -c "Add :KeepAlive dict" \
  -c "Add :KeepAlive:SuccessfulExit bool false" \
  -c "Add :ThrottleInterval integer 20" \
  -c "Add :LimitLoadToSessionType string Aqua" \
  -c "Add :ProcessType string Interactive" \
  "$agent"
plutil -lint "$agent"
chmod 600 "$agent"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
