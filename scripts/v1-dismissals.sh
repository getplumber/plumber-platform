#!/bin/bash

# Plumber v1 dismissed issues, carried to v2
# In v1 you dismissed issues (accepted risks, false positives). This script finds the same
# issues in v2 and dismisses them there. It works in two steps: "export" reads your v1
# database (read only) into a file, "apply" reads that file and talks to v2.
#
# Usage:
#   ./scripts/v1-dismissals.sh export [--database-url URL | --compose-dir DIR] [--out FILE]
#   ./scripts/v1-dismissals.sh apply  [--in FILE] [--v2 URL] [--apply] [--bin PATH] [--report FILE]
#
# export: runs scripts/v1-export.sql on the v1 database and writes the result to a file
# readable by you only. It needs exactly one source:
#   --database-url URL   The v1 database URL, run with your local psql (or set V1_DATABASE_URL)
#   --compose-dir DIR    A v1 Docker Compose directory: psql runs inside its postgres container
#                        (user and database from V1_DB_USER and V1_DB_NAME, default jobs / jobs)
#   --out FILE           Where to write the export (default: ./v1-config.json)
# Run it while v1 is still running and keep the file. The file holds your v1 configuration
# and, for each dismissed issue, what identifies it, the GitLab username of who dismissed it,
# when, and the reason they typed. It never holds the value of a CI/CD variable.
# On a host you share with other users, use --compose-dir: a database URL, password included,
# shows in the process list while the export runs, whether it comes from the option or from
# V1_DATABASE_URL (psql takes it as an argument).
#
# apply: shows what would be dismissed in v2 and writes a report. Nothing is written to v2
# unless --apply is given. An issue exists in v2 only after its project has run Plumber, so
# run it again later: each run only does what is left to do.
#   --in FILE            The export file (default: ./v1-config.json)
#   --v2 URL             The v2 API (default: https://DOMAIN_NAME/api/v1, DOMAIN_NAME from .env)
#   --apply              Dismiss the matched issues in v2
#   --bin PATH           The v1migrate binary. Default: scripts/v1migrate if you put one there,
#                        else the one published with the installed release, downloaded and
#                        checked against the release's checksum file (releases after v2.18.0)
#   --report FILE        Where to write the report (default: ./dismissals-report.md)
# The v2 session is read from PLUMBER_SESSION, else asked for (never an option): log into
# Plumber as an Org admin and copy the value of the plumber_session cookie.
#
# The database URL and the session are used for this run only, never printed by this script,
# never stored.
# Exit codes: 0 done, 1 failed (the reason is printed), 2 usage,
# 4 some dismissals wait for projects that have not run Plumber yet (run apply again later).

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
EXPORT_SQL="${SCRIPT_DIR}/v1-export.sql"
RELEASES_URL="https://github.com/getplumber/plumber-platform/releases/download"

