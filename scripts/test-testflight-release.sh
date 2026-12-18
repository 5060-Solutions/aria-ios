#!/usr/bin/env bash
# Offline check of both generation paths and the pre-export upload guard.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" PATH="$tmp/bin:$PATH"
export ARIA_ASC_KEY_ID=test ARIA_ASC_ISSUER_ID=test ARIA_ASC_KEY="$tmp/test.p8"
export ARIA_MOBILE_STORE_TOOLS=""
mkdir "$tmp/bin" "$tmp/scripts"
cp scripts/testflight-release.sh "$tmp/scripts/"
cp project.yml "$tmp/"
touch "$ARIA_ASC_KEY"
# No access to a signing identity, project, or real Xcode tools is needed.
cat > "$tmp/bin/git" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = rev-parse ]; then echo test-revision; fi
STUB
cat > "$tmp/bin/xcodegen" <<'STUB'
#!/usr/bin/env bash
exit 89
STUB
cat > "$tmp/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == *-exportArchive* ]]; then
  touch "$HOME/did-export"
else
  test "$PWD" = "$HOME/target/mobile-package/aria-ios" || exit 91
  touch "$HOME/archived"
fi
STUB
chmod +x "$tmp"/bin/*
cd "$tmp"
run_release() { bash scripts/testflight-release.sh "$@"; }
run_release --dry-run > /dev/null
if run_release > "$tmp/run" 2>&1; then exit 1; fi
grep -q ARIA_MOBILE_STORE_TOOLS "$tmp/run"
test ! -e "$tmp/archived"
export ARIA_MOBILE_STORE_TOOLS="$tmp/store tools"
mkdir -p "$ARIA_MOBILE_STORE_TOOLS" "$tmp/target/mobile-package/aria-ios"
cat > "$ARIA_MOBILE_STORE_TOOLS/mobile_package.py" <<'PY'
import os, sys
from pathlib import Path
assert sys.argv[1:6] == ["ios", "--core", "../aria-mobile-core", "--app", os.getcwd()]
Path("mode").write_text("reuse" if sys.argv[6:] == ["--reuse"] else "fresh")
PY
cat > "$ARIA_MOBILE_STORE_TOOLS/mobile_verify.py" <<'PY'
import sys
assert sys.argv[1].endswith("/Aria.xcarchive")
assert sys.argv[2] == "--ios-version" and sys.argv[4] == "--ios-build"
sys.exit("rejected archived app")
PY
for mode in fresh reuse; do
  set --
  if [ "$mode" = reuse ]; then set -- --skip-core; fi
  if run_release "$@" > "$tmp/run" 2>&1; then exit 1; fi
  grep -q 'rejected archived app' "$tmp/run" || { cat "$tmp/run" >&2; exit 1; }
  test "$(cat mode)" = "$mode"
  test -f "$tmp/archived" && test ! -f "$tmp/did-export"
done
echo "TestFlight upload guard passed"
