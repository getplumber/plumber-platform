#!/usr/bin/env bash
# Runs install.sh end to end against a fake `docker` (and a fake GitLab behind a
# fake `curl`), in a scratch copy, with the answers typed on a pseudo-terminal.
# Nothing real is pulled, started or written outside the scratch directory.
# Covers the paths a blocked registry and a failed start take: a pull failure
# before anything is written, a failed `up -d`, the refusal of an existing .env,
# --resume, the volume guard, the TLS file checks and the readiness timeout.
#   scripts/ci/install-check.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO="$PWD"

command -v script >/dev/null 2>&1 || { echo "install-check: 'script' (util-linux) is required"; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
SHIM="$WORK/shim"
mkdir -p "$SHIM/bin"

# --- fake docker: answers what install.sh and preflight.sh ask, fails on demand ------------
cat > "$SHIM/bin/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> "$SHIM/calls"
case "$1" in
    info) exit 0 ;;
    ps) exit 0 ;;
    volume) cat "$SHIM/volumes" 2>/dev/null; exit 0 ;;
    compose) shift ;;
    *) exit 0 ;;
esac
while [ "${1:-}" = "-f" ]; do shift 2; done
case "${1:-}" in
    version) echo "2.30.0" ;;
    pull)
        if [ -f "$SHIM/fail-pull" ]; then
            echo 'Error response from daemon: Get "https://registry-1.docker.io/v2/": net/http: request canceled while waiting for connection' >&2
            exit 1
        fi ;;
    up)
        if [ -f "$SHIM/fail-up" ]; then
            echo 'Error response from daemon: driver failed programming external connectivity: address already in use' >&2
            exit 1
        fi ;;
    exec)
        case "$*" in
            *readyz*) [ ! -f "$SHIM/fail-ready" ] ;;
            *plumber-bootstrap*)
                echo "secret-in-env=${PLUMBER_BOOTSTRAP_CLIENT_SECRET:+yes}" >> "$SHIM/calls"
                if [ -f "$SHIM/fail-bootstrap" ]; then
                    echo 'plumber-bootstrap: no GitLab answered at https://gitlab.example.com/api/v4/version' >&2
                    exit 2
                fi ;;
        esac ;;
    logs) echo 'backend-1  | {"level":"ERROR","msg":"database migration failed"}' ;;
    ps) ;;