usage() {
    sed -n '3,41p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

err() { echo -e "${RED}Error:${NC} $*" >&2; }
fail() { err "$@"; exit 1; }
usage_error() { err "$@"; echo "  See: ./scripts/v1-dismissals.sh --help" >&2; exit 2; }

# A prompt needs a terminal; without one a missing value is an error, never a hang.
can_prompt() { ( exec < /dev/tty ) 2>/dev/null; }

# need_value <option> <number of arguments left>: an option that takes a value must have one.
need_value() { [ "$2" -ge 2 ] || usage_error "$1 needs a value."; }

TMP_FILE=""
TMP_DIR=""
cleanup() {
    [ -z "$TMP_FILE" ] || rm -f "$TMP_FILE"
    [ -z "$TMP_DIR" ] || rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------------------
# export
# ---------------------------------------------------------------------------------------

# Checks the export in $1 and prints its counts. Returns 1 with a message when it is not
# a version 2 export.
validate_export() {
    local file="$1" first summary
    [ -s "$file" ] || { err "the export is empty. Is this a Plumber v1 database (2.43.0 or later)?"; return 1; }
    first=$(head -c 4096 "$file" | tr -d '[:space:]' | cut -c 1)
    [ "$first" = "{" ] || { err "the export is not a JSON document."; return 1; }

    if command -v jq >/dev/null 2>&1; then
        jq -e '.export_version >= 2' "$file" >/dev/null 2>&1 \
            || { err "the export is not a valid version 2 document."; return 1; }
        summary=$(jq -r '"\(.dismissed_issues | length) dismissed issue(s), \(.open_issues | length) open issue(s), export version \(.export_version)"' "$file")
        echo "exported: ${summary}"
    elif command -v python3 >/dev/null 2>&1; then
        summary=$(python3 -I -c '
import json, sys
with open(sys.argv[1]) as f:
    doc = json.load(f)
version = doc.get("export_version")
if not isinstance(version, int) or version < 2:
    sys.exit(1)
print("%d dismissed issue(s), %d open issue(s), export version %d"
      % (len(doc.get("dismissed_issues") or []), len(doc.get("open_issues") or []), version))
' "$file" 2>/dev/null) || { err "the export is not a valid version 2 document."; return 1; }
        echo "exported: ${summary}"
    else
        grep -q '"export_version"' "$file" || { err "the export carries no export_version."; return 1; }
        echo "exported (the counts are not shown: neither jq nor python3 is installed)"
    fi
}

run_export() {
    local opt_url="" compose_dir="" out="./v1-config.json" db_url="" answer out_dir

    while [ $# -gt 0 ]; do
        case "$1" in
            --database-url) need_value "$1" $#; opt_url="$2"; shift 2 ;;
            --compose-dir) need_value "$1" $#; compose_dir="$2"; shift 2 ;;
            --out) need_value "$1" $#; out="$2"; shift 2 ;;
            -h|--help) usage ;;
            *) usage_error "unknown option for export: $1" ;;
        esac
    done

    # Environment first, then the option, then the prompt.
    db_url="${V1_DATABASE_URL:-$opt_url}"
    if [ -n "$db_url" ] && [ -n "$compose_dir" ]; then
        usage_error "give one source, not both: --database-url (or V1_DATABASE_URL) or --compose-dir."
    fi
    if [ -z "$db_url" ] && [ -z "$compose_dir" ]; then
        if ! can_prompt; then
            usage_error "no v1 database given and there is no terminal to ask on. Set V1_DATABASE_URL, or pass --database-url or --compose-dir."
        fi
        echo -e "${BOLD}Where is the v1 database?${NC}"
        echo "  1) I have its URL (postgres://user:password@host:5432/database)"
        echo "  2) v1 runs with Docker Compose on this host"
        while :; do
            echo -ne "${BOLD}Choice [1/2]${NC}: "
            read -r answer < /dev/tty
            case "$answer" in
                1)
                    read -rs -p "v1 database URL (hidden, used for this run only): " db_url < /dev/tty
                    echo ""
                    [ -n "$db_url" ] && break
                    echo -e "${RED}  This field is required.${NC}"
                    ;;
                2)
                    echo -ne "${BOLD}v1 Docker Compose directory${NC}: "
                    read -r compose_dir < /dev/tty
                    [ -n "$compose_dir" ] && break
                    echo -e "${RED}  This field is required.${NC}"
                    ;;
                *) echo -e "${RED}  Answer 1 or 2.${NC}" ;;
            esac
        done
    fi

    [ -f "$EXPORT_SQL" ] || fail "${EXPORT_SQL} is missing. This script needs the whole scripts/ directory of the plumber-platform repository."
    [ -n "$out" ] || usage_error "--out needs a value."
    [ ! -d "$out" ] || usage_error "--out is a directory: ${out}"
    out_dir="$(dirname "$out")"
    [ -d "$out_dir" ] || fail "the directory of --out does not exist: ${out_dir}"

    echo ""
    echo -e "${BOLD}Plumber v1 export (read only)${NC}"
    if [ -n "$compose_dir" ]; then
        [ -d "$compose_dir" ] || fail "not a directory: ${compose_dir}"
        command -v docker >/dev/null 2>&1 || fail "docker is not installed on this host. Use --database-url instead."
        echo -e "  Source:  the postgres container of ${compose_dir}"
    else
        command -v psql >/dev/null 2>&1 || fail "psql is not installed on this host. Install the PostgreSQL client, or use --compose-dir on the v1 host."
        echo -e "  Source:  the v1 database URL ${DIM}(not shown)${NC}"
    fi
    echo -e "  File:    ${out}"
    echo ""

    # mktemp creates the file readable by its owner only; it sits next to its destination
    # so the final move is a rename.
    TMP_FILE=$(mktemp "${out_dir}/.v1-config.XXXXXX") || fail "cannot write in ${out_dir}"

    local status=0
    if [ -n "$compose_dir" ]; then
        docker compose --project-directory "$compose_dir" exec -T postgres \
            psql -U "${V1_DB_USER:-jobs}" -d "${V1_DB_NAME:-jobs}" --no-psqlrc -tAq -v ON_ERROR_STOP=1 \
            < "$EXPORT_SQL" > "$TMP_FILE" || status=$?
    else
        psql "$db_url" --no-psqlrc -tAq -v ON_ERROR_STOP=1 -f "$EXPORT_SQL" > "$TMP_FILE" || status=$?
    fi
    unset db_url
    [ "$status" -eq 0 ] || fail "the export failed (see the message above). Nothing was written."

    validate_export "$TMP_FILE" || { echo "  Nothing was written." >&2; exit 1; }

    mv -f "$TMP_FILE" "$out"
    TMP_FILE=""
    echo -e "${GREEN}✓${NC} Wrote ${out} (readable by you only). Keep it: apply reads this file, never v1."
    echo "  Next: ./scripts/v1-dismissals.sh apply --in ${out}"
}

