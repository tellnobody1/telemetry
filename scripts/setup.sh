#!/bin/sh
# Pinned Unison toolchain and library codebase, all under the working tree.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
case "$(uname -sm)" in
  'Darwin arm64') target=macos-arm64; digest=b412164f26c2bae9187a7b22c4fe30928e590617571562d32b94a96b50cf29ee ;;
  'Darwin x86_64') target=macos-x64; digest=1bf3995374b4bf4a53d281061372e5f6ea1bc81ce74d896a367454a63de81174 ;;
  'Linux x86_64') target=linux-x64; digest=fbac62b4ef3938a35f18e75d6af2548836e8967ec5c91cddf0502f95816823fe ;;
  'Linux arm64'|'Linux aarch64') target=linux-arm64; digest=1ee5883fd5234d6e752c805f4355d6779c259dd0df0c33a1087ee41459512ad4 ;;
  *) echo "Unsupported Unison platform" >&2; exit 1 ;;
esac
if [ ! -x .build/ucm/unison/unisonrt ]; then
  archive=.build/ucm.tar.gz
  curl -fLsS --retry 3 "https://github.com/unisonweb/unison/releases/download/release/2.0.2/ucm-$target.tar.gz" -o "$archive"
  if command -v sha256sum >/dev/null; then
    printf '%s  %s\n' "$digest" "$archive" | sha256sum -c -
  else
    printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c -
  fi
  mkdir -p .build/ucm
  tar -xzf "$archive" -C .build/ucm
fi
if [ -f .build/code/.installed ]; then exit 0; fi
echo "Installing Unison libraries into .build/code"
{
  if [ ! -f .build/code/.unison/v2/unison.sqlite3 ]; then
    echo 'project.create-empty telemetry'
  fi
  echo 'lib.install @unison/base/releases/9.0.0'
  echo 'lib.install @unison/json/releases/1.4.2'
  echo 'lib.install @unison/http/releases/16.1.0'
  echo 'ls lib'
  echo 'quit'
} | scripts/ucm --no-file-watch > .build/install.log 2>&1 || { cat .build/install.log; exit 1; }
for package in 'base[. ]|unison_base_9_0_0' unison_json_1_4_2 unison_http_16_1_0; do
  grep -E "$package" .build/install.log | grep -q terms || { cat .build/install.log; exit 1; }
done
touch .build/code/.installed
