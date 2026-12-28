#!/bin/sh
# Installs the latest Eskeleh, or updates it:
#   curl -fsSL https://raw.githubusercontent.com/mahtifarahani/Eskeleh/main/install.sh | sh
#
# Settings, all optional:
#   ESKELEH_DIR   where the app goes (default /Applications, or ~/Applications when that is not writable)
#   ESKELEH_URL   the zip to install
set -eu

main() {
  [ "$(uname)" = Darwin ] || fail "Eskeleh needs macOS."
  major=$(sw_vers -productVersion | cut -d. -f1)
  [ "$major" -ge 14 ] || fail "Eskeleh needs macOS 14 or newer."

  url=${ESKELEH_URL:-https://github.com/mahtifarahani/Eskeleh/releases/latest/download/Eskeleh.zip}
  dir=${ESKELEH_DIR:-/Applications}
  if [ -z "${ESKELEH_DIR:-}" ] && [ ! -w "$dir" ]; then dir=$HOME/Applications; fi
  mkdir -p "$dir"

  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT

  echo "Downloading Eskeleh..."
  curl -fsSL "$url" -o "$tmp/Eskeleh.zip" || fail "The download failed: $url"
  ditto -x -k "$tmp/Eskeleh.zip" "$tmp"
  codesign --verify --strict "$tmp/Eskeleh.app" || fail "The download is damaged. Nothing was changed."

  # Quitting the app leaves the projects it started running.
  if pgrep -xq Eskeleh; then
    pkill -x Eskeleh || true
    n=0
    while pgrep -xq Eskeleh && [ $n -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  fi
  rm -rf "$dir/Eskeleh.app"
  mv "$tmp/Eskeleh.app" "$dir/"

  version=$(defaults read "$dir/Eskeleh.app/Contents/Info" CFBundleShortVersionString)
  open "$dir/Eskeleh.app"
  echo "Eskeleh $version is in $dir. Click the anchor in the menu bar."
}

fail() {
  echo "$1" >&2
  exit 1
}

# Called last, so a download that was cut off runs nothing.
main