# ---------------------------------------------------------------------------------------
# apply
# ---------------------------------------------------------------------------------------

# Downloads the v1migrate binary published with the installed release, verifies it and
# sets BIN to it.
BIN=""
download_binary() {
    local tag os arch asset base checker
    tag=$(sed -n 's|^ *image: docker.io/getplumber/platform-backend:\(v[0-9][0-9.]*\)$|\1|p' "${REPO_DIR}/compose.yml" 2>/dev/null | head -n 1)
    [ -n "$tag" ] || fail "no v1migrate binary found, and compose.yml does not pin the platform-backend image to a release tag, so there is no release to download it from. Download v1migrate from the release you run and pass --bin PATH."

    case "$(uname -s)" in
        Linux) os=linux ;;
        Darwin) os=darwin ;;
        *) fail "no v1migrate binary is published for $(uname -s). Run this from a Linux or macOS host, or pass --bin PATH." ;;
    esac
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) fail "no v1migrate binary is published for $(uname -m). Pass --bin PATH." ;;
    esac
    asset="v1migrate-${os}-${arch}"
    base="${RELEASES_URL}/${tag}"

    if command -v sha256sum >/dev/null 2>&1; then
        checker="sha256sum"
    elif command -v shasum >/dev/null 2>&1; then
        checker="shasum -a 256"
    else
        fail "neither sha256sum nor shasum is installed, so the download cannot be verified. Pass --bin PATH."
    fi
    command -v curl >/dev/null 2>&1 || fail "curl is not installed. Download ${base}/${asset} yourself and pass --bin PATH."

    TMP_DIR=$(mktemp -d)
    echo -e "  Downloading ${asset} ${tag}..."
    local file
    for file in "$asset" v1migrate-checksums.txt; do
        if ! curl -fsSL -o "${TMP_DIR}/${file}" "${base}/${file}"; then
            err "could not download ${base}/${file}"
            echo "  Download ${asset} from the release page of ${tag} on a host with internet access," >&2
            echo "  copy it here and run this command again with --bin PATH." >&2
            exit 1
        fi
    done
    # Only the line of this binary is checked: the list also names files not downloaded here.
    if ! awk -v f="$asset" '$2 == f || $2 == "*" f' "${TMP_DIR}/v1migrate-checksums.txt" > "${TMP_DIR}/check.txt" || [ ! -s "${TMP_DIR}/check.txt" ]; then
        fail "${base}/v1migrate-checksums.txt does not list ${asset}. Pass --bin PATH."
    fi
    # shellcheck disable=SC2086  # checker is a command and its arguments
    ( cd "$TMP_DIR" && $checker -c check.txt >/dev/null 2>&1 ) \
        || fail "the checksum of ${base}/${asset} does not match. Nothing was run. Download it again, or pass --bin PATH."
    chmod +x "${TMP_DIR}/${asset}"
    BIN="${TMP_DIR}/${asset}"
    echo -e "  ${GREEN}✓${NC} Download complete (matches the release's checksum file)"
}