esac
EOF
# --- fake curl: a GitLab that knows one token, one group -----------------------------------
cat > "$SHIM/bin/curl" <<'EOF'
#!/bin/bash
url="${*: -1}"
want_code=false
for a in "$@"; do case "$a" in *http_code*) want_code=true ;; esac; done
code=200 body=""
case "$url" in
    */api/v4/user) body='{"id":7,"username":"owner","is_admin":false}' ;;
    */api/v4/groups/acme%2Fplatform) body='{"id":42,"full_path":"acme/platform","visibility":"private"}' ;;
    */api/v4/groups/42/members/all/7) body='{"id":7,"access_level":50}' ;;
    */api/v4/groups/*) code=404; body='{"message":"404 Group Not Found"}' ;;
esac
if [ "$want_code" = true ]; then printf '%s\n%s' "$body" "$code"; fi
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$SHIM/bin/ss"      # every port is free
chmod +x "$SHIM/bin/"*
export SHIM

# A git repository the component "source" check can reach without a network.
git init -q --bare "$WORK/component-source.git"

FAILED=0
ok() { echo "  ok   $1"; }
ko() { echo "  FAIL $1"; FAILED=1; }
has() { grep -qF -- "$2" "$OUT" && ok "$1" || { ko "$1"; echo "       missing: $2"; }; }
hasnt() { grep -qF -- "$2" "$OUT" && { ko "$1"; echo "       unexpected: $2"; } || ok "$1"; }

fresh() { # fresh <dir>: a scratch checkout
    rm -rf "$1"; mkdir -p "$1"
    cp -r "$REPO/install.sh" "$REPO/compose.yml" "$REPO/compose.local.yml" "$REPO/.env.example" "$REPO/scripts" "$REPO/.docker" "$1/"
    rm -f "$1/.docker/ca-certificates/"*.pem "$1/.docker/ca-certificates/"*.crt "$1/.docker/ca-certificates/plumber-ca.bundle" "$1/.docker/traefik/certs/"*.pem
    : > "$SHIM/calls"; rm -f "$SHIM"/fail-* "$SHIM/volumes"
}
OUT="$WORK/out"
RC=0
EXTRA_ENV=()   # extra environment for the next run(s)
run() { # run <dir> <answers, one per line> [install.sh arguments]: sets OUT (file) and RC
    local dir="$1" answers="$2"; shift 2
    local -a lines=()
    local pid answer size=0 answered=-1 deadline
    RC=0
    : > "$OUT"
    rm -f "$WORK/answers"; mkfifo "$WORK/answers"
    ( cd "$dir" && exec env -u COMPOSE_FILE ${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"} PATH="$SHIM/bin:$PATH" PLUMBER_PREFLIGHT_OFFLINE=1 \
        PLUMBER_INSTALL_PROBE_INTERVAL=0 PLUMBER_COMPONENT_SOURCE="$WORK/component-source.git" \
        script -qec "bash install.sh $*" /dev/null ) < "$WORK/answers" > "$OUT" 2>&1 &
    pid=$!
    exec 9> "$WORK/answers"
    # Type each answer when its prompt is on screen (every prompt ends with ": " and
    # no newline), the way a person does. Answers written ahead of their prompt sit
    # in the terminal's buffer, which the character-by-character secret prompts do
    # not survive: that is a property of a pre-filled terminal, not of install.sh.
    mapfile -t lines <<< "${answers%$'\n'}"
    deadline=$(( $(date +%s) + ${INSTALL_CHECK_TIMEOUT:-120} ))
    for answer in "${lines[@]}"; do
        while kill -0 "$pid" 2>/dev/null; do
            size=$(wc -c < "$OUT")
            if [ "$size" != "$answered" ] && [ "$(tail -c 2 "$OUT")" = ": " ]; then
                break
            fi
            if [ "$(date +%s)" -ge "$deadline" ]; then break; fi
            sleep 0.05
        done
        kill -0 "$pid" 2>/dev/null || break
        if [ "$(date +%s)" -ge "$deadline" ]; then break; fi
        printf '%s\n' "$answer" >&9
        answered=$size
    done
    # Out of answers: a prompt still waiting would wait for ever. Make it a failure.
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            pkill -P "$pid" 2>/dev/null || true
            kill "$pid" 2>/dev/null || true
            echo "  FAIL install.sh was still waiting after ${INSTALL_CHECK_TIMEOUT:-120}s (last lines below)"
            tail -n 15 "$OUT"
            FAILED=1
            break
        fi
        sleep 0.05
    done
    wait "$pid" || RC=$?
    exec 9>&-
    tr -d '\r' < "$OUT" > "$OUT.clean" && mv "$OUT.clean" "$OUT"
    if [ -n "${INSTALL_CHECK_DEBUG:-}" ]; then cat "$OUT"; fi
}
cert() { # cert <dir> <name in the certificate> [key of another pair]
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$2" -addext "subjectAltName=DNS:$2" \
        -keyout "$1/.docker/traefik/certs/plumber_privkey.pem" -out "$1/.docker/traefik/certs/plumber_fullchain.pem" >/dev/null 2>&1
    if [ -n "${3:-}" ]; then
        openssl genrsa -out "$1/.docker/traefik/certs/plumber_privkey.pem" 2048 >/dev/null 2>&1
    fi
}

# --- 1. the registry is blocked: stop before any question, nothing written ------------------
D="$WORK/pull"; fresh "$D"; touch "$SHIM/fail-pull"
run "$D" $'2\n'
echo "pull failure (local)"
[ "$RC" != 0 ] && ok "exits non-zero" || ko "exits non-zero"
[ ! -f "$D/.env" ] && ok "no .env written" || ko "no .env written"
has "names the three Docker Hub hosts" "registry-1.docker.io   auth.docker.io   production.cloudflare.docker.com"
has "gives the mirror commands" "./scripts/list-images.sh --registry registry.example.com | sh"
has "gives the override command for this stack" "./scripts/list-images.sh --registry registry.example.com --local --write-override"
has "gives the retry with COMPOSE_FILE" "COMPOSE_FILE=compose.local.yml:compose.registry.yml ./install.sh"
grep -q "docker compose -f compose.local.yml pull" "$SHIM/calls" && ok "without an override the local stack is named with -f" || ko "without an override the local stack is named with -f"
has "says nothing was written" "Nothing has been written"
hasnt "asks no configuration question" "GitLab instance URL"

# --- 1b. COMPOSE_FILE in the environment: no -f (Compose would ignore the override) ---------
D="$WORK/override"; fresh "$D"; touch "$SHIM/fail-pull"
EXTRA_ENV=(COMPOSE_FILE=compose.local.yml:compose.registry.yml)
run "$D" $'2\n'
echo "pull failure with a registry override"
grep -q "^docker compose pull" "$SHIM/calls" && ok "plain docker compose, so COMPOSE_FILE applies" || ko "plain docker compose, so COMPOSE_FILE applies"
has "the message is about the override's registry" "COMPOSE_FILE is 'compose.local.yml:compose.registry.yml'"
EXTRA_ENV=(COMPOSE_FILE=compose.yml:compose.registry.yml)
run "$D" $'2\n'
has "a list for the other stack is refused" "this deployment type uses compose.local.yml"
EXTRA_ENV=()

# --- 2. production, TLS key of another pair: stopped before `up -d`, then resumed -----------
D="$WORK/prod"; fresh "$D"; cert "$D" plumber.example.com mismatch
# production, domain, gitlab, instance scope, app id, secret, custom certs, Enter (check),
# skip, no CA, internal db, component yes, wrong group, token, again, right group, token
EXTRA_ENV=(COMPOSE_FILE=compose.yml:compose.registry.yml)
run "$D" $'1\nplumber.example.com\ngitlab.example.com\n1\napp123\ns3cret\n2\n\nskip\nn\n1\ny\nacme/nope\ntok\ny\nacme/platform\ntok\n'
EXTRA_ENV=()
echo "production, mismatched TLS key"
has "the mismatch is named" "The private key does not match the certificate"
has "the wrong group is explained" "This is the group's full path from the root, for example parent/child"
has "the right group is accepted" "owner can create acme/platform/plumber and publish it"
has "the component source is checked from this host" "This host can clone"
has "Plumber is not started" "Plumber is not started: the TLS certificate files did not pass their checks"
grep -q "compose up" "$SHIM/calls" && ko "up -d is never called" || ok "up -d is never called"
[ "$RC" != 0 ] && ok "exits non-zero" || ko "exits non-zero"
[ -f "$D/.env" ] && ok ".env written" || ko ".env written"
grep -q "^PLUMBER_COMPONENT_PROJECT='acme/platform/plumber'" "$D/.env" && ok "component project saved" || ko "component project saved"
grep -q "^COMPOSE_FILE='compose.yml:compose.registry.yml'" "$D/.env" && ok "COMPOSE_FILE from the environment is saved to .env" || ko "COMPOSE_FILE from the environment is saved to .env"
grep -q "compose pull frontend backend redis traefik-le" "$SHIM/calls" && grep -q "compose pull postgres" "$SHIM/calls" \
    && ok "images pulled before the questions, postgres once chosen" || ko "images pulled before the questions, postgres once chosen"
ENV_SUM=$(sha256sum < "$D/.env")

# --- 3. a second plain run is still refused, and changes nothing ----------------------------
run "$D" $'n\n'
echo "existing .env, no --resume"
[ "$RC" != 0 ] && ok "refused" || ko "refused"
has "the protection message is kept" ".env already exists"
has "resume is offered" "./install.sh --resume"
[ "$(sha256sum < "$D/.env")" = "$ENV_SUM" ] && ok ".env untouched" || ko ".env untouched"

# --- 4. resume with the files fixed, `up -d` fails: the exact remaining commands -------------
cert "$D" plumber.example.com
: > "$SHIM/calls"; touch "$SHIM/fail-up"; echo "plumber_postgres-data" > "$SHIM/volumes"
# connection yes, instance scope, app id, secret, component yes (default), group (default), token, start yes
run "$D" $'y\n1\napp123\ns3cret\n\n\ntok\ny\n' --resume
echo "resume, up -d fails"
[ "$RC" != 0 ] && ok "exits non-zero" || ko "exits non-zero"
hasnt "the volume guard does not stop a resume" "already exists on this host"
hasnt "saved answers are not asked again" "Plumber domain name"
has "says where the install stands" "Where this install stands"
has "start command" "docker compose up -d"
has "bootstrap command with the operator's values" "backend plumber-bootstrap -base-url https://gitlab.example.com -client-id app123 -scope instance"
has "component command with the operator's values" "./scripts/component-update.sh --gitlab-url https://gitlab.example.com --project acme/platform/plumber"
has "resume command" "./install.sh --resume"
has "the override's registry is named on a failed start" "COMPOSE_FILE is 'compose.yml:compose.registry.yml'"
[ "$(sha256sum < "$D/.env")" = "$ENV_SUM" ] && ok ".env and its secrets untouched" || ko ".env and its secrets untouched"

# --- 5. resume, everything works: start, bootstrap ------------------------------------------
: > "$SHIM/calls"; rm -f "$SHIM/fail-up"
run "$D" $'y\n1\napp123\ns3cret\nn\ny\n' --resume
echo "resume, success"
[ "$RC" = 0 ] && ok "exits zero" || { ko "exits zero"; tail -n 30 "$OUT"; }
has "connection configured" "GitLab connection configured"
grep -q "exec -T frontend wget .*http://backend:8080/readyz" "$SHIM/calls" && ok "readiness asked through the frontend container" || ko "readiness asked through the frontend container"
grep -q "docker run" "$SHIM/calls" && ko "no extra image is run" || ok "no extra image is run"
grep -q "plumber-bootstrap -base-url https://gitlab.example.com -client-id app123 -scope instance" "$SHIM/calls" && grep -q "secret-in-env=yes" "$SHIM/calls" \
    && ok "bootstrap called with the values, secret through the environment" || ko "bootstrap called with the values, secret through the environment"
grep -q "s3cret" "$SHIM/calls" && ko "the secret is on no command line" || ok "the secret is on no command line"
[ "$(sha256sum < "$D/.env")" = "$ENV_SUM" ] && ok ".env and its secrets untouched" || ko ".env and its secrets untouched"

# --- 6. the backend never answers: its last log lines, then the bootstrap command -----------
: > "$SHIM/calls"; touch "$SHIM/fail-ready"
run "$D" $'y\n1\napp123\ns3cret\nn\ny\n' --resume
echo "readiness timeout"
[ "$RC" != 0 ] && ok "exits non-zero" || ko "exits non-zero"
has "says it did not become ready" "The backend did not become ready in 3 minutes. Its last log lines:"
has "prints the backend log" "database migration failed"
has "prints the bootstrap command" "backend plumber-bootstrap -base-url https://gitlab.example.com -client-id app123 -scope instance"

# --- 6a. bootstrap refuses: its own message is shown, the flag is named, never passed ---------
: > "$SHIM/calls"; rm -f "$SHIM/fail-ready"; touch "$SHIM/fail-bootstrap"
run "$D" $'y\n1\napp123\ns3cret\nn\ny\n' --resume
echo "bootstrap refuses"
[ "$RC" != 0 ] && ok "exits non-zero" || ko "exits non-zero"
has "the binary's own message is printed" "plumber-bootstrap: no GitLab answered at https://gitlab.example.com/api/v4/version"
has "the exit code is given" "Bootstrap failed (exit code 2)"
has "the hint names -skip-url-check" "add -skip-url-check"
grep -q -- "plumber-bootstrap.*-skip-url-check" "$SHIM/calls" && ko "the flag is never passed by the installer" || ok "the flag is never passed by the installer"
rm -f "$SHIM/fail-bootstrap"

# --- 6b. a step nobody anticipated fails after .env exists: never without a word ------------
: > "$SHIM/calls"; rm -f "$SHIM/fail-ready"; echo "not a certificate" > "$D/.docker/ca-certificates/broken.pem"
run "$D" $'n\nn\n' --resume
echo "unexpected failure (a CA file that is not a certificate)"
[ "$RC" != 0 ] && ok "exits non-zero" || ko "exits non-zero"
has "says it stopped" "The installer stopped before the end"
has "says where the install stands" "Where this install stands"
has "start command" "docker compose up -d"
rm -f "$D/.docker/ca-certificates/broken.pem"

# --- 7. a fresh install on a host that already has the database volume is still refused -----
D="$WORK/volume"; fresh "$D"; echo "plumber_postgres-data" > "$SHIM/volumes"
run "$D" $'1\n'
echo "fresh install, existing database volume"
[ "$RC" != 0 ] && ok "refused" || ko "refused"
has "the volume guard still holds" 'the Docker volume "plumber_postgres-data" already exists on this host'
has "the migration guide is linked" "https://getplumber.io/docs/installation/migrate-from-v1"
[ ! -f "$D/.env" ] && ok "no .env written" || ko "no .env written"

# --- 8. --resume with nothing to resume ------------------------------------------------------
D="$WORK/nothing"; fresh "$D"
run "$D" "" --resume
echo "--resume without .env"
[ "$RC" != 0 ] && ok "refused" || ko "refused"
has "says there is nothing to resume" "there is no install to resume"

[ "$FAILED" = 0 ] && echo "install-check: all good" || { echo "install-check: FAILED"; exit 1; }
