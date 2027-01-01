#!/usr/bin/env bash
# Runs `gimlet scan --only secrets` over throwaway repositories and checks which secrets each scan
# mode reports, and that no report or log holds one in clear text.
set -euo pipefail
GIMLET_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
gimlet="$GIMLET_ROOT/bin/gimlet"
# shellcheck source=../config/defaults.env
source "$GIMLET_ROOT/config/defaults.env"
# shellcheck source=../lib/common.sh
source "$GIMLET_ROOT/lib/common.sh"
# shellcheck source=../lib/install.sh
source "$GIMLET_ROOT/lib/install.sh"
ensure_jq
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
export GIMLET_RESULTS_DIR="$fixture/scan results"
report="$GIMLET_RESULTS_DIR/report.json"

fake_token() { echo "ghp_$(head -c 1000 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-36)"; }
commit() {
  git add --all
  git -c user.name=gimlet -c user.email=gimlet@localhost commit -q -m "$1"
}
scan() { bash "$gimlet" scan --only secrets "$@"; }
assert_found() {
  jq -e --argjson want "$1" '(.findings | map([.file, .line]) | sort) == ($want | sort)' "$report" >/dev/null \
    || { echo "expected $1, got:"; jq -c '.findings' "$report"; return 1; }
}
assert_status() {
  jq -e --arg status "$1" '[.scanners[] | [.tool, .status]] == [["secrets", $status]]' "$report" >/dev/null \
    || { echo "expected status $1, got:"; jq -c '.scanners' "$report"; return 1; }
}

old="$(fake_token)" message="$(fake_token)" added="$(fake_token)" staged="$(fake_token)"
mkdir "$fixture/project with spaces"
cd "$fixture/project with spaces"
git init -q
echo "token = $old" > removed.txt
commit "Add a token"
git rm -q removed.txt
commit "Remove the token"
base="$(git rev-parse HEAD)"
mkdir src
printf 'first line\ntoken = %s\n' "$added" > "src/app settings.txt"
commit "Use $message"
echo "token = $staged" > staged.txt
git add staged.txt

scan
assert_status ok
assert_found '[["removed.txt", 1], ["src/app settings.txt", 2], ["", null]]'
jq -e --arg commit "$(git rev-parse HEAD | cut -c1-12)" '
  any(.findings[]; .file == "" and (.message | contains("message of commit " + $commit))) and
  all(.findings[]; .severity == "error" and .rule == "github-pat")' "$report" >/dev/null
assert_redacted() {
  local token
  for token in "$@"; do
    if grep -rqF "$token" "$GIMLET_RESULTS_DIR"; then echo "a scan result holds an unredacted secret"; return 1; fi
  done
}
assert_redacted "$old" "$message" "$added"

scan --baseline "$base"
assert_status ok
assert_found '[["src/app settings.txt", 2], ["staged.txt", 1], ["", null]]'
scan --baseline "$base" src
assert_found '[["src/app settings.txt", 2]]'

mkdir -p src/bin
echo "token = $added" > src/bin/app.dll
echo "token = $added" > src/bin/deploy.sh
scan src
assert_found '[["src/app settings.txt", 2], ["src/bin/deploy.sh", 1]]'
jq -e '[.findings[].message | capture("secret (?<number>[0-9]+)").number] | unique | length == 1' "$report" >/dev/null

assert_not_validated() {
  BETTERLEAKS_VALIDATE=true BETTERLEAKS_ANALYZE=true scan src
  jq -e '.scan.status_counts.none == (.findings | length)' "$GIMLET_RESULTS_DIR/secrets-files.raw.json" >/dev/null
}
assert_not_validated

assert_shared_clone_scanned() {
  git clone -q --shared . "$fixture/shared clone"
  (cd "$fixture/shared clone" && scan)
  assert_status ok
  assert_found '[["removed.txt", 1], ["src/app settings.txt", 2], ["", null]]'
}
assert_shared_clone_scanned

printf '%s' "$old" > "$fixture/accepted"
sha256_of "$fixture/accepted" > .betterleaksignore
scan
assert_found '[["src/app settings.txt", 2], ["", null]]'
jq -e '.scanners[0].detail | contains(".betterleaksignore")' "$report" >/dev/null

mkdir "$fixture/damaged"
cd "$fixture/damaged"
git init -q
echo text > file.txt
commit "Add a file"
tree="$(git rev-parse 'HEAD^{tree}')"
rm -f ".git/objects/${tree:0:2}/${tree:2}"
rc=0
scan || rc=$?
[[ "$rc" == 1 ]]
assert_status failed
