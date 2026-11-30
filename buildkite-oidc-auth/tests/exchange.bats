#!/usr/bin/env bash
setup() {
  script="$BATS_TEST_DIRNAME/../exchange.sh"
  tmp="$BATS_TEST_TMPDIR"
  mkdir "$tmp/bin"

  # Stub: GitHub call N returns STUB_GITHUB_N (or $STUB_GITHUB) with @N@ replaced by its number.
  # It can also return status STUB_GITHUB_STATUS_N and exit code STUB_GITHUB_RC_N.
  # Buildkite call N returns $STUB_BUILDKITE with status STUB_BK_STATUS_N (default 200),
  # headers STUB_BK_HEADERS_N, preceding response blocks STUB_BK_INTERIM_N,
  # and curl exit code STUB_BUILDKITE_RC.
  cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
cat >>"$STUB_DIR/config"
printf '%s\n' "$*" >>"$STUB_DIR/args"
url="${*: -1}"
echo "$url" >>"$STUB_DIR/urls"
if [[ "$url" != https://buildkite.com/* ]]; then
  g=$(($(cat "$STUB_DIR/gh_count" 2>/dev/null || echo 0) + 1)); echo "$g" >"$STUB_DIR/gh_count"
  body_var="STUB_GITHUB_$g"; status_var="STUB_GITHUB_STATUS_$g"; rc_var="STUB_GITHUB_RC_$g"
  body="${STUB_GITHUB//@N@/$g}"; [[ -n "${!body_var:-}" ]] && body="${!body_var}"
  status="${!status_var:-200}"; rc="${STUB_GITHUB_RC:-0}"; [[ -n "${!rc_var:-}" ]] && rc="${!rc_var}"
  printf '%s\n%s' "$body" "$status"
  exit "$rc"
fi
n=$(($(cat "$STUB_DIR/bk_count" 2>/dev/null || echo 0) + 1)); echo "$n" >"$STUB_DIR/bk_count"
[[ "${STUB_BUILDKITE_RC:-0}" -eq 0 ]] || exit "$STUB_BUILDKITE_RC"
status_var="STUB_BK_STATUS_$n"; headers_var="STUB_BK_HEADERS_$n"; interim_var="STUB_BK_INTERIM_$n"
while [[ $# -gt 0 ]]; do
  if [[ "$1" == --dump-header ]]; then printf '%bHTTP/2 %s\r\n%b\r\n\r\n' "${!interim_var:-}" "${!status_var:-200}" "${!headers_var:-}" >"$2"; fi
  shift
done
printf '%s\n%s' "$STUB_BUILDKITE" "${!status_var:-200}"
STUB
  cat >"$tmp/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$1" >>"$STUB_DIR/sleeps"
STUB
  chmod +x "$tmp/bin/curl" "$tmp/bin/sleep"
}

check() {
  local name="$1"; shift
  "$@" || { echo "FAIL $name" >&2; return 1; }
}
run_exchange() {
  local want="$1"; shift
  : >"$tmp/out"
  local rc=0
  env -i PATH="$tmp/bin:$PATH" STUB_DIR="$tmp" GITHUB_OUTPUT="$tmp/out" RUNNER_TEMP="$tmp" \
    ACTIONS_ID_TOKEN_REQUEST_URL="https://gh.example/oidc?x=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=reqtok \
    BUILDKITE_CLIENT_ID=cid BUILDKITE_AUDIENCE=aud \
    STUB_GITHUB='{"value":"gh-jwt"}' STUB_BUILDKITE='{"access_token":"bktx_secret"}' \
    "$@" bash "$script" >"$tmp/stdout" 2>"$tmp/stderr" || rc=$?
  if [[ $rc -ne $want ]]; then
    echo "Expected exit $want, got $rc" >&2
    cat "$tmp/stderr" >&2
    return 1
  fi
  if grep -qE 'bktx_secret|gh-jwt' "$tmp/stderr" || grep -v '^::add-mask::' "$tmp/stdout" | grep -qE 'bktx_secret|gh-jwt'; then
    echo "Token leaked" >&2
    return 1
  fi
  if compgen -G "$tmp/buildkite-oidc-auth.*" >/dev/null; then
    echo "Headers file left behind" >&2
    return 1
  fi
}
calls() { cat "$tmp/$1" 2>/dev/null || echo 0; }

@test "success" {
  run_exchange 0
  check "success: output" grep -qx 'token=bktx_secret' "$tmp/out"
  check "success: token masked" grep -qx '::add-mask::bktx_secret' "$tmp/stdout"
  check "success: OIDC token masked" grep -qx '::add-mask::gh-jwt' "$tmp/stdout"
  check "success: endpoint" grep -qx 'https://buildkite.com/oauth/token' "$tmp/urls"
  check "success: client_id sent" grep -q 'client_id=cid' "$tmp/config"
  check "success: audience sent" grep -q 'audience=aud' "$tmp/args"
  check "success: curl -q" grep -q '^-q ' "$tmp/args"
  check "success: no sleep" test ! -e "$tmp/sleeps"
}

@test "scoped" {
  run_exchange 0 'BUILDKITE_SCOPE=read_builds write_builds'
  check "scoped: scope sent" grep -qx 'data-urlencode = "scope=read_builds write_builds"' "$tmp/config"
  check "scoped: grant_type sent" grep -qx 'data-urlencode = "grant_type=client_credentials"' "$tmp/config"
}

@test "injected-scope" {
  run_exchange 1 $'BUILDKITE_SCOPE=x"\nurl = "https://evil.example'
}

@test "github-partial-response-retried" {
  run_exchange 0 \
  'STUB_GITHUB_1={"value":"partial' STUB_GITHUB_RC_1=28 \
  'STUB_GITHUB_2={"value":"gh-jwt"}'
  check "OIDC retry: fresh curl invocation" test "$(calls gh_count)" -eq 2
  check "OIDC retry: no curl-internal retry" bash -c "! grep -q -- '--retry' '$tmp/args'"
  check "OIDC retry: transient backoff" grep -qx '1' "$tmp/sleeps"
  check "OIDC retry: final token output" grep -qx 'token=bktx_secret' "$tmp/out"
  check "OIDC retry: final assertion masked" grep -qx '::add-mask::gh-jwt' "$tmp/stdout"
}

@test "github-http-retry-then-success" {
  run_exchange 0 \
  STUB_GITHUB_STATUS_1=503 STUB_GITHUB_STATUS_2=200
  check "OIDC HTTP retry: two requests" test "$(calls gh_count)" -eq 2
  check "OIDC HTTP retry: one-second backoff" grep -qx '1' "$tmp/sleeps"
  check "OIDC HTTP retry: output" grep -qx 'token=bktx_secret' "$tmp/out"
}

@test "github-http-non-retryable" {
  run_exchange 1 STUB_GITHUB_STATUS_1=400
  check "OIDC HTTP 400: one request" test "$(calls gh_count)" -eq 1
  check "OIDC HTTP 400: status reported" grep -q 'HTTP 400' "$tmp/stderr"
  check "OIDC HTTP 400: no sleep" test ! -e "$tmp/sleeps"
}

@test "github-http-retries-exhausted" {
  run_exchange 1 \
  STUB_GITHUB_STATUS_1=503 STUB_GITHUB_STATUS_2=503 \
  STUB_GITHUB_STATUS_3=503 STUB_GITHUB_STATUS_4=503
  check "OIDC HTTP exhausted: four requests" test "$(calls gh_count)" -eq 4
  check "OIDC HTTP exhausted: 1-2-4s backoff" bash -c \
  "s=(\$(cat '$tmp/sleeps')); ((\${#s[@]} == 3 && s[0] == 1 && s[1] == 2 && s[2] == 4))"
  check "OIDC HTTP exhausted: message" grep -q 'HTTP 503 after 3 retries' "$tmp/stderr"
}

@test "rate-limited-then-success" {
  run_exchange 0 STUB_GITHUB='{"value":"gh-jwt@N@"}' \
  STUB_BK_STATUS_1=429 'STUB_BK_HEADERS_1=ratelimit-workloadidentitytokenexchange-reset: 5' \
  STUB_BK_STATUS_2=429 'STUB_BK_HEADERS_2=RateLimit-WorkloadIdentityTokenExchange-Reset:0'
  check "429: output" grep -qx 'token=bktx_secret' "$tmp/out"
  check "429: three exchanges" test "$(calls bk_count)" -eq 3
  check "429: fresh assertion per attempt" test "$(calls gh_count)" -eq 3
  check "429: distinct assertions sent" bash -c "grep -q 'client_assertion=gh-jwt1\"' '$tmp/config' && grep -q 'client_assertion=gh-jwt2\"' '$tmp/config' && grep -q 'client_assertion=gh-jwt3\"' '$tmp/config'"
  check "429: sleeps reset plus 1-3s jitter" bash -c "s=(\$(cat '$tmp/sleeps')); ((\${#s[@]} == 2 && s[0] >= 6 && s[0] <= 8 && s[1] >= 1 && s[1] <= 3))"
  check "429: warning logged" grep -q '^::warning title=Buildkite OIDC authentication::.*retry 1/3' "$tmp/stderr"
}

@test "rate-limit-retries-exhausted" {
  run_exchange 1 \
  STUB_BK_STATUS_1=429 'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 1' \
  STUB_BK_STATUS_2=429 'STUB_BK_HEADERS_2=RateLimit-WorkloadIdentityTokenExchange-Reset: 1' \
  STUB_BK_STATUS_3=429 'STUB_BK_HEADERS_3=RateLimit-WorkloadIdentityTokenExchange-Reset: 1' \
  STUB_BK_STATUS_4=429 'STUB_BK_HEADERS_4=RateLimit-WorkloadIdentityTokenExchange-Reset: 1'
  check "exhausted: four exchanges" test "$(calls bk_count)" -eq 4
  check "exhausted: message" grep -q 'after 3 retries' "$tmp/stderr"
}

@test "rate-limit-budget-exceeded" {
  run_exchange 1 STUB_BK_STATUS_1=429 'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 300'
  check "budget: no sleep" test ! -e "$tmp/sleeps"
  check "budget: message" grep -q '300s retry budget' "$tmp/stderr"
}

@test "rate-limit-cumulative-budget" {
  run_exchange 1 \
  STUB_BK_STATUS_1=429 'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 200' \
  STUB_BK_STATUS_2=429 'STUB_BK_HEADERS_2=RateLimit-WorkloadIdentityTokenExchange-Reset: 100'
  check "cumulative budget: one sleep" test "$(wc -l <"$tmp/sleeps")" -eq 1
}

@test "rate-limit-missing-reset" {
  run_exchange 1 STUB_BK_STATUS_1=429
  check "missing reset: message" grep -q 'without a RateLimit-WorkloadIdentityTokenExchange-Reset header' "$tmp/stderr"
}

@test "rate-limit-invalid-reset" {
  run_exchange 1 STUB_BK_STATUS_1=429 'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: -1'
}

@test "rate-limit-non-numeric-reset" {
  run_exchange 1 STUB_BK_STATUS_1=429 'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: soon'
}

@test "rate-limit-huge-reset" {
  run_exchange 1 STUB_BK_STATUS_1=429 'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 99999999999999999999'
}

@test "rate-limit-duplicate-reset" {
  run_exchange 1 STUB_BK_STATUS_1=429 \
  'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 1\r\nratelimit-workloadidentitytokenexchange-reset: 1'
  check "duplicate reset: message" grep -q 'duplicate' "$tmp/stderr"
  check "invalid headers: no sleep" test ! -e "$tmp/sleeps"
}

@test "rate-limit-interim-reset-only" {
  run_exchange 1 STUB_BK_STATUS_1=429 \
  'STUB_BK_INTERIM_1=HTTP/1.1 100 Continue\r\nRateLimit-WorkloadIdentityTokenExchange-Reset: 1\r\n\r\n'
  check "interim reset only: missing final header" grep -q 'without a RateLimit-WorkloadIdentityTokenExchange-Reset header' "$tmp/stderr"
  check "interim reset only: no retry" test "$(calls bk_count)" -eq 1
  check "interim reset only: no sleep" test ! -e "$tmp/sleeps"
}

@test "rate-limit-different-interim-final-reset" {
  run_exchange 0 STUB_BK_STATUS_1=429 \
  'STUB_BK_INTERIM_1=HTTP/1.1 200 Connection established\r\nRateLimit-WorkloadIdentityTokenExchange-Reset: 250\r\n\r\n' \
  'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 4'
  check "final reset: two exchanges" test "$(calls bk_count)" -eq 2
  check "final reset: only final delay used" bash -c "s=(\$(cat '$tmp/sleeps')); ((\${#s[@]} == 1 && s[0] >= 5 && s[0] <= 7))"
}

@test "rate-limit-empty-duplicate-reset" {
  run_exchange 1 STUB_BK_STATUS_1=429 \
  'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 1\r\nratelimit-workloadidentitytokenexchange-reset:'
  check "empty duplicate reset: message" grep -q 'duplicate' "$tmp/stderr"
  check "empty duplicate reset: no retry" test "$(calls bk_count)" -eq 1
  check "empty duplicate reset: no sleep" test ! -e "$tmp/sleeps"
}

@test "rate-limit-empty-reset" {
  run_exchange 1 STUB_BK_STATUS_1=429 \
  'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset:'
  check "empty reset: invalid header" grep -q 'invalid RateLimit-WorkloadIdentityTokenExchange-Reset header' "$tmp/stderr"
  check "empty reset: no sleep" test ! -e "$tmp/sleeps"
}

@test "buildkite-http-error-not-retried" {
  run_exchange 1 STUB_BK_STATUS_1=503 'STUB_BK_HEADERS_1=RateLimit-WorkloadIdentityTokenExchange-Reset: 1' \
  'STUB_BUILDKITE={"error":"invalid_client","error_description":"nope"}'
  check "http error: one exchange" test "$(calls bk_count)" -eq 1
  check "http error: diagnostics" grep -q 'invalid_client: nope' "$tmp/stderr"
}

@test "buildkite-indeterminate-status" {
  run_exchange 1 STUB_BK_STATUS_1=000
  check "indeterminate: message" grep -q 'indeterminate HTTP status' "$tmp/stderr"
}

@test "buildkite-curl-failure" {
  run_exchange 1 STUB_BUILDKITE_RC=28
  check "transport error: one exchange" test "$(calls bk_count)" -eq 1
}

@test "injected-client-id" {
  run_exchange 1 $'BUILDKITE_CLIENT_ID=x"\nurl = "https://evil.example'
}

@test "missing-id-token-permission" {
  run_exchange 1 ACTIONS_ID_TOKEN_REQUEST_URL=
}

@test "empty-client-id" {
  run_exchange 1 BUILDKITE_CLIENT_ID=
}

@test "empty-audience" {
  run_exchange 1 BUILDKITE_AUDIENCE=
}

@test "github-curl-failure" {
  run_exchange 1 STUB_GITHUB_RC=22
}

@test "github-missing-value" {
  run_exchange 1 'STUB_GITHUB={"value":""}'
}

@test "github-invalid-json" {
  run_exchange 1 'STUB_GITHUB=<html>'
}

@test "buildkite-missing-token" {
  run_exchange 1 'STUB_BUILDKITE={"error":"invalid_client"}'
}

@test "github-multiline-token" {
  run_exchange 1 'STUB_GITHUB={"value":"gh-jwt\nleak"}'
}

@test "buildkite-multiline-token" {
  run_exchange 1 'STUB_BUILDKITE={"access_token":"bktx_secret\n::set-output x=y"}'
}

@test "buildkite-null-token" {
  run_exchange 1 'STUB_BUILDKITE={"access_token":null}'
}
