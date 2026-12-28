#!/usr/bin/env bash
# Syntax + shellcheck for every operator script, then behavioral checks for the
# scripts with logic worth testing without a running stack: scripts/ca-bundle.sh,
# scripts/preflight.sh (--post, --tls, the outbound checks of --pre),
# scripts/list-images.sh, the two component scripts and scripts/v1-dismissals.sh.
# install.sh itself is run by scripts/ci/install-check.sh.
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

# preflight --tls: the pair must parse, match, and cover the domain
CERTS=.docker/traefik/certs
mkcert() { openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$1" -addext "subjectAltName=DNS:$1,DNS:*.wild.example.com" -keyout "$CERTS/plumber_privkey.pem" -out "$CERTS/plumber_fullchain.pem" >/dev/null 2>&1; }
rm -f "$CERTS"/*.pem
if OUT=$(bash scripts/preflight.sh --tls plumber.example.com); then echo "FAIL: --tls must fail when the files are missing"; exit 1; fi
grep -q "Missing: $CERTS/plumber_fullchain.pem" <<<"$OUT" && grep -q "Missing: $CERTS/plumber_privkey.pem" <<<"$OUT" || { echo "FAIL: --tls should name each missing file"; echo "$OUT"; exit 1; }
mkcert plumber.example.com
bash scripts/preflight.sh --tls plumber.example.com >/dev/null || { echo "FAIL: --tls should pass a matching pair for its domain"; exit 1; }
bash scripts/preflight.sh --tls app.wild.example.com >/dev/null || { echo "FAIL: --tls should accept a wildcard name"; exit 1; }
if OUT=$(bash scripts/preflight.sh --tls other.example.com); then echo "FAIL: --tls accepted a certificate for another name"; exit 1; fi
grep -q "does not cover other.example.com" <<<"$OUT" || { echo "FAIL: --tls should say the certificate does not cover the domain"; echo "$OUT"; exit 1; }
# an EC pair passes too; the key of another pair does not
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=plumber.example.com" -addext "subjectAltName=DNS:plumber.example.com" -keyout "$CERTS/plumber_privkey.pem" -out "$CERTS/plumber_fullchain.pem" >/dev/null 2>&1
bash scripts/preflight.sh --tls plumber.example.com >/dev/null || { echo "FAIL: --tls should pass an EC pair"; exit 1; }
openssl genrsa -out "$CERTS/plumber_privkey.pem" 2048 >/dev/null 2>&1
if OUT=$(bash scripts/preflight.sh --tls plumber.example.com); then echo "FAIL: --tls accepted a key that is not the certificate's"; exit 1; fi
grep -q "does not match the certificate" <<<"$OUT" || { echo "FAIL: --tls should say the key does not match"; echo "$OUT"; exit 1; }
# a passphrase-protected key is refused with its reason, never prompted for
mkcert plumber.example.com
openssl pkey -in "$CERTS/plumber_privkey.pem" -aes256 -passout pass:secret -out "$CERTS/enc.pem" 2>/dev/null && mv "$CERTS/enc.pem" "$CERTS/plumber_privkey.pem"
if OUT=$(bash scripts/preflight.sh --tls plumber.example.com </dev/null); then echo "FAIL: --tls accepted an encrypted key"; exit 1; fi
grep -q "without" <<<"$OUT" || grep -q "unencrypted" <<<"$OUT" || { echo "FAIL: --tls should say the key must be unencrypted"; echo "$OUT"; exit 1; }
# the post-config checks run the same checks under the custom-certs profile
mkcert other.example.com
sed -i 's|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES="custom-certs,internal-db"|' .env
if PLUMBER_PREFLIGHT_OFFLINE=1 bash scripts/preflight.sh --post >/dev/null; then echo "FAIL: --post accepted a certificate for another domain"; exit 1; fi
rm -f "$CERTS"/*.pem
sed -i 's|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES="letsencrypt,internal-db"|' .env
echo "  ok   preflight.sh --tls"

# preflight --pre: an unreachable host is a warning, never a failure, unless the step that
# needs it was asked for. A dead proxy makes every host unreachable; docker and the ports
# are not this check's subject, so only the outbound lines are read.
OUT=$(HTTPS_PROXY=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 bash scripts/preflight.sh --pre --no-ports 2>&1 || true)
grep -q "!.*Docker Hub is not reachable through HTTPS_PROXY" <<<"$OUT" || { echo "FAIL: an unreachable registry should be a warning"; echo "$OUT"; exit 1; }
grep -q "registry-1.docker.io, auth.docker.io and production.cloudflare.docker.com" <<<"$OUT" || { echo "FAIL: the registry hint should name the hosts to open"; exit 1; }
grep -q "!.*gitlab.com is not reachable" <<<"$OUT" || { echo "FAIL: gitlab.com unreachable should be a warning by default"; echo "$OUT"; exit 1; }
grep -q "✗.*github\|✗.*Docker Hub\|✗.*gitlab.com" <<<"$OUT" && { echo "FAIL: no outbound host may fail an install that does not need it"; echo "$OUT"; exit 1; }
OUT=$(HTTPS_PROXY=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 bash scripts/preflight.sh --pre --no-ports --component 2>&1 || true)
grep -q "✗.*gitlab.com is not reachable" <<<"$OUT" || { echo "FAIL: --component should make gitlab.com required"; echo "$OUT"; exit 1; }
OUT=$(PLUMBER_PREFLIGHT_OFFLINE=1 bash scripts/preflight.sh --pre --no-ports 2>&1 || true)
grep -q "reachable" <<<"$OUT" && { echo "FAIL: PLUMBER_PREFLIGHT_OFFLINE should skip the outbound checks"; exit 1; }
echo "  ok   preflight.sh --pre outbound checks"

# list-images.sh: the list, the mirror commands, the override file (compose-check.sh
# compares them with what Compose itself resolves)
N=$(bash scripts/list-images.sh | wc -l)
[ "$N" -ge 5 ] && [ "$(bash scripts/list-images.sh | grep -c '^docker\.io/[a-z]*/')" = "$N" ] || { echo "FAIL: list-images should print fully qualified Docker Hub names"; exit 1; }
OUT=$(bash scripts/list-images.sh --registry r.example.com/hub/)
[ "$(grep -c '^docker pull docker\.io/' <<<"$OUT")" = "$N" ] && [ "$(grep -c '^docker push r\.example\.com/hub/[a-z]' <<<"$OUT")" = "$N" ] && [ "$(grep -c '^docker tag docker\.io/[^ ]* r\.example\.com/hub/[a-z]' <<<"$OUT")" = "$N" ] || { echo "FAIL: --registry should print pull, tag and push for each image"; echo "$OUT"; exit 1; }
grep -q '^docker push r\.example\.com/hub/library/redis:' <<<"$OUT" || { echo "FAIL: a one-word Docker Hub image goes under library/"; exit 1; }
if bash scripts/list-images.sh --write-override >/dev/null 2>&1; then echo "FAIL: --write-override needs --registry"; exit 1; fi
bash scripts/list-images.sh --registry r.example.com --write-override >/dev/null
grep -q '^# Generated by scripts/list-images.sh --registry r.example.com ' compose.registry.yml && grep -q '^    image: r.example.com/getplumber/platform-backend:v' compose.registry.yml || { echo "FAIL: the default override file should be compose.registry.yml, with its registry in the header"; exit 1; }
bash scripts/list-images.sh --registry r.example.com --local --write-override "$WORK/local.yml" >/dev/null
grep -q '^  traefik:$' "$WORK/local.yml" && ! grep -q 'traefik-le' "$WORK/local.yml" || { echo "FAIL: --local should list the services of compose.local.yml only"; exit 1; }
# the COMPOSE_FILE line it prints works for the path given: relative inside the project, absolute outside
bash scripts/list-images.sh --registry r.example.com --write-override "$PWD/overrides.yml" | grep -qx "    COMPOSE_FILE='compose.yml:overrides.yml'" || { echo "FAIL: an absolute path inside the project should be printed relative"; exit 1; }
ELSEWHERE=$(mktemp -d)
bash scripts/list-images.sh --registry r.example.com --write-override "$ELSEWHERE/o.yml" | grep -qx "    COMPOSE_FILE='compose.yml:$ELSEWHERE/o.yml'" || { echo "FAIL: a path outside the project should be printed absolute"; rm -rf "$ELSEWHERE"; exit 1; }
rm -rf "$ELSEWHERE"
bash scripts/list-images.sh --registry r.example.com --write-override | grep -qx "    COMPOSE_FILE='compose.yml:compose.registry.yml'" || { echo "FAIL: the default override should be printed by its name"; exit 1; }
rm -f compose.registry.yml overrides.yml
echo "  ok   list-images.sh"

# component-mirror.sh: argument contract and the dry run (no network involved)
OUT=$(bash scripts/component-mirror.sh --dry-run --gitlab-url gitlab.example.com/ --group /acme/) || { echo "FAIL: dry run should exit 0"; exit 1; }
grep -q "Project:       acme/plumber" <<<"$OUT" || { echo "FAIL: dry run should resolve acme/plumber"; echo "$OUT"; exit 1; }
grep -q "GitLab:        https://gitlab.example.com$" <<<"$OUT" || { echo "FAIL: dry run should normalise the GitLab URL"; echo "$OUT"; exit 1; }
grep -q "component_path = acme/plumber" <<<"$OUT" || { echo "FAIL: dry run should print the Settings value"; exit 1; }
if bash scripts/component-mirror.sh --dry-run --gitlab-url https://gitlab.example.com >/dev/null 2>&1; then echo "FAIL: --group is required"; exit 1; fi
if env -u PLUMBER_COMPONENT_TOKEN bash scripts/component-mirror.sh --gitlab-url https://gitlab.example.com --group acme >/dev/null 2>&1; then echo "FAIL: a missing token must fail before any network call"; exit 1; fi
# operator-facing messages point at the wrapper that asks for the token, never at the mirror
OUT=$(env -u PLUMBER_COMPONENT_TOKEN bash scripts/component-mirror.sh --gitlab-url https://gitlab.example.com --group acme 2>&1 || true)
grep -q "./scripts/component-update.sh --gitlab-url https://gitlab.example.com --project acme/plumber" <<<"$OUT" || { echo "FAIL: a missing token should point at component-update.sh"; echo "$OUT"; exit 1; }
if grep -n 'run.*component-mirror\.sh\|PLUMBER_COMPONENT_TOKEN=\.\.\.' scripts/component-mirror.sh | grep -v '^1[0-9]:'; then echo "FAIL: a message still tells the operator to run component-mirror.sh"; exit 1; fi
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
