#!/bin/bash

# Plumber Installer
# Interactive setup wizard for self-managed Plumber instances.
#
# Usage:
#   # Option A: One-liner (clones the repo automatically)
#   curl -fsSL https://raw.githubusercontent.com/getplumber/plumber-platform/main/install.sh | bash
#
#   # Option B: From a cloned repository
#   git clone https://github.com/getplumber/plumber-platform.git plumber-platform
#   cd plumber-platform
#   ./install.sh
#
#   # Continue an install that stopped part-way (images not pulled, stack not
#   # started, GitLab connection or component not configured). Keeps .env, lets you
#   # correct the GitLab URL, and asks again for what is never stored: the OAuth
#   # application and the tokens.
#   ./install.sh --resume
#
#   # Skip the check that the published ports (80 and 443, or 3000 for a local
#   # install) are free, for a host where a Compose override remaps them.
#   ./install.sh --no-ports
#
# Environment:
#   PLUMBER_DIR        Directory of the checkout for the one-liner (default: plumber-platform)
#   COMPOSE_FILE       Compose's own variable: the compose file of this deployment type first,
#                      then your override files (a registry override written by
#                      ./scripts/list-images.sh --write-override, remapped ports, ...), as in
#                      COMPOSE_FILE=compose.yml:compose.registry.yml
#                      Written to .env, where Compose reads it from then on.

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

REPO_URL="https://github.com/getplumber/plumber-platform.git"
RAW_INSTALL_URL="https://raw.githubusercontent.com/getplumber/plumber-platform/main/install.sh"
# PLUMBER_DIR lets an operator put the checkout somewhere else, which is the
# way out when the default name is already taken (see the guard below).
REPO_DIR="${PLUMBER_DIR:-plumber-platform}"
# The public page for moving from Plumber v1 to v2.
MIGRATION_GUIDE_URL="https://getplumber.io/docs/installation/migrate-from-v1"

RESUME=false
NO_PORTS=false
for ARG in "$@"; do
    case "$ARG" in
        --resume) RESUME=true ;;
        --no-ports) NO_PORTS=true ;;
        -h|--help) sed -n '3,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: ${ARG} (see --help)"; exit 2 ;;
    esac
done

# Where the install stands, for the summary printed when it stops early.
ENV_WRITTEN=false          # .env holds this install's configuration and secrets
STACK_STARTED=false        # `up -d` succeeded
CONFIGURE_CONNECTION=true  # false on a resume whose GitLab connection is already configured
BOOTSTRAP_DONE=false
COMPONENT_REQUESTED=false
COMPONENT_DONE=false
COMPONENT_GROUP=""
EXPLAINED=false            # the remaining commands were already printed
TLS_FILES_STATE="ok"       # ok | missing | invalid (custom certificates only)
COMPOSE_CMD="docker compose"
INSTALL_TMP=""

# =============================================================================
# Helpers
# =============================================================================