run_apply() {
    local in_file="./v1-config.json" v2="" do_apply=false opt_bin="" report="" domain

    while [ $# -gt 0 ]; do
        case "$1" in
            --in) need_value "$1" $#; in_file="$2"; shift 2 ;;
            --v2) need_value "$1" $#; v2="$2"; shift 2 ;;
            --apply) do_apply=true; shift ;;
            --bin) need_value "$1" $#; opt_bin="$2"; shift 2 ;;
            --report) need_value "$1" $#; report="$2"; shift 2 ;;
            -h|--help) usage ;;
            *) usage_error "unknown option for apply: $1" ;;
        esac
    done

    if [ -z "$v2" ]; then
        domain=""
        if [ -f "${REPO_DIR}/.env" ]; then
            domain=$(sed -n "s/^DOMAIN_NAME=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}$/\1/p" "${REPO_DIR}/.env" | head -n 1)
        fi
        [ -n "$domain" ] || usage_error "the v2 address is not known: .env has no DOMAIN_NAME. Pass --v2 URL, for example --v2 https://plumber.example.com/api/v1"
        v2="https://${domain}/api/v1"
    fi

    [ -f "$in_file" ] || fail "${in_file} not found. Run ./scripts/v1-dismissals.sh export first (v1 must still be running), or pass --in FILE."

    if [ -n "$opt_bin" ]; then
        [ -f "$opt_bin" ] && [ -x "$opt_bin" ] || fail "--bin is not an executable file: ${opt_bin}"
        BIN="$opt_bin"
    # Never a binary found in the current directory: it would run with your session.
    elif [ -f "${SCRIPT_DIR}/v1migrate" ] && [ -x "${SCRIPT_DIR}/v1migrate" ]; then
        BIN="${SCRIPT_DIR}/v1migrate"
    fi

    echo ""
    echo -e "${BOLD}Plumber v1 dismissed issues${NC}"
    echo -e "  Export:  ${in_file}"
    echo -e "  v2:      ${v2}"
    if [ "$do_apply" = true ]; then
        echo -e "  Mode:    apply ${DIM}(matched issues are dismissed in v2)${NC}"
    else
        echo -e "  Mode:    dry run ${DIM}(nothing is written to v2; add --apply to dismiss)${NC}"
    fi

    if [ -z "${PLUMBER_SESSION:-}" ]; then
        if ! can_prompt; then
            usage_error "PLUMBER_SESSION is not set and there is no terminal to ask on. Export it (never pass it as an argument)."
        fi
        echo "  Log into Plumber as an Org admin and copy the value of the plumber_session cookie."
        read -rs -p "Session (hidden, used for this run only): " PLUMBER_SESSION < /dev/tty
        echo ""
        [ -n "$PLUMBER_SESSION" ] || usage_error "a session is required."
    fi

    [ -n "$BIN" ] || download_binary
    # A bare name would be looked up in PATH: run the file that was resolved.
    [[ "$BIN" == */* ]] || BIN="./${BIN}"
    echo -e "  Binary:  ${BIN}"
    echo ""

    local args=(dismissals --in "$in_file" --v2 "$v2")
    [ -z "$report" ] || args+=(--report "$report")
    [ "$do_apply" = false ] || args+=(--apply)

    # The session travels in the environment of the binary, never on its command line.
    local status=0
    PLUMBER_SESSION="$PLUMBER_SESSION" "$BIN" "${args[@]}" || status=$?
    unset PLUMBER_SESSION
    # Exit code 4 (some dismissals wait for projects that have not run Plumber
    # yet) is passed through as is: the binary has already said so.
    exit "$status"
}

[ $# -gt 0 ] || usage
MODE="$1"
shift
case "$MODE" in
    export) run_export "$@" ;;
    apply) run_apply "$@" ;;
    -h|--help) usage ;;
    *) err "unknown mode: ${MODE}"; usage ;;
esac
