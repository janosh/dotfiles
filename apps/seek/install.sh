#!/bin/zsh
# Build Seek.app into /Applications, start it at login via a launch agent and give it Cmd+Space.
#   zsh apps/seek/install.sh              build, install, (re)start
#   zsh apps/seek/install.sh --uninstall  stop and remove app, launch agent and index, restore Spotlight's Cmd+Space
set -euo pipefail

src_dir=${0:A:h}
app_path=/Applications/Seek.app
executable=$app_path/Contents/MacOS/Seek
cli=~/.local/bin/seek
label=dev.janosh.seek
agent_path=~/Library/LaunchAgents/$label.plist
identity="Seek Local Signing"

# Seek takes over Cmd+Space: toggle Spotlight's own shortcut (symbolic hotkey 64) and apply it now.
set_spotlight_shortcut() {
  defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 64 \
    "<dict><key>enabled</key><$1/><key>value</key><dict><key>parameters</key><array><integer>32</integer><integer>49</integer><integer>1048576</integer></array><key>type</key><string>standard</string></dict></dict>"
  /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
}

if [[ ${1:-} == --uninstall ]]; then
  launchctl bootout gui/$UID/$label 2>/dev/null || true
  if [[ -L $cli && $(readlink "$cli") == "$executable" ]]; then
    rm "$cli"
  fi
  rm -rf $app_path $agent_path ~/.cache/seek
  set_spotlight_shortcut true
  echo "Seek uninstalled, Cmd+Space opens Spotlight again"
  exit 0
fi

if [[ -e $cli || -L $cli ]]; then
  if [[ ! -L $cli || $(readlink "$cli") != "$executable" ]]; then
    echo "Refusing to overwrite an unrelated $cli" >&2
    exit 1
  fi
fi

# macOS ties privacy grants (Documents, Downloads, Full Disk Access, ...) to the code signature.
# Ad-hoc signatures change with every build, so each reinstall re-prompted. A self-signed
# certificate, created once in the login keychain, keeps Seek's identity stable for privacy grants.
# The file-based Keychain can still require approval for a new build's code hash.
if ! security find-certificate -c "$identity" >/dev/null 2>&1; then
  cert_dir=$(mktemp -d)
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -subj "/CN=$identity" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$cert_dir"/key.pem -out "$cert_dir"/cert.pem 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$cert_dir"/key.pem -in "$cert_dir"/cert.pem -out "$cert_dir"/id.p12 -passout pass:seek
  security import "$cert_dir"/id.p12 -k ~/Library/Keychains/login.keychain-db -P seek -T /usr/bin/codesign
  rm -rf "$cert_dir"
fi

build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT
mkdir -p "$build_dir"/Seek.app/Contents/{MacOS,Resources}
swiftc -O -wmo -swift-version 5 -module-name Seek -o "$build_dir"/Seek.app/Contents/MacOS/Seek "$src_dir"/src/*.swift
cp "$src_dir"/Info.plist "$build_dir"/Seek.app/Contents/
cp "$src_dir"/index.sh "$build_dir"/Seek.app/Contents/Resources/
swift "$src_dir"/icon.swift "$build_dir"/Seek.iconset
iconutil -c icns -o "$build_dir"/Seek.app/Contents/Resources/Seek.icns "$build_dir"/Seek.iconset
codesign --force --options runtime --sign "$identity" "$build_dir"/Seek.app
codesign --verify --strict "$build_dir"/Seek.app
ln -s "$build_dir"/Seek.app/Contents/MacOS/Seek "$build_dir"/seek
"$build_dir"/seek --init-config  # validate an existing private config or create one on first install

# stop the running copy only once the new build succeeded
launchctl bootout gui/$UID/$label 2>/dev/null || true  # not loaded on first install
while launchctl print gui/$UID/$label &>/dev/null; do sleep 0.1; done  # bootout returns before teardown ends
mkdir -p ${app_path:h}
rm -rf $app_path
mv "$build_dir"/Seek.app "$app_path"
mkdir -p ${cli:h}
if [[ ! -L $cli ]]; then
  ln -s "$executable" "$cli"
fi

cat > $agent_path <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$label</string>
  <key>ProgramArguments</key>
  <array><string>$app_path/Contents/MacOS/Seek</string></array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <!-- unset, launchd throttles the agent's CPU and I/O: at load ~200 its 1 s index load took ~60 s -->
  <key>ProcessType</key>
  <string>Interactive</string>
</dict>
</plist>
EOF
set_spotlight_shortcut false
launchctl bootstrap gui/$UID $agent_path
echo "Seek installed to $app_path and $cli. Press Cmd+Space or run seek --help."
