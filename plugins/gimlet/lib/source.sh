# The scanners that read files without building them: opengrep with the bundled rules, Betterleaks
# for secrets in files and git history, and OSV-Scanner for vulnerable packages in manifests and
# lock files of any ecosystem.

RULES_DIR="$GIMLET_ROOT/rules"
AUDIT_RULES_DIR="$GIMLET_ROOT/rules-audit"

scan_opengrep() {
  try_install ensure_opengrep
  if [[ $INSTALL_RC -ne 0 ]]; then
    echo '[]' > "$RESULTS/opengrep.json"
    record opengrep failed "opengrep could not be installed; the error is printed above the summary"
    return
  fi
  local configs=() out="$RESULTS/opengrep.raw.json" rc=0 d
  if [[ ${#RULE_DIRS[@]} -gt 0 ]]; then
    for d in "${RULE_DIRS[@]}"; do configs+=(--config "$d"); done
  else
    configs=(--config "$RULES_DIR")
  fi
  [[ $AUDIT -eq 1 ]] && configs+=(--config "$AUDIT_RULES_DIR")

  local args=(scan "${configs[@]}" --quiet --no-rewrite-rule-ids --json-output="$out" --max-lines-per-finding=3)
  [[ $SARIF -eq 1 ]] && args+=(--sarif-output "$RESULTS/opengrep.sarif")
  [[ -n "$BASELINE" ]] && args+=(--baseline-commit "$BASELINE")
  local rules=()
  for ((d = 1; d < ${#configs[@]}; d += 2)); do rules+=("${configs[d]#"$GIMLET_ROOT"/}"); done
  echo "gimlet: opengrep $(opengrep_current_tag); rules ${rules[*]}"

  # Exit status 1 means findings were reported; anything higher is an opengrep failure.
  "$(opengrep_bin)" "${args[@]}" "${REL_PATHS[@]}" > "$RESULTS/opengrep.log" 2>&1 || rc=$?
  if [[ $rc -gt 1 || ! -f "$out" ]]; then
    echo '[]' > "$RESULTS/opengrep.json"
    record opengrep failed "opengrep exited with status $rc; see $RESULTS/opengrep.log"
    return
  fi
  jq '[ .results[] | {
        tool: "opengrep",
        rule: .check_id,
        severity: ({"ERROR": "error", "WARNING": "warning", "INFO": "note"}[.extra.severity] // "warning"),
        file: .path,
        line: .start.line,
        message: .extra.message
      } ]' "$out" > "$RESULTS/opengrep.json"

  local partial
  partial="$(jq -r '[.errors[]? | select(.type == "PartialParsing" or (.type | tostring | test("PartialParsing"))) | .path // (.spans[0].file // empty)] | unique | join(", ")' "$out")"
  if [[ -n "$partial" ]]; then
    record opengrep partial "parser skipped regions of: $partial (findings there are missed)"
  else
    record opengrep ok
  fi
}

test_opengrep() {
  local rc=0
  ensure_opengrep
  "$(opengrep_bin)" scan --test "$RULES_DIR" || rc=$?
  "$(opengrep_bin)" scan --test "$AUDIT_RULES_DIR" || rc=$?
  return $rc
}

# An inherited BETTERLEAKS_VALIDATE or BETTERLEAKS_ANALYZE would send every credential to its
# provider (test/secrets.sh, assert_not_validated). Betterleaks leaves a secret readable in the
# commit message it attaches to a finding of another secret (test/secrets.sh, assert_redacted).
run_betterleaks() {
  local report="$1" ignore=()
  shift
  [[ -f .betterleaksignore ]] && ignore=(--ignore-file .betterleaksignore)
  "$(betterleaks_bin)" "$@" ${ignore[@]+"${ignore[@]}"} --validate=false --analyze=false --redact \
    --silent --no-color --exit-code 0 --output - 2>> "$RESULTS/secrets.log" \
    | jq 'del(.findings[].attributes["git.message"])' > "$RESULTS/$report"
}

# Submodules and shared clones keep their objects outside the repository, which Betterleaks reads
# only with --allow-external-objects (test/secrets.sh, assert_shared_clone_scanned).
scan_git_secrets() {
  local report="$1"
  shift
  run_betterleaks "$report" git . --allow-external-objects "$@"
}

scan_staged_secrets() {
  git diff --cached --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ \
    | run_betterleaks "$1" stdin --git-diff
}

secrets_to_findings() {
  jq -s '
    def origin:
      (.attributes["git.sha"] // "")[0:12] as $commit
      | if .attributes.resource == "git.commit_message" then "message of commit \($commit)"
        elif .attributes.resource == "git.tag_message" then "message of tag \(.attributes["git.tag_ref"] // .attributes["git.tag_sha"][0:12])"
        elif $commit != "" then "commit \($commit)"
        elif .attributes.resource == "git.patch_content" then "staged"
        else "working tree" end;
    [ .[].findings[] ]
    | sort_by(.attributes["git.date"] // "staged")
    | reduce .[] as $f ({numbers: {}, findings: []};
        ($f.match.fingerprint // "") as $secret
        | (if $secret != "" and (.numbers | has($secret) | not) then .numbers[$secret] = (.numbers | length + 1) else . end)
        | .findings += [$f + {secret: $secret, number: .numbers[$secret]}])
    | .findings
    | map({
        tool: "secrets",
        rule: .rule_id,
        severity: ({"high": "error", "medium": "warning", "low": "note"}[.confidence] // "warning"),
        file: (.location.path // "" | ltrimstr("./")),
        line: (if (.location.path // "") == "" then null else .location.start_line end),
        message: "\([origin, (.number | values | "secret \(.)")] | join(", ")): \(.description)",
        secret
      })
    | unique_by([.rule, .file, .line, .secret])
    | map(del(.secret))' "$@"
}

scan_secrets() {
  try_install ensure_betterleaks
  if [[ $INSTALL_RC -ne 0 ]]; then
    echo '[]' > "$RESULTS/secrets.json"
    record secrets failed "betterleaks could not be installed; the error is printed above the summary"
    return
  fi
  local mode rc=0 log="$RESULTS/secrets.log"
  : > "$log"
  rm -f "$RESULTS"/secrets-*.raw.json

  if [[ -n "$BASELINE" ]]; then
    mode="commits since $BASELINE plus staged changes"
    { scan_git_secrets secrets-commits.raw.json --include=commit-messages \
        --revision="$(git rev-parse "$BASELINE^{commit}")..HEAD" \
      && scan_staged_secrets secrets-staged.raw.json; } || rc=$?
  elif [[ "${REL_PATHS[*]}" == "." ]] && git rev-parse --git-dir >/dev/null 2>&1; then
    mode="full git history"
    scan_git_secrets secrets-history.raw.json --include=merges,commit-messages,tag-messages || rc=$?
  else
    mode="files on disk"
    run_betterleaks secrets-files.raw.json fs "${REL_PATHS[@]}" --config "$GIMLET_ROOT/config/betterleaks.toml" || rc=$?
  fi
  [[ -f .betterleaksignore ]] && mode+=", minus the values listed in .betterleaksignore"

  local f reports=()
  for f in "$RESULTS"/secrets-*.raw.json; do
    if [[ -f "$f" ]]; then reports+=("$f"); fi
  done
  if [[ ${#reports[@]} -gt 0 ]]; then
    secrets_to_findings "${reports[@]}" | apply_scope > "$RESULTS/secrets.json"
  else
    echo '[]' > "$RESULTS/secrets.json"
  fi

  if [[ $rc -eq 0 ]]; then
    record secrets ok "scanned $mode"
  elif jq -e 'length > 0' "$RESULTS/secrets.json" >/dev/null; then
    record secrets partial "betterleaks stopped early while scanning $mode; see $log"
  else
    record secrets failed "betterleaks exited with status $rc; see $log"
  fi
}

scan_osv() {
  if [[ -n "$BASELINE" ]] && ! manifests_changed; then
    record osv skipped "no package manifest or lock file changed since $BASELINE"
    return
  fi
  try_install ensure_osv
  if [[ $INSTALL_RC -ne 0 ]]; then
    echo '[]' > "$RESULTS/osv.json"
    record osv failed "osv-scanner could not be installed; the error is printed above the summary"
    return
  fi
  local out="$RESULTS/osv.raw.json" rc=0
  "$(osv_bin)" scan source -r "${REL_PATHS[@]}" --format json --output-file "$out" > "$RESULTS/osv.log" 2>&1 || rc=$?
  case $rc in
    0|1) ;;
    128) echo '[]' > "$RESULTS/osv.json"; record osv skipped "no package manifests or lock files found"; return ;;
    *) echo '[]' > "$RESULTS/osv.json"; record osv failed "osv-scanner exited with status $rc; see $RESULTS/osv.log"; return ;;
  esac
  jq --arg root "${ROOT%/}/" '
    [ .results[]? as $r
      | $r.packages[]
      | . as $p
      | .vulnerabilities[]
      | {
          tool: "osv",
          rule: .id,
          package: $p.package.name,
          severity: ({"CRITICAL": "error", "HIGH": "error", "MODERATE": "warning", "MEDIUM": "warning", "LOW": "note"}[(.database_specific.severity // "") | ascii_upcase] // "warning"),
          file: ($r.source.path | if startswith($root) then .[($root | length):] else . end),
          line: null,
          message: "\($p.package.ecosystem) \($p.package.name) \($p.package.version): \(.summary // .id)"
        }
    ] | unique_by([.rule, .file, .package])' "$out" > "$RESULTS/osv.json"
  record osv ok
}
