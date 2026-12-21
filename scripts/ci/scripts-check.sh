#!/usr/bin/env bash
# Syntax + shellcheck for every operator script, then behavioral checks for the
# two scripts with logic worth testing without a running stack:
# scripts/ca-bundle.sh and scripts/preflight.sh --post.
set -euo pipefail
cd "$(dirname "$0")/../.."

for f in install.sh scripts/*.sh scripts/ci/*.sh; do
  bash -n "$f"
  shellcheck -S warning "$f"
done
echo "  ok   syntax + shellcheck"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cp -r compose.yml compose.local.yml .env.example scripts .docker "$WORK/"
cd "$WORK"
KEY=$(printf 'a%.0s' $(seq 64))
cp .env.example .env
sed -i \
  -e 's|^DOMAIN_NAME=.*|DOMAIN_NAME="plumber.example.com"|' \
  -e 's|^GITLAB_URL=.*|GITLAB_URL="https://gitlab.example.com"|' \
  -e "s|^PLUMBER_TOKEN_ENCRYPTION_KEY=.*|PLUMBER_TOKEN_ENCRYPTION_KEY=\"$KEY\"|" \
  -e 's|^PLUMBER_DB_PASSWORD=.*|PLUMBER_DB_PASSWORD="dbpass"|' \
  -e 's|^PLUMBER_REDIS_PASSWORD=.*|PLUMBER_REDIS_PASSWORD="redispass"|' .env

# ca-bundle.sh: no certs -> no bundle, no env line
bash scripts/ca-bundle.sh >/dev/null
[ ! -f .docker/ca-certificates/plumber-ca.bundle ] || { echo "FAIL: bundle created with no certs"; exit 1; }
! grep -q '^PLUMBER_PROVIDER_CA_BUNDLE=' .env || { echo "FAIL: env line set with no certs"; exit 1; }
# two certs -> one bundle with both, env line set
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/k1.key" -out .docker/ca-certificates/one.pem -subj "/CN=one" -days 1 >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/k2.key" -out .docker/ca-certificates/two.crt -subj "/CN=two" -days 1 >/dev/null 2>&1
bash scripts/ca-bundle.sh >/dev/null
[ "$(grep -c 'BEGIN CERTIFICATE' .docker/ca-certificates/plumber-ca.bundle)" = 2 ] || { echo "FAIL: bundle should hold 2 certs"; exit 1; }
grep -q "^PLUMBER_PROVIDER_CA_BUNDLE='/usr/local/share/ca-certificates/plumber-ca.bundle'" .env || { echo "FAIL: env line missing"; exit 1; }
# rerun is idempotent
bash scripts/ca-bundle.sh >/dev/null
[ "$(grep -c '^PLUMBER_PROVIDER_CA_BUNDLE=' .env)" = 1 ] || { echo "FAIL: duplicate env line"; exit 1; }
[ "$(grep -c 'BEGIN CERTIFICATE' .docker/ca-certificates/plumber-ca.bundle)" = 2 ] || { echo "FAIL: bundle appended"; exit 1; }
# certs removed -> bundle and env line removed
rm .docker/ca-certificates/one.pem .docker/ca-certificates/two.crt
bash scripts/ca-bundle.sh >/dev/null
[ ! -f .docker/ca-certificates/plumber-ca.bundle ] || { echo "FAIL: stale bundle kept"; exit 1; }
! grep -q '^PLUMBER_PROVIDER_CA_BUNDLE=' .env || { echo "FAIL: stale env line kept"; exit 1; }
echo "  ok   ca-bundle.sh"

# preflight --post: a good .env passes (network checks skipped)
PLUMBER_PREFLIGHT_OFFLINE=1 bash scripts/preflight.sh --post >/dev/null || { echo "FAIL: preflight should pass a good .env"; exit 1; }
# a 32-hex key must fail
sed -i "s|^PLUMBER_TOKEN_ENCRYPTION_KEY=.*|PLUMBER_TOKEN_ENCRYPTION_KEY=\"$(printf 'a%.0s' $(seq 32))\"|" .env
if PLUMBER_PREFLIGHT_OFFLINE=1 bash scripts/preflight.sh --post >/dev/null; then echo "FAIL: preflight accepted a 32-char key"; exit 1; fi
echo "  ok   preflight.sh --post"

# component-mirror.sh: argument contract and the dry run (no network involved)
OUT=$(bash scripts/component-mirror.sh --dry-run --gitlab-url gitlab.example.com/ --group /acme/) || { echo "FAIL: dry run should exit 0"; exit 1; }
grep -q "Project:       acme/plumber" <<<"$OUT" || { echo "FAIL: dry run should resolve acme/plumber"; echo "$OUT"; exit 1; }
grep -q "GitLab:        https://gitlab.example.com$" <<<"$OUT" || { echo "FAIL: dry run should normalise the GitLab URL"; echo "$OUT"; exit 1; }
grep -q "component_path = acme/plumber" <<<"$OUT" || { echo "FAIL: dry run should print the Settings value"; exit 1; }
if bash scripts/component-mirror.sh --dry-run --gitlab-url https://gitlab.example.com >/dev/null 2>&1; then echo "FAIL: --group is required"; exit 1; fi
if env -u PLUMBER_COMPONENT_TOKEN bash scripts/component-mirror.sh --gitlab-url https://gitlab.example.com --group acme >/dev/null 2>&1; then echo "FAIL: a missing token must fail before any network call"; exit 1; fi
if bash scripts/component-mirror.sh --dry-run --gitlab-url https://gitlab.example.com --group acme --bogus >/dev/null 2>&1; then echo "FAIL: unknown options must be rejected"; exit 1; fi
echo "  ok   component-mirror.sh"

# component-update.sh: resolves its inputs (environment, then option, then prompt) and hands
# them to component-mirror.sh. The dry run needs no token and no network.
OUT=$(env -u GITLAB_URL -u PLUMBER_COMPONENT_PROJECT bash scripts/component-update.sh --dry-run --gitlab-url gitlab.example.com --project /acme/plumber-copy/) || { echo "FAIL: dry run from options should exit 0"; exit 1; }
grep -q "Project:       acme/plumber-copy" <<<"$OUT" || { echo "FAIL: options should resolve acme/plumber-copy"; echo "$OUT"; exit 1; }
grep -q "GitLab:        https://gitlab.example.com$" <<<"$OUT" || { echo "FAIL: the GitLab URL should be normalised"; echo "$OUT"; exit 1; }
# the environment wins over the options (update.sh exports the .env values and calls this script)
OUT=$(GITLAB_URL=https://env.example.com PLUMBER_COMPONENT_PROJECT=envgroup/plumber bash scripts/component-update.sh --dry-run --gitlab-url https://opt.example.com --project opt/plumber) || { echo "FAIL: dry run from the environment should exit 0"; exit 1; }
grep -q "Project:       envgroup/plumber" <<<"$OUT" || { echo "FAIL: PLUMBER_COMPONENT_PROJECT should win over --project"; echo "$OUT"; exit 1; }
grep -q "GitLab:        https://env.example.com$" <<<"$OUT" || { echo "FAIL: GITLAB_URL should win over --gitlab-url"; echo "$OUT"; exit 1; }
grep -q "from the environment" <<<"$OUT" || { echo "FAIL: the source of each value should be printed"; echo "$OUT"; exit 1; }
# a project path without its group is refused before anything runs
if env -u GITLAB_URL -u PLUMBER_COMPONENT_PROJECT bash scripts/component-update.sh --dry-run --gitlab-url https://gitlab.example.com --project plumber >/dev/null 2>&1; then echo "FAIL: --project needs a group/name path"; exit 1; fi
if bash scripts/component-update.sh --dry-run --gitlab-url https://gitlab.example.com --project acme/plumber --bogus >/dev/null 2>&1; then echo "FAIL: unknown options must be rejected"; exit 1; fi
# with no terminal to ask on, a missing value is an error, not a hang (setsid drops the controlling tty)
if command -v setsid >/dev/null 2>&1; then
  if env -u GITLAB_URL -u PLUMBER_COMPONENT_PROJECT setsid -w bash scripts/component-update.sh --dry-run --gitlab-url https://gitlab.example.com </dev/null >/dev/null 2>&1; then echo "FAIL: a missing value without a terminal must fail"; exit 1; fi
fi
echo "  ok   component-update.sh"

# v1-dismissals.sh: the argument contract of both modes, with no database and no network.
# The v1migrate binary and docker are stand-ins written here.
expect_exit() { # expect_exit <code> <what> <command...>
  local want="$1" what="$2" got=0
  shift 2
  "$@" >/dev/null 2>&1 || got=$?
  [ "$got" = "$want" ] || { echo "FAIL: ${what} should exit ${want}, got ${got}"; exit 1; }
}
expect_exit 2 "v1-dismissals.sh --help" bash scripts/v1-dismissals.sh --help
expect_exit 2 "an unknown mode" bash scripts/v1-dismissals.sh bogus
expect_exit 2 "an unknown export option" bash scripts/v1-dismissals.sh export --bogus
expect_exit 2 "export with both sources" env -u V1_DATABASE_URL bash scripts/v1-dismissals.sh export --database-url postgres://u:p@127.0.0.1:1/db --compose-dir "$WORK"
expect_exit 2 "export with V1_DATABASE_URL and --compose-dir" env V1_DATABASE_URL=postgres://u:p@127.0.0.1:1/db bash scripts/v1-dismissals.sh export --compose-dir "$WORK"

# export through --compose-dir: the query is fed on stdin, the file lands with mode 600
mkdir "$WORK/fakebin"
cat > "$WORK/fakebin/docker" <<'EOF'
#!/bin/bash
echo "$*" > "$FAKE_DOCKER_LOG"
grep -q 'export_version' || exit 1
echo '{"export_version":2,"dismissed_issues":[{},{}],"open_issues":[{}]}'
EOF
chmod +x "$WORK/fakebin/docker"
OUT=$(env -u V1_DATABASE_URL FAKE_DOCKER_LOG="$WORK/docker.log" PATH="$WORK/fakebin:$PATH" bash scripts/v1-dismissals.sh export --compose-dir "$WORK" --out "$WORK/v1-config.json" 2>&1) || { echo "FAIL: export through --compose-dir should exit 0"; echo "$OUT"; exit 1; }
grep -q "^compose --project-directory $WORK exec -T postgres psql -U jobs -d jobs --no-psqlrc -tAq -v ON_ERROR_STOP=1$" "$WORK/docker.log" || { echo "FAIL: unexpected docker command"; cat "$WORK/docker.log"; exit 1; }
[ "$(stat -c '%a' "$WORK/v1-config.json" 2>/dev/null || stat -f '%Lp' "$WORK/v1-config.json")" = 600 ] || { echo "FAIL: the export should be mode 600"; exit 1; }
if command -v jq >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1; then
  grep -q "^exported: 2 dismissed issue(s), 1 open issue(s), export version 2$" <<<"$OUT" || { echo "FAIL: the export should print its counts"; echo "$OUT"; exit 1; }
fi
# an export that is not a version 2 document is refused and leaves nothing behind
cat > "$WORK/fakebin/docker" <<'EOF'
#!/bin/bash
cat >/dev/null
echo '{"export_version":1}'
EOF
expect_exit 1 "an export of version 1" env -u V1_DATABASE_URL PATH="$WORK/fakebin:$PATH" bash scripts/v1-dismissals.sh export --compose-dir "$WORK" --out "$WORK/old.json"
[ -z "$(find "$WORK" -maxdepth 1 \( -name 'old.json' -o -name '.v1-config.*' \))" ] || { echo "FAIL: a refused export must leave no file"; exit 1; }

# apply: a dry run passes --in and --v2 and no --apply; the session travels in the
# environment, never on the argument list; the binary's exit code 4 is passed through
cat > "$WORK/fakebin/v1migrate" <<'EOF'
#!/bin/bash
echo "args: $*"
[ -n "${PLUMBER_SESSION:-}" ] && echo "session: set"
exit 4
EOF
chmod +x "$WORK/fakebin/v1migrate"
STATUS=0
OUT=$(PLUMBER_SESSION=s3cr3t-session bash scripts/v1-dismissals.sh apply --bin "$WORK/fakebin/v1migrate" --in "$WORK/v1-config.json" --v2 https://v2.example.com/api/v1 2>&1) || STATUS=$?
[ "$STATUS" = 4 ] || { echo "FAIL: apply should pass the binary's exit code 4 through, got $STATUS"; echo "$OUT"; exit 1; }
grep -q "^args: dismissals --in $WORK/v1-config.json --v2 https://v2.example.com/api/v1$" <<<"$OUT" || { echo "FAIL: a dry run should pass --in and --v2 and nothing else"; echo "$OUT"; exit 1; }
grep -q "^session: set$" <<<"$OUT" || { echo "FAIL: the binary should get PLUMBER_SESSION"; echo "$OUT"; exit 1; }
! grep -q "s3cr3t-session" <<<"$OUT" || { echo "FAIL: the session must never be printed or passed as an argument"; exit 1; }
grep -q "run this command again later" <<<"$OUT" || { echo "FAIL: exit code 4 should be explained"; echo "$OUT"; exit 1; }
# --apply and --report are passed on; --v2 defaults to the DOMAIN_NAME of .env
STATUS=0
OUT=$(PLUMBER_SESSION=s3cr3t-session bash scripts/v1-dismissals.sh apply --bin "$WORK/fakebin/v1migrate" --in "$WORK/v1-config.json" --report "$WORK/report.md" --apply 2>&1) || STATUS=$?
[ "$STATUS" = 4 ] || { echo "FAIL: apply --apply should exit 4, got $STATUS"; echo "$OUT"; exit 1; }
grep -q "^args: dismissals --in $WORK/v1-config.json --v2 https://plumber.example.com/api/v1 --report $WORK/report.md --apply$" <<<"$OUT" || { echo "FAIL: --apply, --report and the default --v2 should be passed"; echo "$OUT"; exit 1; }
! grep -q "s3cr3t-session" <<<"$OUT" || { echo "FAIL: the session must never be printed or passed as an argument"; exit 1; }
expect_exit 1 "apply with a missing export file" env PLUMBER_SESSION=s bash scripts/v1-dismissals.sh apply --bin "$WORK/fakebin/v1migrate" --in "$WORK/absent.json" --v2 https://v2.example.com/api/v1
expect_exit 2 "an unknown apply option" env PLUMBER_SESSION=s bash scripts/v1-dismissals.sh apply --session s
# with no terminal to ask on, a missing source or session is an error, not a hang
if command -v setsid >/dev/null 2>&1; then
  expect_exit 2 "export with no source and no terminal" env -u V1_DATABASE_URL setsid -w bash scripts/v1-dismissals.sh export </dev/null
  expect_exit 2 "apply with no session and no terminal" env -u PLUMBER_SESSION setsid -w bash scripts/v1-dismissals.sh apply --bin "$WORK/fakebin/v1migrate" --in "$WORK/v1-config.json" --v2 https://v2.example.com/api/v1 </dev/null
fi
echo "  ok   v1-dismissals.sh"
echo "scripts-check: all good"