# A bare host name: labels of letters, digits and hyphens joined by dots, nothing else.
# No scheme, port, path, space or trailing dot.
valid_host_name() {
    local name="$1"
    [ "${#name}" -le 253 ] || return 1
    [[ "$name" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

prompt() {
    local VARNAME="$1"
    local MESSAGE="$2"
    local DEFAULT="${3:-}"
    local VALUE=""

    while true; do
        if [ -n "$DEFAULT" ]; then
            echo -ne "${BOLD}${MESSAGE}${NC} ${DIM}(${DEFAULT})${NC}: "
        else
            echo -ne "${BOLD}${MESSAGE}${NC}: "
        fi
        read -r VALUE < /dev/tty
        VALUE="${VALUE:-$DEFAULT}"

        if [ -n "$VALUE" ]; then
            printf -v "$VARNAME" '%s' "$VALUE"
            return
        fi
        echo -e "${RED}  This field is required.${NC}"
    done
}

prompt_secret() {
    local VARNAME="$1"
    local MESSAGE="$2"
    local VALUE=""
    local CHAR=""

    while true; do
        VALUE=""
        echo -ne "${BOLD}${MESSAGE}${NC}: "
        stty -echo < /dev/tty 2>/dev/null || true
        while IFS= read -r -n1 CHAR < /dev/tty; do
            if [[ -z "$CHAR" ]]; then
                break
            elif [[ "$CHAR" == $'\x7f' ]] || [[ "$CHAR" == $'\b' ]]; then
                if [ -n "$VALUE" ]; then
                    VALUE="${VALUE%?}"
                    echo -ne "\b \b"
                fi
            else
                VALUE+="$CHAR"
                echo -ne "*"
            fi
        done
        stty echo < /dev/tty 2>/dev/null || true
        echo ""

        if [ -n "$VALUE" ]; then
            printf -v "$VARNAME" '%s' "$VALUE"
            return
        fi
        echo -e "${RED}  This field is required.${NC}"
    done
}

prompt_secret_optional() {
    local VARNAME="$1"
    local MESSAGE="$2"
    local VALUE=""
    local CHAR=""

    echo -ne "${BOLD}${MESSAGE}${NC} ${DIM}(leave empty to skip)${NC}: "
    stty -echo < /dev/tty 2>/dev/null || true
    while IFS= read -r -n1 CHAR < /dev/tty; do
        if [[ -z "$CHAR" ]]; then
            break
        elif [[ "$CHAR" == $'\x7f' ]] || [[ "$CHAR" == $'\b' ]]; then
            if [ -n "$VALUE" ]; then
                VALUE="${VALUE%?}"
                echo -ne "\b \b"
            fi
        else
            VALUE+="$CHAR"
            echo -ne "*"
        fi
    done
    stty echo < /dev/tty 2>/dev/null || true
    echo ""
    printf -v "$VARNAME" '%s' "$VALUE"
}

prompt_optional() {
    local VARNAME="$1"
    local MESSAGE="$2"
    local DEFAULT="${3:-}"

    if [ -n "$DEFAULT" ]; then
        echo -ne "${BOLD}${MESSAGE}${NC} ${DIM}(${DEFAULT})${NC}: "
    else
        echo -ne "${BOLD}${MESSAGE}${NC} ${DIM}(leave empty to skip)${NC}: "
    fi
    read -r VALUE < /dev/tty
    VALUE="${VALUE:-$DEFAULT}"
    printf -v "$VARNAME" '%s' "$VALUE"
}

env_line() {
    printf "%s='%s'\n" "$1" "$2"
}

prompt_choice() {
    local VARNAME="$1"
    local MESSAGE="$2"
    shift 2
    local OPTIONS=("$@")
    local NUM_OPTIONS=${#OPTIONS[@]}

    echo -e "${BOLD}${MESSAGE}${NC}"
    for i in "${!OPTIONS[@]}"; do
        echo "  $((i + 1)). ${OPTIONS[$i]}"
    done

    while true; do
        echo -ne "${BOLD}Choice${NC} ${DIM}(1-${NUM_OPTIONS})${NC}: "
        read -r CHOICE < /dev/tty
        if [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "$NUM_OPTIONS" ]; then
            printf -v "$VARNAME" '%s' "$CHOICE"
            return
        fi
        echo -e "${RED}  Please enter a number between 1 and ${NUM_OPTIONS}.${NC}"
    done
}

prompt_confirm() {
    local MESSAGE="$1"
    local DEFAULT="${2:-Y}"

    if [ "$DEFAULT" = "Y" ]; then
        echo -ne "${BOLD}${MESSAGE}${NC} ${DIM}(Y/n)${NC}: "
    else
        echo -ne "${BOLD}${MESSAGE}${NC} ${DIM}(y/N)${NC}: "
    fi
    read -r REPLY < /dev/tty
    REPLY="${REPLY:-$DEFAULT}"

    case "$REPLY" in
        [yY][eE][sS]|[yY]) return 0 ;;
        *) return 1 ;;
    esac
}

# A prompt needs a terminal.
can_prompt() { ( exec < /dev/tty ) 2>/dev/null; }

# env_get <KEY>: the value saved in .env (quotes removed), empty when absent.
env_get() {
    sed -n "s/^$1=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}$/\1/p" .env 2>/dev/null | head -n 1
}

# env_set <KEY> <VALUE>: replace or add one line of .env.
env_set() {
    sed -i."" "/^$1=/d" .env
    rm -f .env."" 2>/dev/null || true
    env_line "$1" "$2" >> .env
}

# The registry of a registry override in COMPOSE_FILE, empty when there is none.
# Only a file written by scripts/list-images.sh counts (its first line says so):
# COMPOSE_FILE may just as well name an override that remaps ports.
override_registry() {
    local f
    for f in ${COMPOSE_FILES//:/ }; do
        sed -n 's|^# Generated by scripts/list-images.sh --registry \([^ ]*\) .*|\1|p' "$f" 2>/dev/null
    done | head -n 1 || true
}

# What to do when images cannot be pulled. $1 is the command that retries.
print_registry_help() {
    local retry="$1" main="${MAIN_COMPOSE_FILE:-compose.yml}" local_flag="" registry
    if [ "$main" = "compose.local.yml" ]; then
        local_flag=" --local"
    fi
    registry="$(override_registry)"
    if [ -n "$registry" ]; then
        echo "  The images come from ${registry} (the registry override in COMPOSE_FILE='${COMPOSE_FILES}')."
        echo "  Check that this host can reach it, that 'docker login ${registry%%/*}' was run if it needs"
        echo "  credentials, and that it holds every image. The commands that copy them there:"
        echo "      ./scripts/list-images.sh --registry ${registry}"
        echo "  Then run: ${retry}"
        return 0
    fi
    echo "  The Docker daemon of this host must reach Docker Hub over HTTPS (port 443):"
    echo "      registry-1.docker.io   auth.docker.io   production.cloudflare.docker.com"
    echo "  Behind a proxy, the Docker DAEMON needs it, not only this shell:"
    echo "      https://docs.docker.com/engine/daemon/proxy/"
    echo "  To test once it is fixed:"
    echo "      docker pull $(bash scripts/list-images.sh 2>/dev/null | head -n 1)"
    echo ""
    echo "  No access to Docker Hub? Pull from your own registry or mirror instead (README, \"Private"
    echo "  registry or mirror\"). On a machine that reaches Docker Hub and your registry:"
    echo "      ./scripts/list-images.sh --registry registry.example.com | sh"
    echo "  Then here:"
    echo "      ./scripts/list-images.sh --registry registry.example.com${local_flag} --write-override"
    echo "      COMPOSE_FILE=${COMPOSE_FILES:-$main}:compose.registry.yml ${retry}"
}

# pull_images <retry command> [service...]: pull now, so a blocked registry is found
# before anything depends on it, and explained. No service means every service
# of the profiles in .env. The placeholders only silence Compose's "variable is
# not set" warnings while there is no .env yet; a pull reads none of them.
pull_images() {
    local retry="$1"; shift
    echo ""
    echo "Pulling the images (this can take a few minutes)..."
    # shellcheck disable=SC2086
    if DOMAIN_NAME="${DOMAIN_NAME:-unset}" GITLAB_URL="${GITLAB_URL:-unset}" \
        PLUMBER_TOKEN_ENCRYPTION_KEY="${PLUMBER_TOKEN_ENCRYPTION_KEY:-unset}" \
        PLUMBER_DB_PASSWORD="${PLUMBER_DB_PASSWORD:-unset}" PLUMBER_REDIS_PASSWORD="${PLUMBER_REDIS_PASSWORD:-unset}" \
        $COMPOSE_CMD pull "$@" < /dev/null; then
        echo -e "${GREEN}✓${NC} Images pulled"
        return 0
    fi
    echo ""
    echo -e "${RED}✗ The images could not be pulled${NC} (docker's own message is above)."
    print_registry_help "$retry"
    return 1
}

# The bootstrap command, with this install's values.
print_bootstrap_commands() {
    local scope="${PLUMBER_SCOPE:-}"
    echo "  read -rs -p \"OAuth application secret: \" PLUMBER_BOOTSTRAP_CLIENT_SECRET; echo; export PLUMBER_BOOTSTRAP_CLIENT_SECRET"
    if [ "$scope" = "group" ]; then
        echo "  read -rs -p \"GitLab access token: \" PLUMBER_BOOTSTRAP_TOKEN; echo; export PLUMBER_BOOTSTRAP_TOKEN"
        echo -e "    ${BOLD}${COMPOSE_CMD} exec -T -e PLUMBER_BOOTSTRAP_CLIENT_SECRET -e PLUMBER_BOOTSTRAP_TOKEN \\"
    else
        echo -e "    ${BOLD}${COMPOSE_CMD} exec -T -e PLUMBER_BOOTSTRAP_CLIENT_SECRET \\"
    fi
    echo -e "      backend plumber-bootstrap -base-url ${GITLAB_URL:-<gitlab-url>} -client-id ${GITLAB_OAUTH2_CLIENT_ID:-<application-id>} -scope ${scope:-instance}${ROOT_GROUP:+ -root-group ${ROOT_GROUP}}${NC}"
    if [ -z "$scope" ]; then
        echo "  (for one root group instead of the whole instance: -scope group -root-group <path>, with the"
        echo "   group's access token exported as PLUMBER_BOOTSTRAP_TOKEN and passed with a second -e)"
    fi
    echo "  The command first checks that a GitLab answers at that URL, from the backend container. If the"
    echo "  backend cannot reach GitLab yet (network opened later) and the URL is right, add -skip-url-check."
}

print_bootstrap_hint() {
    echo ""
    echo "  To configure the GitLab connection later, run from this directory:"
    echo ""
    print_bootstrap_commands
}

print_component_command() {
    echo -e "    ${BOLD}./scripts/component-update.sh --gitlab-url ${GITLAB_URL:-<gitlab-url>} --project ${COMPONENT_GROUP:-<group>}/plumber${NC}"
    echo "  (it creates the project on its first run and asks for the GitLab token)"
}

# What is done and the exact commands that are left. Printed whenever the
# installer stops after .env was written, so it never ends without a word.
print_remaining() {
    EXPLAINED=true
    local n=1
    echo ""
    echo -e "${BOLD}Where this install stands${NC}"
    echo -e "  ${GREEN}✓${NC} Configuration and secrets are in $(pwd)/.env (keep it: its encryption key cannot be regenerated)"
    if [ "$STACK_STARTED" = true ]; then
        echo -e "  ${GREEN}✓${NC} Plumber is started"
    else
        echo -e "  ${RED}✗${NC} Plumber is not started"
    fi
    if [ "$CONFIGURE_CONNECTION" = true ]; then
        if [ "$BOOTSTRAP_DONE" = true ]; then
            echo -e "  ${GREEN}✓${NC} The GitLab connection is configured"
        else
            echo -e "  ${RED}✗${NC} The GitLab connection is not configured: nobody can sign in yet"
        fi
    fi
    if [ "$COMPONENT_REQUESTED" = true ]; then
        if [ "$COMPONENT_DONE" = true ]; then
            echo -e "  ${GREEN}✓${NC} The Plumber component is published"
        else
            echo -e "  ${RED}✗${NC} The Plumber component is not published"
        fi
    fi
    echo ""
    echo "  Fix the cause shown above, then EITHER let the installer continue from here (it keeps .env and"
    echo "  asks again for the OAuth application and the tokens, which are never stored):"
    echo ""
    echo -e "    ${BOLD}./install.sh --resume${NC}"
    echo ""
    echo "  OR run what is left by hand, from $(pwd):"
    if [ "$STACK_STARTED" = false ]; then
        echo ""
        echo "  ${n}. Start Plumber:"
        echo -e "    ${BOLD}${COMPOSE_CMD} up -d${NC}"
        n=$((n + 1))
    fi
    if [ "$CONFIGURE_CONNECTION" = true ] && [ "$BOOTSTRAP_DONE" = false ]; then
        echo ""
        echo "  ${n}. Configure the GitLab connection, once the backend is up (\"control-plane backend listening\""
        echo "     in '${COMPOSE_CMD} logs backend'; the first boot runs the database migrations):"
        print_bootstrap_commands
        n=$((n + 1))
    fi
    if [ "$COMPONENT_REQUESTED" = true ] && [ "$COMPONENT_DONE" = false ]; then
        echo ""
        echo "  ${n}. Copy and publish the Plumber component:"
        print_component_command
    fi
    echo ""
}

on_exit() {
    local rc=$?
    stty echo < /dev/tty 2>/dev/null || true
    if [ -n "$INSTALL_TMP" ]; then
        rm -rf "$INSTALL_TMP"
    fi
    if [ "$rc" -ne 0 ] && [ "$ENV_WRITTEN" = true ] && [ "$EXPLAINED" = false ]; then
        echo ""
        echo -e "${RED}The installer stopped before the end (exit code ${rc}).${NC}"
        print_remaining
    fi
}
trap on_exit EXIT

# =============================================================================
# Step 1: Detect context and clone if needed
# =============================================================================

echo ""
echo -e "${BOLD}╔══════════════════════════════════════╗${NC}"
echo -e "${BOLD}║         Plumber Installer            ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════╝${NC}"
echo ""

if [ ! -f compose.yml ] || [ ! -f scripts/preflight.sh ]; then
    echo "Plumber repository not detected. Cloning..."
    echo ""

    # Check git is available
    if ! command -v git &> /dev/null; then
        echo -e "${RED}Error:${NC} Git is required but not installed."
        echo "  Install it: https://git-scm.com/downloads"
        exit 1
    fi

    # Check docker is available
    if ! command -v docker &> /dev/null; then
        echo -e "${RED}Error:${NC} Docker is required but not installed."
        echo "  Install it: https://docs.docker.com/get-docker/"
        exit 1
    fi

    if [ -d "$REPO_DIR" ]; then
        # Never pull into a directory that is not this repository.
        #
        # The v1 installer (github.com/getplumber/platform) clones into a
        # directory with this same name, so on any host that still runs v1 the
        # default target is already the LIVE v1 checkout. Pulling there would
        # move a running v1 to a different commit, changing its compose file
        # and image tags under it, and v2 would never be installed at all.
        existing_remote="$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || true)"
        case "$(printf '%s' "${existing_remote%.git}" | tr '[:upper:]' '[:lower:]')" in
            *getplumber/plumber-platform)
                : # this repository, safe to update
                ;;
            *)
                echo -e "${RED}Error:${NC} ${REPO_DIR}/ already exists and is not a checkout of this repository."
                if [ -n "$existing_remote" ]; then
                    echo "  It is a clone of ${existing_remote}."
                else
                    echo "  It is not a git repository."
                fi
                echo "  Nothing has been changed."
                echo ""
                echo "  Plumber v1 installs into a directory with this same name, so this is most"
                echo "  likely your existing v1. Install v2 beside it, in its own directory:"
                echo ""
                echo "      PLUMBER_DIR=plumber-v2 bash -c \"\$(curl -fsSL ${RAW_INSTALL_URL})\""
                echo ""
                exit 1
                ;;
        esac
        echo "Directory ${REPO_DIR} already exists, updating..."
        cd "$REPO_DIR"
        git pull --ff-only || true
    else
        git clone "$REPO_URL" "$REPO_DIR"
        cd "$REPO_DIR"
    fi
    echo ""
    echo -e "${GREEN}✓${NC} Repository ready at $(pwd)"
    echo ""
fi

if [ -f .env ] && [ "$RESUME" = false ]; then
    echo -e "${RED}Error:${NC} .env already exists in $(pwd)."
    echo "  It holds PLUMBER_TOKEN_ENCRYPTION_KEY, which seals every stored GitLab secret and cannot be regenerated"
    echo "  without losing them. To upgrade this install run ./scripts/update.sh; to start over, move .env away first."
    echo "  To install a SECOND, separate instance (for example v2 beside v1), give it its own directory:"
    echo "      PLUMBER_DIR=plumber-v2 bash -c \"\$(curl -fsSL ${RAW_INSTALL_URL})\""
    echo ""
    echo "  If a previous run of this installer stopped part-way (images not pulled, Plumber not started,"
    echo "  GitLab connection or component not configured), continue it. That keeps .env as it is:"
    echo "      cd $(pwd) && ./install.sh --resume"
    echo ""
    # Never overwritten, never resumed by accident: the default answer is no.
    if can_prompt && prompt_confirm "Resume that install now, keeping the existing .env?" "N"; then
        RESUME=true
    else
        exit 1
    fi
fi
if [ "$RESUME" = true ]; then
    if [ ! -f .env ]; then
        echo -e "${RED}Error:${NC} there is no .env in $(pwd), so there is no install to resume. Run ./install.sh"
        exit 1
    fi
    if [ -z "$(env_get GITLAB_URL)" ] || [ -z "$(env_get PLUMBER_TOKEN_ENCRYPTION_KEY)" ]; then
        echo -e "${RED}Error:${NC} $(pwd)/.env has no GITLAB_URL or no PLUMBER_TOKEN_ENCRYPTION_KEY: it was not written by a"
        echo "  complete configuration step, so there is nothing to resume. Check it against .env.example, or move it"
        echo "  away and run ./install.sh"
        exit 1
    fi
    ENV_WRITTEN=true
fi

# COMPOSE_FILE is Compose's own variable: the way a registry override written by
# scripts/list-images.sh reaches every `docker compose` command. On a first run it
# comes from the environment and is written to .env; from then on Compose reads it
# there itself, for this script, for update.sh and for a command typed by hand.
COMPOSE_FILES="${COMPOSE_FILE:-}"
if [ -z "$COMPOSE_FILES" ] && [ "$RESUME" = true ]; then
    COMPOSE_FILES="$(env_get COMPOSE_FILE)"
fi

# =============================================================================
# Step 1a: Choose deployment type
# =============================================================================
#
# Asked here, before the guards below, because it decides WHICH compose file
# this run will use and therefore which Compose project and which volumes it
# would touch: compose.yml is project "plumber", compose.local.yml is
# "plumber-local". The guards used to run first and always test "plumber", so a
# local install on a host with a production Plumber was refused over a project
# and a volume it was never going to touch, and the volume guard told the
# operator to delete the production database to get past it.

if [ "$RESUME" = true ]; then
    # Same rule as scripts/update.sh: only a production .env has a DOMAIN_NAME.
    if grep -q "^DOMAIN_NAME=" .env; then
        DEPLOY_TYPE="1"
        echo "Resuming the production install in $(pwd) (its .env is kept)."
    else
        DEPLOY_TYPE="2"
        echo "Resuming the local install in $(pwd) (its .env is kept)."
    fi
else
    prompt_choice DEPLOY_TYPE "Deployment type:" \
        "Production (domain, TLS, reverse proxy)" \
        "Local (localhost, no TLS)"
fi
echo ""

if [ "$DEPLOY_TYPE" = "2" ]; then
    COMPOSE_CMD="docker compose -f compose.local.yml"
    MAIN_COMPOSE_FILE="compose.local.yml"
else
    COMPOSE_CMD="docker compose"
    MAIN_COMPOSE_FILE="compose.yml"
fi
if [ -n "$COMPOSE_FILES" ]; then
    # The list must start with this deployment's own file: a production list on a
    # local install (or the reverse) would start the other stack.
    if [ "${COMPOSE_FILES%%:*}" != "$MAIN_COMPOSE_FILE" ]; then
        echo -e "${RED}Error:${NC} COMPOSE_FILE is '${COMPOSE_FILES}', but this deployment type uses ${MAIN_COMPOSE_FILE}."
        echo "  It must start with it, for example: COMPOSE_FILE=${MAIN_COMPOSE_FILE}:compose.registry.yml"
        echo "  Nothing has been changed."
        EXPLAINED=true
        exit 1
    fi
    # Compose ignores COMPOSE_FILE as soon as -f is passed, so the local stack is
    # named by the list too.
    COMPOSE_CMD="docker compose"
    export COMPOSE_FILE="$COMPOSE_FILES"
fi

# =============================================================================
# Step 1b: Refuse to adopt another Plumber's Compose project
# =============================================================================
#
# compose.yml declares `name: "plumber"`, and so does the v1 compose file
# (github.com/getplumber/platform). Docker Compose keys everything off that
# project name, not off the directory, so running `up` here while v1 exists
# does not create a second stack: it ADOPTS v1's. Observed on a v1 host, from
# a checkout in its own directory:
#
#   docker compose ls
#   NAME     CONFIG FILES
#   plumber  /root/plumber-v2/compose.yml,/root/plumber-platform/compose.yml
#
# v1's backend and frontend containers were replaced with v2 images and its
# postgres container was recreated with v2's credentials on v1's data volume
# (plumber_postgres-data). Nothing was lost only because postgres skips initdb
# on a non-empty data directory, so v2's role did not exist and its backend
# crash-looped on authentication. With a matching password, or a v1 whose
# database user happens to be `plumber`, v2's migrations would have run against
# the live v1 database.
#
# So: if this project name already has containers from another directory, stop.
PROJECT_NAME="$(sed -n 's/^name:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "$MAIN_COMPOSE_FILE" | head -n 1)"
if [ -n "$PROJECT_NAME" ]; then
    # The working directory recorded on each container of that project. Exact,
    # and needs nothing but docker.
    # `|| true` on the whole pipeline, not decoration: grep exits 1 when it
    # filters everything out, which is the NORMAL case on a host with no
    # Plumber yet, and `set -e` would abort the installer before its first
    # prompt. Found by installing on a freshly cleaned host.
    OTHER_DIRS="$(docker ps -a \
        --filter "label=com.docker.compose.project=${PROJECT_NAME}" \
        --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null \
        | grep -v "^$(pwd)$" | grep -v '^$' | sort -u || true)"
    if [ -n "$OTHER_DIRS" ]; then
        echo -e "${RED}Error:${NC} the Compose project \"${PROJECT_NAME}\" already exists on this host, from:"
        echo "$OTHER_DIRS" | sed 's/^/      /'
        echo "  Nothing has been changed."
        echo ""
        echo "  Plumber v1 uses this same project name, so starting here would take over that"
        echo "  stack and its data volume rather than install a second one. Docker Compose"
        echo "  identifies a stack by its project name, not by its directory."
        echo ""
        echo "  Install v2 on a different host. Keep v1 where it is until you have migrated"
        echo "  (see the migration guide: ${MIGRATION_GUIDE_URL}), then retire it."
        echo ""
        exit 1
    fi
fi

# =============================================================================
# Step 1c: Refuse to start on another Plumber's database volume
# =============================================================================
#
# Step 1b keys off CONTAINERS, and `docker compose down` removes those while
# keeping the volumes. So on a host that ran v1, after a perfectly ordinary
# `docker compose down`, step 1b passes and nothing stands between v2 and
# v1's database: compose would reuse the existing `plumber_postgres-data`,
# postgres skips initdb on a non-empty data directory, v2's role is never
# created, and the backend crash-loops on authentication with no hint as to
# why. That is the same failure step 1b describes, reached by the path a
# migrating customer actually takes (migration guide, step 2, option B).
#
# Without --resume, install.sh only ever means a FRESH install: it has already
# refused above if this directory has an .env, and an existing install is
# upgraded with scripts/update.sh instead. So there is no case where a database
# volume for this project should already exist, and we can refuse without
# ambiguity. A resumed install is the one exception: the volume is its own,
# created by the run it continues (step 1b still guards another directory's).
#
# Removing it is deliberately NOT offered here: deleting a database is the
# operator's decision, taken with a backup in hand, never an installer's.
if [ "$RESUME" = false ] && [ -n "$PROJECT_NAME" ]; then
    DB_VOLUME="${PROJECT_NAME}_postgres-data"
    if docker volume ls --format '{{.Name}}' 2>/dev/null | grep -qx "$DB_VOLUME"; then
        echo -e "${RED}Error:${NC} the Docker volume \"${DB_VOLUME}\" already exists on this host."
        echo "  Nothing has been changed."
        echo ""
        echo "  This is a fresh install, so it would start on a database it did not create."
        echo "  Plumber v1 uses this same volume name: if you have just stopped a v1 here,"
        echo "  that volume still holds its database, and postgres does not re-initialise a"
        echo "  data directory that already has one. v2 would come up unable to log into it."
        echo ""
        echo "  If you still need what is in it, back it up and keep the dump off this host:"
        echo ""
        echo "      docker run --rm -v ${DB_VOLUME}:/v -v \"\$PWD\":/out alpine \\"
        echo "          tar czf /out/plumber-db-volume.tgz -C /v ."
        echo ""
        echo "  Then remove it and run this installer again:"
        echo ""
        echo "      docker volume rm ${DB_VOLUME}"
        echo ""
        echo "  Migrating from v1? Follow the migration guide: export your v1 configuration"
        echo "  BEFORE removing this volume, or it goes with it."
        echo "      ${MIGRATION_GUIDE_URL}"
        echo ""
        exit 1
    fi
fi

# =============================================================================
# Step 3: Run pre-config checks
# =============================================================================

echo "Running pre-flight checks..."
if [ "$DEPLOY_TYPE" = "2" ]; then
    PREFLIGHT_FLAGS="--pre --local"
else
    PREFLIGHT_FLAGS="--pre"
fi
# A resumed install may already hold its own ports.
# shellcheck disable=SC2086
if [ "$NO_PORTS" = true ]; then
    PREFLIGHT_FLAGS="${PREFLIGHT_FLAGS} --no-ports"
    echo -e "${YELLOW}!${NC} --no-ports: the published ports are not checked. Plumber will not start if one is taken and no Compose override remaps it."
elif [ "$RESUME" = true ] && [ -n "$($COMPOSE_CMD ps -aq 2>/dev/null < /dev/null || true)" ]; then
    PREFLIGHT_FLAGS="${PREFLIGHT_FLAGS} --no-ports"
fi
# shellcheck disable=SC2086
if ! bash scripts/preflight.sh $PREFLIGHT_FLAGS; then
    echo ""
    echo -e "${RED}Pre-flight checks failed. Please fix the issues above and try again.${NC}"
    if [ "$NO_PORTS" = false ]; then
        echo "  If a port is reported in use and a Compose override remaps the published ports, run ./install.sh --no-ports"
    fi
    EXPLAINED=true
    exit 1
fi

# =============================================================================
# Step 3b: Pull the images
# =============================================================================
#
# Before the questions, not after: on a host that cannot reach the registry
# `up -d` used to be the first thing to find out, under `set -e`, after .env was
# written. The installer died there without a word, the GitLab connection and
# the component were never configured, and a second run was refused.
#
# A fresh production install does not know yet whether it uses the bundled
# postgres, so that one image is pulled right after the database question. Both
# traefik services use the same image; naming one is enough.

# The one-liner starts from an empty directory: the two directories the operator
# is about to be asked to put files in must exist.
mkdir -p .docker/traefik/certs .docker/ca-certificates

if [ "$RESUME" = true ]; then
    pull_images "./install.sh --resume" || { print_remaining; exit 1; }
elif [ "$DEPLOY_TYPE" = "2" ]; then
    pull_images "./install.sh" || { echo "  Nothing has been written. Run the installer again once this is fixed."; exit 1; }
else
    pull_images "./install.sh" frontend backend redis traefik-le || { echo "  Nothing has been written. Run the installer again once this is fixed."; exit 1; }
fi

# =============================================================================
# Step 4: Interactive configuration
# =============================================================================

echo ""
echo -e "${BOLD}Configuration${NC}"
echo "───────────────────────────────────────"
echo ""

# --- GitLab API, for the checks made while the operator is still at the prompt --------------

# Sets GITLAB_CA_ARGS for curl: nothing when this host's trust store verifies
# GitLab, --cacert with the custom CA files when only they do. Returns 1 when
# GitLab answers neither way.
GITLAB_CA_ARGS=()
gitlab_ca_args() {
    GITLAB_CA_ARGS=()
    if curl -s -o /dev/null --connect-timeout 10 --max-time 15 "$GITLAB_URL" 2>/dev/null; then
        return 0
    fi
    local f files=()
    for f in .docker/ca-certificates/*.pem .docker/ca-certificates/*.crt; do
        if [ -f "$f" ]; then
            files+=("$f")
        fi
    done
    if [ "${#files[@]}" -eq 0 ]; then
        return 1
    fi
    if [ -z "$INSTALL_TMP" ]; then
        INSTALL_TMP="$(mktemp -d)"
    fi
    cat "${files[@]}" > "$INSTALL_TMP/custom-ca.pem"
    if curl -s -o /dev/null --connect-timeout 10 --max-time 15 --cacert "$INSTALL_TMP/custom-ca.pem" "$GITLAB_URL" 2>/dev/null; then
        GITLAB_CA_ARGS=(--cacert "$INSTALL_TMP/custom-ca.pem")
        return 0
    fi
    return 1
}

# Is there a GitLab at GITLAB_URL? The question plumber-bootstrap asks before it
# writes, asked here while the answer can still be corrected: /api/v4/version
# without credentials answers HTTP 401 with a JSON object on a GitLab. Sets
# GITLAB_PROBE to ok, untrusted (a TLS certificate neither this host nor the custom
# CA files trust), other, or unchecked (no curl), and GITLAB_PROBE_DETAIL to what
# came back.
GITLAB_PROBE=""
GITLAB_PROBE_DETAIL=""
probe_gitlab_url() {
    local out rc=0 f last status ctype body
    local -a files=()
    GITLAB_PROBE_DETAIL=""
    if ! command -v curl &> /dev/null; then
        GITLAB_PROBE="unchecked"
        return 0
    fi
    if [ -z "$INSTALL_TMP" ]; then
        INSTALL_TMP="$(mktemp -d)"
    fi
    out="$(curl -sS --connect-timeout 10 --max-time 15 -w $'\n%{http_code} %{content_type}' \
        "${GITLAB_URL}/api/v4/version" 2> "$INSTALL_TMP/probe.err")" || rc=$?
    if [ "$rc" -eq 60 ]; then
        for f in .docker/ca-certificates/*.pem .docker/ca-certificates/*.crt; do
            if [ -f "$f" ]; then
                files+=("$f")
            fi
        done
        if [ "${#files[@]}" -gt 0 ]; then
            cat "${files[@]}" > "$INSTALL_TMP/custom-ca.pem"
            rc=0
            out="$(curl -sS --connect-timeout 10 --max-time 15 --cacert "$INSTALL_TMP/custom-ca.pem" \
                -w $'\n%{http_code} %{content_type}' "${GITLAB_URL}/api/v4/version" 2> "$INSTALL_TMP/probe.err")" || rc=$?
        fi
    fi
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 60 ]; then
            GITLAB_PROBE="untrusted"
        else
            GITLAB_PROBE="other"
        fi
        GITLAB_PROBE_DETAIL="no answer: $(grep -m 1 '^curl:' "$INSTALL_TMP/probe.err" 2>/dev/null | sed 's/^curl: //')"
        return 0
    fi
    last="${out##*$'\n'}"
    body="${out%$'\n'*}"
    status="${last%% *}"
    ctype="${last#* }"
    if [ "$ctype" = "$last" ]; then
        ctype=""
    fi
    if [ "$status" = "401" ] && [[ "$body" =~ ^[[:space:]]*\{ ]]; then
        GITLAB_PROBE="ok"
    else
        GITLAB_PROBE="other"
        GITLAB_PROBE_DETAIL="HTTP ${status}, content type ${ctype:-none}"
    fi
}

# ask_gitlab_url [default]: the prompt, and the URL as the rest of the install uses it.
ask_gitlab_url() {
    prompt GITLAB_URL "GitLab instance URL (e.g. https://gitlab.example.com)" "${1:-}"
    GITLAB_URL="${GITLAB_URL%/}"
    if [[ ! "$GITLAB_URL" =~ ^https?:// ]]; then
        GITLAB_URL="https://${GITLAB_URL}"
    fi
}

# confirm_gitlab_url <may defer>: probe, and ask again until a GitLab answers or the
# operator says to go on without it. With "true", a certificate this host does not
# trust is not an error yet: the custom CA question comes later, and the probe is
# run again after it (GITLAB_URL_PENDING).
GITLAB_URL_PENDING=false
confirm_gitlab_url() {
    local may_defer="$1"
    GITLAB_URL_PENDING=false
    while true; do
        probe_gitlab_url
        case "$GITLAB_PROBE" in
            ok)
                echo -e "${GREEN}✓${NC} GitLab answers at ${GITLAB_URL}"
                return 0 ;;
            unchecked)
                echo -e "${YELLOW}!${NC} curl is not installed: ${GITLAB_URL} is not checked now. plumber-bootstrap checks it once Plumber is started."
                return 0 ;;
            untrusted)
                if [ "$may_defer" = true ]; then
                    echo -e "${YELLOW}!${NC} ${GITLAB_URL} presents a certificate this host does not trust."
                    echo "  If your GitLab is signed by a private CA, that is expected: the URL is checked again after the custom CA question."
                    GITLAB_URL_PENDING=true
                    return 0
                fi
                echo -e "${RED}✗${NC} ${GITLAB_URL} presents a certificate that neither this host nor the files in .docker/ca-certificates/ trust." ;;
            *)
                echo -e "${RED}✗${NC} No GitLab answers at ${GITLAB_URL}/api/v4/version (${GITLAB_PROBE_DETAIL})."
                echo "  A GitLab answers HTTP 401 with JSON there. Give the address of GitLab's home page, with its sub-path if it has one." ;;
        esac
        if ! prompt_confirm "Enter the GitLab URL again?" "Y"; then
            echo -e "${YELLOW}!${NC} Continuing with ${GITLAB_URL}, not verified. Do this only when this host cannot reach GitLab but the"
            echo "  Plumber containers can: plumber-bootstrap checks the URL again from the backend, and refuses a wrong one."
            return 0
        fi
        ask_gitlab_url
    done
}

# gitlab_api <path>: GET with the component token. Sets GL_CODE (000 when nothing
# answers) and GL_BODY. The token goes through a file descriptor, never a command line.
GL_CODE=""
GL_BODY=""
gitlab_api() {
    local out
    if out="$(curl -sS --connect-timeout 10 --max-time 30 ${GITLAB_CA_ARGS[@]+"${GITLAB_CA_ARGS[@]}"} \
        -H @<(printf 'PRIVATE-TOKEN: %s' "$PLUMBER_COMPONENT_TOKEN") \
        -w $'\n%{http_code}' "${GITLAB_URL}/api/v4$1" 2>/dev/null)"; then
        GL_CODE="${out##*$'\n'}"
        GL_BODY="${out%$'\n'*}"
    else
        GL_CODE="000"
        GL_BODY=""
    fi
}
# The first occurrence of a key, which in GitLab's answers is the top-level field.
json_num() { awk -v k="\"$1\":" '{ i = index($0, k); if (!i) exit; s = substr($0, i + length(k)); if (match(s, /^[0-9]+/)) print substr(s, 1, RLENGTH); exit }' <<<"$2"; }
json_str() { awk -v k="\"$1\":\"" '{ i = index($0, k); if (!i) exit; s = substr($0, i + length(k)); j = index(s, "\""); print substr(s, 1, j - 1); exit }' <<<"$2"; }

# Is the token accepted, does the group exist, can the token's owner create and
# publish a project in it? The same three questions scripts/component-mirror.sh
# asks, but now, while the answers can still be corrected, instead of after the
# stack is up. Returns 1 only on a definite no; what cannot be checked from this
# host is said and left to the component step.
COMPONENT_GROUP_URL=""
COMPONENT_GROUP_FULL_PATH=""
check_component_access() {
    COMPONENT_GROUP_URL=""
    COMPONENT_GROUP_FULL_PATH=""
    if ! command -v curl &> /dev/null; then
        echo -e "  ${YELLOW}!${NC} curl is not installed: the group and the token are not checked now. The component step needs curl."
        return 0
    fi
    if ! gitlab_ca_args; then
        echo -e "  ${YELLOW}!${NC} ${GITLAB_URL} does not answer from this host: the group and the token are not checked now."
        echo "    The component step runs from this host and needs to reach it."
        return 0
    fi
    gitlab_api /user
    if [ "$GL_CODE" != "200" ]; then
        if [ "$GL_CODE" = "401" ] || [ "$GL_CODE" = "403" ]; then
            echo -e "  ${RED}✗${NC} ${GITLAB_URL} does not accept this token (HTTP ${GL_CODE}). It needs the 'api' scope and must not be expired."
        else
            echo -e "  ${RED}✗${NC} ${GITLAB_URL} did not answer the token check as GitLab does (HTTP ${GL_CODE}). Check the GitLab URL before the token."
        fi
        return 1
    fi
    local user_id username is_admin=false
    user_id="$(json_num id "$GL_BODY")"
    username="$(json_str username "$GL_BODY")"
    if grep -q '"is_admin":true' <<<"$GL_BODY"; then
        is_admin=true
    fi
    echo -e "  ${GREEN}✓${NC} Token accepted (${username})"

    gitlab_api "/groups/$(printf '%s' "$COMPONENT_GROUP" | sed 's|/|%2F|g; s|\.|%2E|g')"
    if [ "$GL_CODE" = "404" ]; then
        echo -e "  ${RED}✗${NC} No group '${COMPONENT_GROUP}' is visible to this token (HTTP 404)."
        echo "    This is the group's full path from the root, for example parent/child: what follows"
        echo "    ${GITLAB_URL}/ in the group's address, not its display name."
        return 1
    elif [ "$GL_CODE" != "200" ]; then
        echo -e "  ${RED}✗${NC} Cannot read the group '${COMPONENT_GROUP}' (HTTP ${GL_CODE})."
        return 1
    fi
    local group_id level
    group_id="$(json_num id "$GL_BODY")"
    COMPONENT_GROUP_URL="$(json_str web_url "$GL_BODY")"
    COMPONENT_GROUP_FULL_PATH="$(json_str full_path "$GL_BODY")"
    echo -e "  ${GREEN}✓${NC} Group ${COMPONENT_GROUP} exists"

    if [ "$is_admin" = false ]; then
        gitlab_api "/groups/${group_id}/members/all/${user_id}"
        level="$(json_num access_level "$GL_BODY")"
        if [ "$GL_CODE" != "200" ] || [ "${level:-0}" -lt 50 ]; then
            echo -e "  ${RED}✗${NC} ${username} is not an Owner of ${COMPONENT_GROUP} (access level ${level:-none})."
            echo "    Creating the project and publishing it to the CI/CD catalog needs an Owner of the group or an instance Admin."
            return 1
        fi
    fi
    echo -e "  ${GREEN}✓${NC} ${username} can create ${COMPONENT_GROUP}/plumber and publish it"
    return 0
}

# CI/CD component copy (optional): a project in the customer's GitLab that mirrors
# gitlab.com/getplumber/plumber and publishes its latest version to the CI/CD catalog.
# The token is used by scripts/component-update.sh for this run only, never stored.
# Asked after the custom CA question, so its checks can trust a private CA.
ask_component() {
    local default_answer="N" default_group="${ROOT_GROUP:-}" saved=""
    COMPONENT_REQUESTED=false
    COMPONENT_GROUP=""
    if [ "$RESUME" = true ]; then
        saved="$(env_get PLUMBER_COMPONENT_PROJECT)"
        if [ -n "$saved" ]; then
            default_answer="Y"
            default_group="${saved%/*}"
        fi
    fi
    echo ""
    echo "───────────────────────────────────────"
    echo -e "${BOLD}Plumber CI/CD component${NC} ${DIM}(optional)${NC}"
    echo ""
    echo -e "${DIM}Pipelines include the Plumber component from gitlab.com/getplumber/plumber. If your GitLab${NC}"
    echo -e "${DIM}cannot reach gitlab.com, or you prefer a local copy, the installer can copy it into a project${NC}"
    echo -e "${DIM}of your instance and publish it to your CI/CD catalog. This needs:${NC}"
    echo -e "${DIM}  - a token with the 'api' scope from an Owner of the target group (or an instance Admin),${NC}"
    echo -e "${DIM}    used for this run only${NC}"
    echo -e "${DIM}  - a runner available to the new project, able to pull registry.gitlab.com/gitlab-org/release-cli${NC}"
    echo -e "${DIM}  - this host able to reach gitlab.com: the copy is cloned from there, then pushed to your GitLab${NC}"
    if [ -n "$saved" ]; then
        echo -e "${DIM}A previous run asked for it (${saved}). Answer n if it is already published.${NC}"
    fi
    if ! prompt_confirm "Copy the Plumber component into your GitLab and publish it?" "$default_answer"; then
        return 0
    fi
    COMPONENT_REQUESTED=true
    while true; do
        echo -e "${DIM}The group's full path from the root, for example parent/child.${NC}"
        prompt COMPONENT_GROUP "Group that receives the 'plumber' project (full path)" "$default_group"
        COMPONENT_GROUP="${COMPONENT_GROUP#/}"
        COMPONENT_GROUP="${COMPONENT_GROUP%/}"
        prompt_secret PLUMBER_COMPONENT_TOKEN "GitLab token (Owner of ${COMPONENT_GROUP}, api scope)"
        if check_component_access; then
            if [ -z "$COMPONENT_GROUP_FULL_PATH" ]; then
                break
            fi
            # The path exists, which does not make it the group that was meant: the last
            # segment of a nested path, typed alone, is a different, top-level group.
            echo "  The 'plumber' project will be created in this group, as GitLab names it:"
            echo -e "      ${BOLD}${COMPONENT_GROUP_URL:-${GITLAB_URL}/${COMPONENT_GROUP_FULL_PATH}}${NC}   (full path: ${COMPONENT_GROUP_FULL_PATH})"
            if prompt_confirm "Is this the group you mean?" "N"; then
                break
            fi
        fi
        if ! prompt_confirm "Enter the group and the token again?" "Y"; then
            COMPONENT_REQUESTED=false
            unset PLUMBER_COMPONENT_TOKEN
            echo "  The component copy is left out of this install. To do it later:"
            print_component_command
            return 0
        fi
    done
    export PLUMBER_COMPONENT_TOKEN

    # The copy is cloned from gitlab.com by THIS host. Say so now if it cannot.
    local source="${PLUMBER_COMPONENT_SOURCE:-https://gitlab.com/getplumber/plumber.git}"
    local -a limit=()
    if command -v timeout &> /dev/null; then
        limit=(timeout 20)
    fi
    if GIT_TERMINAL_PROMPT=0 ${limit[@]+"${limit[@]}"} git ls-remote --heads "$source" > /dev/null 2>&1 < /dev/null; then
        echo -e "  ${GREEN}✓${NC} This host can clone ${source}"
    else
        echo -e "  ${RED}✗${NC} This host cannot reach ${source}."
        echo "    The component copy is cloned from there by this host, then pushed to your GitLab. Open gitlab.com"
        echo "    (HTTPS) for this host, or set PLUMBER_COMPONENT_SOURCE to a git URL of a copy it can reach."
        if ! prompt_confirm "Keep the component step anyway (it fails until this host can reach it)?" "N"; then
            COMPONENT_REQUESTED=false
            unset PLUMBER_COMPONENT_TOKEN
            echo "  The component copy is left out of this install. To do it later:"
            print_component_command
        fi
    fi
}

# --- TLS files and custom CA: wait for the files, check them before anything starts --------

# Sets TLS_FILES_STATE: ok, missing (skipped before the files were there: Traefik
# serves its own self-signed certificate until they are) or invalid (the files are
# there and wrong: Plumber is not started by this run).
wait_for_tls_files() {
    local reply
    mkdir -p .docker/traefik/certs
    echo ""
    echo "Place your certificate files (PEM) at:"
    echo "  $(pwd)/.docker/traefik/certs/plumber_fullchain.pem   the server certificate first, then its chain"
    echo "  $(pwd)/.docker/traefik/certs/plumber_privkey.pem     its private key, without a passphrase"
    while true; do
        echo -ne "${BOLD}Press Enter when both files are in place${NC} ${DIM}(or type 'skip' to continue without them)${NC}: "
        read -r reply < /dev/tty
        if [ "$reply" = "skip" ]; then
            if [ ! -f .docker/traefik/certs/plumber_fullchain.pem ] || [ ! -f .docker/traefik/certs/plumber_privkey.pem ]; then
                TLS_FILES_STATE="missing"
                echo -e "  ${YELLOW}!${NC} Continuing without the certificate files. Until both are in place Plumber answers with"
                echo "    Traefik's own self-signed certificate. Then check and load them with:"
                echo "      ./scripts/preflight.sh --tls ${DOMAIN_NAME} && docker compose restart traefik-custom-certs"
                return 0
            fi
            if bash scripts/preflight.sh --tls "$DOMAIN_NAME" > /dev/null 2>&1; then
                TLS_FILES_STATE="ok"
            else
                TLS_FILES_STATE="invalid"
                echo -e "  ${YELLOW}!${NC} Continuing, but the certificate files do not pass their checks: this run will write the"
                echo "    configuration and will NOT start Plumber."
            fi
            return 0
        fi
        if bash scripts/preflight.sh --tls "$DOMAIN_NAME"; then
            TLS_FILES_STATE="ok"
            return 0
        fi
        echo "  Fix the files, then press Enter to check again."
    done
}

wait_for_ca_files() {
    local reply f count bad
    mkdir -p .docker/ca-certificates
    echo ""
    echo "  Add your root CA certificate file (PEM, named .pem or .crt) to:"
    echo ""
    echo -e "     ${BOLD}$(pwd)/.docker/ca-certificates/${NC}"
    echo ""
    while true; do
        echo -ne "${BOLD}Press Enter when the file is in place${NC} ${DIM}(or type 'skip' to add it later)${NC}: "
        read -r reply < /dev/tty
        if [ "$reply" = "skip" ]; then
            echo -e "  ${YELLOW}!${NC} Continuing without a CA certificate: Plumber will not trust a GitLab signed by your private CA."
            break
        fi
        count=0
        bad=false
        for f in .docker/ca-certificates/*.pem .docker/ca-certificates/*.crt; do
            [ -f "$f" ] || continue
            count=$((count + 1))
            if ! openssl x509 -in "$f" -noout 2>/dev/null; then
                echo -e "  ${RED}✗${NC} ${f} is not a PEM certificate (it must start with -----BEGIN CERTIFICATE-----)"
                bad=true
            fi
        done
        if [ "$count" -eq 0 ]; then
            echo -e "  ${RED}✗${NC} No .pem or .crt file in $(pwd)/.docker/ca-certificates/"
        elif [ "$bad" = false ]; then
            echo -e "  ${GREEN}✓${NC} Found ${count} CA certificate(s)"
            break
        fi
    done
    echo -e "${DIM}  If you add or change a CA certificate later, run ./scripts/ca-bundle.sh again, then restart the apps${NC}"
    echo -e "${DIM}  (docker compose up -d --force-recreate backend frontend): Plumber only trusts what that script bundled.${NC}"
}

# --- What is saved (resume) or asked (fresh install) ----------------------------------------

if [ "$RESUME" = true ]; then
    GITLAB_URL="$(env_get GITLAB_URL)"
    echo "Kept from .env:"
    if [ "$DEPLOY_TYPE" = "1" ]; then
        DOMAIN_NAME="$(env_get DOMAIN_NAME)"
        COMPOSE_PROFILES="$(env_get COMPOSE_PROFILES)"
        echo "  Plumber domain:  ${DOMAIN_NAME}"
        echo "  Profiles:        ${COMPOSE_PROFILES}"
    fi
    echo "  GitLab:          ${GITLAB_URL}"
    echo "  Secrets:         unchanged"
    echo ""
    # The one saved answer that is asked again: a wrong GitLab URL is what bootstrap
    # refuses, and a resume that reused it without a word would refuse it for ever.
    echo -e "${DIM}Press Enter to keep the saved GitLab URL, or type the right one: it replaces GITLAB_URL in .env.${NC}"
    ask_gitlab_url "$GITLAB_URL"
    confirm_gitlab_url false
    echo ""
    echo -e "${DIM}The OAuth application, the connection scope and the tokens are never stored: they are asked again.${NC}"
    echo ""
else
    # Domain name (production only)
    if [ "$DEPLOY_TYPE" = "1" ]; then
        # The answer becomes the Host() rule of both routers and the name the certificate must
        # cover. Typed as a URL (https://..., a port, a trailing slash) it was accepted, and
        # the proxy then answered 404 to every request with nothing on screen to say why.
        while true; do
            prompt DOMAIN_NAME "Plumber domain name (e.g. plumber.example.com)"
            if valid_host_name "$DOMAIN_NAME"; then
                break
            fi
            echo -e "  ${RED}✗${NC} '${DOMAIN_NAME}' is not a host name. Type the name alone, without https://, a port or a path (e.g. plumber.example.com)."
        done

        # Check DNS resolution
        DNS_OK=false
        if command -v dig &> /dev/null; then
            if dig +short "$DOMAIN_NAME" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
                DNS_OK=true
            fi
        elif command -v nslookup &> /dev/null; then
            if nslookup "$DOMAIN_NAME" &> /dev/null; then
                DNS_OK=true
            fi
        fi

        if [ "$DNS_OK" = true ]; then
            echo -e "${GREEN}✓${NC} DNS resolves for ${DOMAIN_NAME}"
        else
            echo -e "${RED}!${NC} DNS does not resolve for ${DOMAIN_NAME}"
            echo -e "${DIM}  Create a DNS A record pointing ${DOMAIN_NAME} to your server's public IP.${NC}"
            echo -e "${DIM}  You can continue the setup and configure DNS before starting Plumber.${NC}"
        fi
        echo ""
    fi

    # GitLab URL. Only a production install has a custom CA question further down,
    # so only there can an untrusted certificate wait for it.
    ask_gitlab_url
    if [ "$DEPLOY_TYPE" = "1" ]; then
        confirm_gitlab_url true
    else
        confirm_gitlab_url false
    fi
fi

if [ "$DEPLOY_TYPE" = "1" ]; then
    PLUMBER_URL="https://${DOMAIN_NAME}"
else
    PLUMBER_URL="http://localhost:3000"
fi
REDIRECT_URI="${PLUMBER_URL}/api/v1/auth/callback"

# A resumed install may already have its GitLab connection: bootstrap refuses an
# instance that is configured, so do not ask for an application it cannot use.
PLUMBER_SCOPE=""
ROOT_GROUP=""
GITLAB_GROUP_TOKEN=""
GITLAB_OAUTH2_CLIENT_ID=""
GITLAB_OAUTH2_CLIENT_SECRET=""
if [ "$RESUME" = true ]; then
    echo -e "${DIM}Answer n only if a previous run printed \"GitLab connection configured\".${NC}"
    if ! prompt_confirm "Configure the GitLab connection (OAuth application) in this run?" "Y"; then
        CONFIGURE_CONNECTION=false
    fi
fi

if [ "$CONFIGURE_CONNECTION" = true ]; then
    # Connection scope
    echo ""
    prompt_choice SCOPE_CHOICE "Connection scope:" \
        "Whole GitLab instance (OAuth application created by an instance Admin)" \
        "One root group (OAuth application created in that group)"
    if [ "$SCOPE_CHOICE" = "2" ]; then
        PLUMBER_SCOPE="group"
        echo -e "${DIM}Use the exact group path as GitLab shows it (the 'full_path', e.g. my-company).${NC}"
        prompt ROOT_GROUP "Root group path"
        ROOT_GROUP="${ROOT_GROUP#/}"
        ROOT_GROUP="${ROOT_GROUP%/}"
        # A group connection cannot be set up without a token, and plumber-bootstrap
        # refuses one: a group stored unresolved leaves nobody able to reach the
        # Admin-gated settings that would set a token, a permanent deadlock. So it is
        # asked for here, and becomes the access token Plumber syncs with. It is
        # never written to .env: bootstrap seals it in the database.
        echo -e "${DIM}A GitLab access token (scope api) whose owner is Maintainer or above on ${ROOT_GROUP}.${NC}"
        prompt_secret GITLAB_GROUP_TOKEN "GitLab access token"
    else
        PLUMBER_SCOPE="instance"
    fi

    # GitLab OIDC
    echo ""
    echo "───────────────────────────────────────"
    echo -e "${BOLD}GitLab OIDC Application${NC}"
    echo ""

    if [ "$PLUMBER_SCOPE" = "group" ]; then
        GITLAB_APP_URL="${GITLAB_URL}/groups/${ROOT_GROUP}/-/settings/applications"
    else
        GITLAB_APP_URL="${GITLAB_URL}/admin/applications"
    fi

    echo "  1. Open this link to create a new application:"
    echo ""
    echo -e "     ${BOLD}${GITLAB_APP_URL}${NC}"
    echo ""
    echo "  2. Fill in the following:"
    echo -e "     - Name:         ${BOLD}Plumber${NC}"
    echo -e "     - Redirect URI: ${BOLD}${REDIRECT_URI}${NC}"
    echo -e "     - Confidential: ${BOLD}yes${NC} (keep the box checked)"
    echo -e "     - Scopes:       ${BOLD}api${NC}"
    echo ""
    echo "  3. Click Save and copy the credentials below"
    echo ""

    prompt GITLAB_OAUTH2_CLIENT_ID "Application ID"
    prompt_secret GITLAB_OAUTH2_CLIENT_SECRET "Secret"
fi

# The GitLab access token is not part of the install: an Admin sets it in Settings.

# Certificate method & Database (production only)

if [ "$RESUME" = true ]; then
    # The method is saved; the files may be what stopped the previous run.
    if [ "$DEPLOY_TYPE" = "1" ] && [[ "${COMPOSE_PROFILES}" == *custom-certs* ]]; then
        if ! bash scripts/preflight.sh --tls "$DOMAIN_NAME" > /dev/null 2>&1; then
            wait_for_tls_files
        fi
    fi
elif [ "$DEPLOY_TYPE" = "1" ]; then
    echo ""
    echo "───────────────────────────────────────"
    prompt_choice CERT_CHOICE "TLS certificate method:" \
        "Let's Encrypt (automatic, server must be reachable from internet)" \
        "Custom certificates (provide your own .pem files)"

    if [ "$CERT_CHOICE" = "1" ]; then
        CERT_PROFILE="letsencrypt"
        CERT_RESOLVER="le"
    else
        CERT_PROFILE="custom-certs"
        CERT_RESOLVER=""
        wait_for_tls_files
    fi

    # Custom CA
    USE_CUSTOM_CA=false
    echo ""
    echo -e "${BOLD}Custom Certificate Authority${NC}"
    echo ""
    echo -e "${DIM}If your GitLab instance or your Plumber certificates are signed by${NC}"
    echo -e "${DIM}a custom Certificate Authority (private CA), Plumber needs the root${NC}"
    echo -e "${DIM}CA certificate to trust those connections.${NC}"
    echo ""

    if prompt_confirm "Are you using a custom CA?" "N"; then
        USE_CUSTOM_CA=true
        wait_for_ca_files
    fi
    # The GitLab URL whose certificate this host did not trust: again, now that the
    # custom CA files are (or are not) there.
    if [ "$GITLAB_URL_PENDING" = true ]; then
        confirm_gitlab_url false
    fi

    # Database
    echo ""
    echo "───────────────────────────────────────"
    prompt_choice DB_CHOICE "Database:" \
        "Internal (managed PostgreSQL container)" \
        "External (connect to your own PostgreSQL)"

    if [ "$DB_CHOICE" = "1" ]; then
        DB_PROFILE=",internal-db"
        # The one image step 3b could not know about.
        pull_images "./install.sh" postgres || { echo "  Nothing has been written. Run the installer again once this is fixed."; exit 1; }
    else
        DB_PROFILE=""
        echo ""
        prompt PLUMBER_DB_HOST "Database host"
        prompt_optional PLUMBER_DB_PORT "Database port" "5432"
        prompt PLUMBER_DB_USER "Database user"
        prompt_optional PLUMBER_DB_NAME "Database name" "plumber"
        prompt_secret PLUMBER_DB_PASSWORD_EXT "Database password"
        echo ""
        echo -e "${DIM}SSL mode options: disable, require, verify-ca, verify-full${NC}"
        prompt_optional PLUMBER_DB_SSLMODE "SSL mode" "disable"

        prompt_optional PLUMBER_DB_TIMEZONE "Timezone" "UTC"

    fi

    COMPOSE_PROFILES="${CERT_PROFILE}${DB_PROFILE}"
fi

ask_component

# Steps 5 to 7 belong to a fresh install: a resumed one keeps its .env, and above
# all its secrets, exactly as they are.
if [ "$RESUME" = false ]; then
    # =============================================================================
    # Step 5: Generate secrets
    # =============================================================================

    echo ""
    echo "───────────────────────────────────────"
    echo "Generating secrets..."

    PLUMBER_TOKEN_ENCRYPTION_KEY=$(openssl rand -hex 32)
    if [ -z "${PLUMBER_DB_PASSWORD_EXT:-}" ]; then
        PLUMBER_DB_PASSWORD=$(openssl rand -hex 16)
    else
        PLUMBER_DB_PASSWORD="${PLUMBER_DB_PASSWORD_EXT}"
    fi
    PLUMBER_REDIS_PASSWORD=$(openssl rand -hex 16)

    echo -e "${GREEN}✓${NC} Secrets generated"
    echo -e "${DIM}  PLUMBER_TOKEN_ENCRYPTION_KEY seals every stored GitLab secret. Back up .env: the key cannot be rotated.${NC}"

    # =============================================================================
    # Step 6: Read the pinned image version (compose.yml)
    # =============================================================================

    # Both app images are pinned to one release tag in the compose files; a release
    # moves them together and `scripts/update.sh` only has to pull the repository.
    PINNED_VERSION=$(sed -n 's|^ *image: docker.io/getplumber/platform-backend:\(v[0-9][0-9.]*\)$|\1|p' compose.yml | head -n 1)
    if [ -z "${PINNED_VERSION}" ]; then
        echo -e "${RED}Error:${NC} compose.yml does not pin the platform-backend image to a release tag."
        exit 1
    fi
    echo -e "${GREEN}✓${NC} Platform version: ${PINNED_VERSION}"

    # =============================================================================
    # Step 7: Write .env
    # =============================================================================

    write_common_env() {
        echo ""
        echo "# GitLab"
        env_line GITLAB_URL "$GITLAB_URL"
        echo ""
        echo "# Secrets (PLUMBER_TOKEN_ENCRYPTION_KEY cannot be rotated: back this file up)"
        env_line PLUMBER_TOKEN_ENCRYPTION_KEY "$PLUMBER_TOKEN_ENCRYPTION_KEY"
        env_line PLUMBER_DB_PASSWORD "$PLUMBER_DB_PASSWORD"
        env_line PLUMBER_REDIS_PASSWORD "$PLUMBER_REDIS_PASSWORD"
        if [ -n "$COMPOSE_FILES" ]; then
            echo ""
            echo "# Compose files, in order (Compose reads this variable itself): this deployment's"
            echo "# compose file, then your override files"
            env_line COMPOSE_FILE "$COMPOSE_FILES"
        fi
        if [ "$COMPONENT_REQUESTED" = true ]; then
            echo ""
            echo "# Local copy of the Plumber CI/CD component (refresh it with ./scripts/update.sh --component)"
            env_line PLUMBER_COMPONENT_PROJECT "${COMPONENT_GROUP}/plumber"
        fi
    }

    if [ "$DEPLOY_TYPE" = "2" ]; then
        {
            cat <<'HEADER'
###############################################################################
# Plumber local configuration file                                            #
# Documentation: https://getplumber.io/docs/installation/local-docker-compose #
###############################################################################
HEADER
            write_common_env
        } > .env
    else
        {
            cat <<'HEADER'
##########################################################################
# Plumber configuration file                                             #
# Documentation: https://getplumber.io/docs/installation/docker-compose/ #
##########################################################################
HEADER
            echo ""
            echo "# Main configuration"
            env_line DOMAIN_NAME "$DOMAIN_NAME"
            write_common_env
            echo ""
            echo "# Deployment profile"
            env_line COMPOSE_PROFILES "$COMPOSE_PROFILES"
            env_line CERT_RESOLVER "$CERT_RESOLVER"
            if [ "${DB_CHOICE:-}" = "2" ]; then
                echo ""
                echo "# External database configuration"
                env_line PLUMBER_DB_HOST "$PLUMBER_DB_HOST"
                env_line PLUMBER_DB_PORT "$PLUMBER_DB_PORT"
                env_line PLUMBER_DB_USER "$PLUMBER_DB_USER"
                env_line PLUMBER_DB_NAME "$PLUMBER_DB_NAME"
                env_line PLUMBER_DB_SSLMODE "$PLUMBER_DB_SSLMODE"
                env_line PLUMBER_DB_TIMEZONE "$PLUMBER_DB_TIMEZONE"
            fi
        } > .env
    fi

    ENV_WRITTEN=true
    echo -e "${GREEN}✓${NC} Configuration written to .env"
else
    # Only what this run was just told and .env does not say yet. The component
    # project is not among them: it is saved by run_component_step, once the run
    # goes past the last question, so a run abandoned there leaves no new default.
    if [ "$(env_get GITLAB_URL)" != "$GITLAB_URL" ]; then
        env_set GITLAB_URL "$GITLAB_URL"
        echo ""
        echo -e "${GREEN}✓${NC} GITLAB_URL corrected in .env: ${GITLAB_URL}"
    fi
    if [ -n "$COMPOSE_FILES" ] && [ "$(env_get COMPOSE_FILE)" != "$COMPOSE_FILES" ]; then
        env_set COMPOSE_FILE "$COMPOSE_FILES"
    fi
    echo ""
    echo -e "${GREEN}✓${NC} Configuration kept from .env"
fi

# A resumed install rebuilds the bundle whatever was answered before: a CA file
# added since the first run is the usual reason it is being resumed.
if [ "${USE_CUSTOM_CA:-false}" = true ] || [ "$RESUME" = true ]; then
    bash scripts/ca-bundle.sh
fi

# =============================================================================
# Step 8: Run post-config checks
# =============================================================================

echo ""
echo "Running post-config validation..."
if [ "$DEPLOY_TYPE" = "2" ]; then
    bash scripts/preflight.sh --post --local || true
else
    bash scripts/preflight.sh --post || true
fi

# =============================================================================
# Step 9: Launch
# =============================================================================

echo ""
echo "───────────────────────────────────────"
echo ""

# COMPOSE_CMD, MAIN_COMPOSE_FILE and PROJECT_NAME were fixed at step 1a, before the
# guards that depend on them.

# Asked from inside the stack, through a container that is always there and has
# wget (the frontend; the backend image is distroless, no shell, no curl). It
# needs no extra image and nothing on the host: the previous probe ran a third
# image from Docker Hub with its output discarded, so a host that could not pull
# it was told a ready backend "did not become ready".
backend_ready() {
    # shellcheck disable=SC2086
    $COMPOSE_CMD exec -T frontend wget -q -T 3 -O /dev/null http://backend:8080/readyz > /dev/null 2>&1 < /dev/null
}

run_bootstrap() {
    echo ""
    echo "Waiting for the backend (first boot runs the database migrations)..."
    local READY=false
    for _ in $(seq 1 60); do
        if backend_ready; then
            READY=true
            break
        fi
        sleep "${PLUMBER_INSTALL_PROBE_INTERVAL:-3}"
    done
    if [ "$READY" != true ]; then
        # shellcheck disable=SC2086
        if $COMPOSE_CMD logs --no-color --tail 200 backend 2>/dev/null < /dev/null | grep -q "control-plane backend listening"; then
            # The probe itself is what failed (the frontend container is not up, for
            # example): the backend says it serves, so do not give up on its behalf.
            echo -e "${YELLOW}!${NC} The readiness probe got no answer in 3 minutes, but the backend logged that it is listening."
            echo "  Configuring the GitLab connection anyway. Check the other containers: ${COMPOSE_CMD} ps"
        else
            echo -e "${RED}!${NC} The backend did not become ready in 3 minutes. Its last log lines:"
            echo ""
            # shellcheck disable=SC2086
            $COMPOSE_CMD logs --no-color --tail 20 backend 2>&1 < /dev/null | sed 's/^/    /' || true
            echo ""
            echo "  All of them: ${COMPOSE_CMD} logs backend      Container states: ${COMPOSE_CMD} ps -a"
            print_bootstrap_hint
            return 1
        fi
    else
        echo -e "${GREEN}✓${NC} Backend ready"
    fi

    echo "Configuring the GitLab connection..."
    export PLUMBER_BOOTSTRAP_CLIENT_SECRET="$GITLAB_OAUTH2_CLIENT_SECRET"
    local -a EXEC_ENV=(-e PLUMBER_BOOTSTRAP_CLIENT_SECRET)
    local -a ARGS=(-base-url "$GITLAB_URL" -client-id "$GITLAB_OAUTH2_CLIENT_ID" -scope "$PLUMBER_SCOPE")
    if [ "$PLUMBER_SCOPE" = "group" ]; then
        ARGS+=(-root-group "$ROOT_GROUP")
        # Name-only -e, like the secret: forwarded from the environment, never
        # on a command line, so it stays out of history and the process list.
        export PLUMBER_BOOTSTRAP_TOKEN="$GITLAB_GROUP_TOKEN"
        EXEC_ENV+=(-e PLUMBER_BOOTSTRAP_TOKEN)
    fi
    # stdout and stderr are left alone on purpose: when plumber-bootstrap refuses (no
    # GitLab answers at the URL, the instance is already configured, the schema is not
    # there yet), its own message is the explanation. -skip-url-check is never passed
    # here: it is the operator's decision, named in the hint below.
    local BOOT_RC=0
    # shellcheck disable=SC2086
    $COMPOSE_CMD exec -T "${EXEC_ENV[@]}" backend plumber-bootstrap "${ARGS[@]}" < /dev/null || BOOT_RC=$?
    if [ "$BOOT_RC" -eq 0 ]; then
        echo -e "${GREEN}✓${NC} GitLab connection configured"
        BOOTSTRAP_DONE=true
        unset PLUMBER_BOOTSTRAP_CLIENT_SECRET PLUMBER_BOOTSTRAP_TOKEN
    else
        echo -e "${RED}!${NC} Bootstrap failed (exit code ${BOOT_RC}): plumber-bootstrap's own message is just above."
        echo "  If the GitLab URL is what it refuses: ./install.sh --resume asks for it again and corrects .env."
        unset PLUMBER_BOOTSTRAP_CLIENT_SECRET PLUMBER_BOOTSTRAP_TOKEN
        print_bootstrap_hint
        return 1
    fi
}

# The component copy runs last so a slow or failing publish never leaves the platform
# half-installed. Its verdict is the installer's: not published means a non-zero exit.
INSTALL_EXIT=0
BOOTSTRAP_FAILED=false
COMPONENT_FAILED=false
run_component_step() {
    [ "$COMPONENT_REQUESTED" = true ] || return 0
    if [ "$RESUME" = true ] && [ "$(env_get PLUMBER_COMPONENT_PROJECT)" != "${COMPONENT_GROUP}/plumber" ]; then
        env_set PLUMBER_COMPONENT_PROJECT "${COMPONENT_GROUP}/plumber"
    fi
    echo ""
    if GITLAB_URL="$GITLAB_URL" PLUMBER_COMPONENT_PROJECT="${COMPONENT_GROUP}/plumber" bash scripts/component-update.sh < /dev/null; then
        COMPONENT_DONE=true
        return 0
    fi
    INSTALL_EXIT=1
    COMPONENT_FAILED=true
    echo ""
    echo "  To publish it later, run from this directory:"
    print_component_command
    return 1
}

START=false
if [ "$TLS_FILES_STATE" = "invalid" ]; then
    echo -e "${RED}!${NC} Plumber is not started: the TLS certificate files did not pass their checks (see above)."
    echo "  Fix them (./scripts/preflight.sh --tls ${DOMAIN_NAME} checks them again), then run ./install.sh --resume"
    INSTALL_EXIT=1
elif prompt_confirm "Start Plumber now?"; then
    START=true
fi

if [ "$START" = true ]; then
    echo ""
    echo "Starting Plumber..."
    # Not left to `set -e`: a failure here used to end the installer on docker's
    # message alone, with the connection and the component never configured and
    # nothing saying so.
    if [ -z "$INSTALL_TMP" ]; then
        INSTALL_TMP="$(mktemp -d)"
    fi
    UP_RC=0
    set +e
    # shellcheck disable=SC2086
    $COMPOSE_CMD up -d < /dev/null 2>&1 | tee "$INSTALL_TMP/up.log"
    UP_RC="${PIPESTATUS[0]}"
    set -e
    if [ "$UP_RC" -ne 0 ]; then
        if [ "$DEPLOY_TYPE" = "2" ]; then
            PUBLISHED_PORTS="3000"
        else
            PUBLISHED_PORTS="80 and 443"
        fi
        echo ""
        echo -e "${RED}✗ Plumber could not be started.${NC} Docker's last error lines:"
        echo ""
        { grep -iE 'error|failed|denied|cannot|unable' "$INSTALL_TMP/up.log" || cat "$INSTALL_TMP/up.log"; } | tail -n 5 | sed 's/^/    /'
        echo ""
        echo "  The two usual causes:"
        echo ""
        echo "  - A port is already in use (\"address already in use\", \"port is already allocated\"):"
        echo "    something else on this host holds a port Plumber publishes (${PUBLISHED_PORTS}). Stop it"
        echo "    ('ss -tlnp' shows what listens), or remap the ports in a Compose override named in COMPOSE_FILE."
        echo ""
        echo "  - An image cannot be pulled (the error names a registry, a manifest or a timeout):"
        print_registry_help "./install.sh --resume"
        print_remaining
        exit 1
    fi
    STACK_STARTED=true
    # Not `|| true`. Without the GitLab connection the instance row stays
    # scope-NULL, every role resolves to none, and NOBODY can sign in: the
    # install is unusable, not imperfect. It used to exit 0 under the green
    # banner, so an operator (or a script) read it as success.
    if [ "$CONFIGURE_CONNECTION" = true ]; then
        run_bootstrap || { BOOTSTRAP_FAILED=true; INSTALL_EXIT=1; }
    fi
    run_component_step || true
    echo ""
    echo -e "${GREEN}╔══════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║      Plumber is starting!            ║${NC}"
    echo -e "${GREEN}╚══════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  Visit: ${BOLD}${PLUMBER_URL}${NC}"
    if [ "$BOOTSTRAP_FAILED" = true ]; then
        echo -e "  ${RED}You cannot sign in yet: the GitLab connection is not configured.${NC}"
    else
        if [ "$PLUMBER_SCOPE" = "group" ]; then
            echo -e "  ${DIM}Sign in with a GitLab account that is at least Maintainer of ${ROOT_GROUP}: it is a Plumber Admin${NC}"
        elif [ "$PLUMBER_SCOPE" = "instance" ]; then
            echo -e "  ${DIM}Sign in with a GitLab instance Admin account: it is a Plumber Admin${NC}"
        else
            echo -e "  ${DIM}Sign in with a GitLab account that is a Plumber Admin${NC}"
        fi
        echo -e "  ${DIM}and finishes the setup in Settings (access token, SMTP, licence).${NC}"
    fi
    if [ "$TLS_FILES_STATE" = "missing" ]; then
        echo -e "  ${YELLOW}The TLS certificate files are not in place yet: browsers will warn until they are (see above).${NC}"
    fi
    echo ""
    echo "  Useful commands:"
    echo "    ${COMPOSE_CMD} ps       # Check service status"
    echo "    ${COMPOSE_CMD} logs -f  # View logs"
    echo "    ./scripts/update.sh     # Update to latest version"
    if [ "$COMPONENT_REQUESTED" = true ]; then
        echo "    ./scripts/update.sh --component  # Also refresh the component copy"
    fi
    echo "    ./scripts/backup.sh 18   # Back up the database and .env"
    echo ""
    if [ "$COMPONENT_FAILED" = true ]; then
        echo -e "${RED}The Plumber component is NOT published yet (see above). Plumber itself is running.${NC}"
        echo ""
    fi
    if [ "$BOOTSTRAP_FAILED" = true ]; then
        echo -e "${RED}The GitLab connection is NOT configured, so no one can sign in yet.${NC}"
        echo -e "${RED}Plumber itself is running. Run the command above to finish, then sign in.${NC}"
        echo ""
    fi
    if [ "$INSTALL_EXIT" -ne 0 ]; then
        echo "  Once the cause is fixed, ./install.sh --resume does what is left (it keeps .env)."
        echo ""
    fi
else
    run_component_step || true
    echo ""
    echo -e "${GREEN}Configuration complete!${NC}"
    echo ""
    echo "  To start Plumber, run:"
    echo -e "    ${BOLD}${COMPOSE_CMD} up -d${NC}"
    echo ""
    echo -e "  Then visit: ${BOLD}${PLUMBER_URL}${NC}"
    if [ "$CONFIGURE_CONNECTION" = true ]; then
        print_bootstrap_hint
    fi
    echo ""
    echo "  Or let the installer start it and configure the GitLab connection: ./install.sh --resume"
    echo ""
    if [ "$COMPONENT_FAILED" = true ]; then
        echo -e "${RED}The Plumber component is NOT published yet (see above).${NC}"
        echo ""
    fi
fi
EXPLAINED=true
unset PLUMBER_COMPONENT_TOKEN
exit "$INSTALL_EXIT"
