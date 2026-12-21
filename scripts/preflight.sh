#!/bin/bash

# Plumber Pre-flight Checks
# Validates system requirements and configuration before launching Plumber.
#
# Usage:
#   ./scripts/preflight.sh              # Run all checks (pre-config + post-config)
#   ./scripts/preflight.sh --pre        # Run only pre-config checks (no .env needed)
#   ./scripts/preflight.sh --post       # Run only post-config checks (.env required)
#   ./scripts/preflight.sh --pre --local  # Pre-config for local dev (port 3000)
#   ./scripts/preflight.sh --post --local # Post-config for local dev (skip domain/TLS)
#   ./scripts/preflight.sh --tls plumber.example.com  # Only the custom TLS files, for that domain
#
# Options for --pre:
#   --no-ports    Skip the port checks (a resumed install: this stack already holds them)
#   --component   The component copy is wanted: gitlab.com unreachable is an error, not a warning
#
# Exit codes:
#   0 = all checks passed
#   1 = fatal error (must fix before proceeding)
#
# Set PLUMBER_PREFLIGHT_OFFLINE=1 to skip the DNS, GitLab and outbound reachability checks (CI).

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

ERRORS=0
LOCAL_MODE=false
CHECK_PORTS_ENABLED=true
COMPONENT_WANTED=false
TLS_DOMAIN=""

pass() {
    echo -e "  ${GREEN}✓${NC} $1"
}

fail() {
    echo -e "  ${RED}✗${NC} $1"
    ERRORS=$((ERRORS + 1))
}

warn() {
    echo -e "  ${YELLOW}!${NC} $1"
}

# http_code <url>: prints the HTTP status of a GET, 000 when nothing answers, and
# "none" when the host has neither curl nor wget. Any status means the host is
# reachable (the Docker registry answers 401, by design). curl and wget both
# honour HTTPS_PROXY / https_proxy and NO_PROXY on their own.
http_code() {
    if command -v curl &> /dev/null; then
        curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "$1" 2>/dev/null || true
    elif command -v wget &> /dev/null; then
        wget -S -q -O /dev/null -T 10 -t 1 "$1" 2>&1 | awk '$1 ~ /^HTTP\// { c = $2 } END { print (c ? c : "000") }'
    else
        echo "none"
    fi
}

# reachable <url>: 0 reachable, 1 not, 2 cannot tell.
reachable() {
    local code
    code="$(http_code "$1")"
    case "$code" in
        none) return 2 ;;
        000|"") return 1 ;;
        *) return 0 ;;
    esac
}

# Outbound access. Nothing here fails an install that does not need the host:
# the registry is only a warning because the Docker daemon may use a mirror or
# its own proxy (the image pull that follows in install.sh is the real test),
# and the three others are only needed by optional or later steps.
run_outbound_checks() {
    if [ -n "${PLUMBER_PREFLIGHT_OFFLINE:-}" ]; then
        return
    fi
    local rc=0 via=""
    reachable "https://github.com" || rc=$?
    if [ "$rc" = 2 ]; then
        warn "Outbound access not checked (install curl or wget)"
        return
    fi
    if [ -n "${HTTPS_PROXY:-${https_proxy:-}}" ]; then
        via=" through HTTPS_PROXY"
    fi

    # Docker Hub, unless COMPOSE_FILE adds a registry override (scripts/list-images.sh):
    # then the images come from the registry that override names.
    local compose_files="${COMPOSE_FILE:-}"
    if [ -z "$compose_files" ] && [ -f .env ]; then
        compose_files="$(sed -n "s/^COMPOSE_FILE=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}$/\1/p" .env | head -n 1)"
    fi
    if [ -n "$compose_files" ]; then
        pass "Docker Hub not checked: COMPOSE_FILE adds an override (${compose_files})"
    elif reachable "https://registry-1.docker.io/v2/"; then
        pass "Docker Hub is reachable${via} (registry-1.docker.io)"
    else
        warn "Docker Hub is not reachable${via} from this host (https://registry-1.docker.io/v2/)"
        echo "      Fix: open registry-1.docker.io, auth.docker.io and production.cloudflare.docker.com (HTTPS), or pull from your own registry (README, \"Private registry or mirror\"). Ignore this if the Docker daemon has a registry mirror or its own proxy."
    fi

    if [ "$rc" = 0 ]; then
        pass "github.com is reachable${via}"
    else
        warn "github.com is not reachable${via}: ./scripts/update.sh pulls this repository from it"
        echo "      Fix: open github.com (HTTPS), or update this checkout from your own mirror of the repository."
    fi

    if reachable "https://raw.githubusercontent.com"; then
        pass "raw.githubusercontent.com is reachable${via}"
    else
        warn "raw.githubusercontent.com is not reachable${via}: only the one-line curl install and the daily update check use it"
        echo "      Fix: open raw.githubusercontent.com (HTTPS), or set PLUMBER_UPDATE_CHECK_URL='off' in .env to disable the update check."
    fi

    if reachable "https://gitlab.com"; then
        pass "gitlab.com is reachable${via}"
    elif [ "$COMPONENT_WANTED" = true ]; then
        fail "gitlab.com is not reachable${via}: the component copy clones https://gitlab.com/getplumber/plumber.git from this host"
        echo "      Fix: open gitlab.com (HTTPS), or set PLUMBER_COMPONENT_SOURCE to a git URL of a copy this host can reach."
    else
        warn "gitlab.com is not reachable${via}: only the optional component copy needs it (it clones https://gitlab.com/getplumber/plumber.git)"
        echo "      Fix: open gitlab.com (HTTPS) if you want the installer to copy the Plumber component into your GitLab."
    fi
}

# =============================================================================
# Custom TLS files (.docker/traefik/certs): present, readable, a matching pair,
# valid for the domain. Used by --tls (install.sh, before anything is started)
# and by the post-config checks.
# =============================================================================
check_tls_files() { # check_tls_files <domain or empty>
    local domain="$1"
    local cert_dir=".docker/traefik/certs"
    local fullchain="${cert_dir}/plumber_fullchain.pem"
    local privkey="${cert_dir}/plumber_privkey.pem"
    local missing=false f

    for f in "$fullchain" "$privkey"; do
        if [ ! -f "$f" ]; then
            fail "Missing: ${f}"
            missing=true
        fi
    done
    if [ "$missing" = true ]; then
        return
    fi
    pass "Custom certificate files found"

    local cert_ok=true key_ok=true
    if openssl x509 -in "$fullchain" -noout 2>/dev/null; then
        pass "Certificate ${fullchain} is a valid PEM"
    else
        fail "Certificate ${fullchain} is not a PEM certificate (it must start with -----BEGIN CERTIFICATE-----; convert a .der or .p12 with openssl first)"
        cert_ok=false
    fi
    # -passin with an empty password: an encrypted key fails here instead of prompting.
    if openssl pkey -in "$privkey" -noout -passin pass: 2>/dev/null; then
        pass "Private key ${privkey} is valid"
    else
        fail "Private key ${privkey} is not a readable PEM private key (Traefik needs it unencrypted: remove a passphrase with 'openssl pkey -in <key> -out plumber_privkey.pem')"
        key_ok=false
    fi
    if [ "$cert_ok" = false ] || [ "$key_ok" = false ]; then
        return
    fi

    # Same public key on both sides, whatever the algorithm (RSA, EC, Ed25519).
    local cert_pub key_pub
    cert_pub="$(openssl x509 -in "$fullchain" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null)"
    key_pub="$(openssl pkey -in "$privkey" -passin pass: -pubout -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null)"
    if [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ]; then
        pass "The private key matches the certificate"
    else
        fail "The private key does not match the certificate: ${privkey} is not the key ${fullchain} was issued for (the first certificate in the file must be the server certificate, then its chain)"
    fi

    if openssl x509 -in "$fullchain" -noout -checkend 0 > /dev/null 2>&1; then
        pass "The certificate has not expired"
    else
        fail "The certificate has expired ($(openssl x509 -in "$fullchain" -noout -enddate 2>/dev/null | sed 's/^notAfter=//'))"
    fi

    if [ -n "$domain" ]; then
        local host_check
        host_check="$(openssl x509 -in "$fullchain" -noout -checkhost "$domain" 2>/dev/null || true)"
        if grep -q "does match certificate" <<<"$host_check"; then
            pass "The certificate covers ${domain}"
        elif grep -q "does NOT match certificate" <<<"$host_check"; then
            fail "The certificate does not cover ${domain}: its names are $(openssl x509 -in "$fullchain" -noout -ext subjectAltName 2>/dev/null | grep -v 'Subject Alternative Name' | tr -s ' ' | sed 's/^ //' | tr '\n' ' ')(browsers read the Subject Alternative Names, not the CN)"
        else
            warn "Cannot check that the certificate covers ${domain} (this openssl has no -checkhost)"
        fi
    fi
}

# =============================================================================
# Pre-config checks (no .env needed)
# =============================================================================
run_pre_checks() {
    echo ""
    echo "Pre-config checks"
    echo "───────────────────────────────────────"

    # Check Docker is installed and running
    if command -v docker &> /dev/null; then
        if docker info &> /dev/null; then
            pass "Docker is installed and running"
        else
            fail "Docker is installed but not running (start Docker daemon)"
        fi
    else
        fail "Docker is not installed (https://docs.docker.com/get-docker/)"
    fi

    # Check Docker Compose v2.20.2+ is available
    if docker compose version &> /dev/null; then
        COMPOSE_VERSION=$(docker compose version --short 2>/dev/null || echo "0.0.0")
        MAJOR=$(echo "$COMPOSE_VERSION" | cut -d. -f1 | sed 's/v//')
        MINOR=$(echo "$COMPOSE_VERSION" | cut -d. -f2)
        PATCH=$(echo "$COMPOSE_VERSION" | cut -d. -f3)

        if [ "$MAJOR" -gt 2 ] || ([ "$MAJOR" -eq 2 ] && [ "$MINOR" -gt 20 ]) || ([ "$MAJOR" -eq 2 ] && [ "$MINOR" -eq 20 ] && [ "$PATCH" -ge 2 ]); then
            pass "Docker Compose v${COMPOSE_VERSION} (>= 2.20.2 required)"
        else
            fail "Docker Compose v${COMPOSE_VERSION} is too old (>= 2.20.2 required)"
        fi
    else
        fail "Docker Compose plugin is not installed (https://docs.docker.com/compose/install/)"
    fi

    # Check git is available
    if command -v git &> /dev/null; then
        pass "Git is installed"
    else
        fail "Git is not installed"
    fi

    # Check openssl is available (needed for secret generation)
    if command -v openssl &> /dev/null; then
        pass "OpenSSL is installed (for secret generation)"
    else
        fail "OpenSSL is not installed (needed to generate secrets)"
    fi

    # Check required ports are available
    if [ "$LOCAL_MODE" = true ]; then
        CHECK_PORTS="3000"
    else
        CHECK_PORTS="80 443"
    fi
    if [ "$CHECK_PORTS_ENABLED" = false ]; then
        CHECK_PORTS=""
    fi
    for PORT in $CHECK_PORTS; do
        if command -v ss &> /dev/null; then
            if ss -tlnp 2>/dev/null | grep -q ":${PORT} "; then
                fail "Port ${PORT} is already in use"
            else
                pass "Port ${PORT} is available"
            fi
        elif command -v lsof &> /dev/null; then
            if lsof -i ":${PORT}" -sTCP:LISTEN &> /dev/null; then
                fail "Port ${PORT} is already in use"
            else
                pass "Port ${PORT} is available"
            fi
        else
            warn "Port ${PORT}: cannot check (install lsof or ss)"
        fi
    done

    run_outbound_checks
}

# =============================================================================
# Post-config checks (.env required)
# =============================================================================
run_post_checks() {
    echo ""
    echo "Post-config checks"
    echo "───────────────────────────────────────"

    # Check .env exists
    if [ ! -f .env ]; then
        fail ".env file does not exist (run ./install.sh first)"
        return
    fi
    pass ".env file exists"

    # Source .env for validation
    set -a
    # shellcheck disable=SC1091
    source .env
    set +a

    # Check required variables are set and non-empty
    if [ "$LOCAL_MODE" = true ]; then
        REQUIRED_VARS="GITLAB_URL PLUMBER_TOKEN_ENCRYPTION_KEY PLUMBER_DB_PASSWORD PLUMBER_REDIS_PASSWORD"
    else
        REQUIRED_VARS="DOMAIN_NAME GITLAB_URL PLUMBER_TOKEN_ENCRYPTION_KEY PLUMBER_DB_PASSWORD PLUMBER_REDIS_PASSWORD COMPOSE_PROFILES"
    fi
    for VAR in $REQUIRED_VARS; do
        VALUE="${!VAR:-}"
        if [ -z "$VALUE" ]; then
            fail "$VAR is not set"
        elif echo "$VALUE" | grep -qi "REPLACE_ME"; then
            fail "$VAR still contains a placeholder value"
        else
            pass "$VAR is set"
        fi
    done

    # The encryption key seals every stored secret: exactly 32 bytes as hex.
    KEY="${PLUMBER_TOKEN_ENCRYPTION_KEY:-}"
    if [ -n "$KEY" ]; then
        if [[ "$KEY" =~ ^[0-9a-fA-F]{64}$ ]]; then
            pass "PLUMBER_TOKEN_ENCRYPTION_KEY is 64 hex characters"
        else
            fail "PLUMBER_TOKEN_ENCRYPTION_KEY must be exactly 64 hex characters (openssl rand -hex 32)"
        fi
    fi

    # Custom CA bundle consistency (any deployment type, any TLS method)
    CA_DIR=".docker/ca-certificates"
    CA_COUNT=$(find "$CA_DIR" -maxdepth 1 -type f \( -name "*.pem" -o -name "*.crt" \) ! -name "plumber-ca.bundle" 2>/dev/null | wc -l | tr -d ' ')
    if [ "$CA_COUNT" -gt 0 ]; then
        if [ -f "$CA_DIR/plumber-ca.bundle" ] && [ -n "${PLUMBER_PROVIDER_CA_BUNDLE:-}" ]; then
            pass "Found ${CA_COUNT} custom CA certificate(s), bundle built and PLUMBER_PROVIDER_CA_BUNDLE set"
        else
            fail "Custom CA certificates found but the bundle is missing (run ./scripts/ca-bundle.sh)"
        fi
        for CA_FILE in "$CA_DIR"/*.pem "$CA_DIR"/*.crt; do
            [ -f "$CA_FILE" ] || continue
            if openssl x509 -in "$CA_FILE" -noout 2>/dev/null; then
                pass "CA certificate $(basename "$CA_FILE") is a valid PEM"
            else
                fail "CA certificate $(basename "$CA_FILE") is not a valid PEM file"
            fi
        done
    elif [ -n "${PLUMBER_PROVIDER_CA_BUNDLE:-}" ]; then
        fail "PLUMBER_PROVIDER_CA_BUNDLE is set but ${CA_DIR}/ has no certificates (run ./scripts/ca-bundle.sh)"
    else
        pass "No custom CA (not needed for publicly-signed GitLab certificates)"
    fi

    # Production-only checks
    if [ "$LOCAL_MODE" = false ]; then
        # Check COMPOSE_PROFILES is valid
        PROFILES="${COMPOSE_PROFILES:-}"
        if [ -n "$PROFILES" ]; then
            HAS_TRAEFIK=false
            if echo "$PROFILES" | grep -q "letsencrypt"; then
                HAS_TRAEFIK=true
            fi
            if echo "$PROFILES" | grep -q "custom-certs"; then
                HAS_TRAEFIK=true
            fi
            if [ "$HAS_TRAEFIK" = false ]; then
                fail "COMPOSE_PROFILES must include 'letsencrypt' or 'custom-certs'"
            else
                pass "COMPOSE_PROFILES has a valid traefik profile"
            fi
        fi

        # Check DNS resolution for DOMAIN_NAME
        DOMAIN="${DOMAIN_NAME:-}"
        if [ -n "$DOMAIN" ] && [ -z "${PLUMBER_PREFLIGHT_OFFLINE:-}" ]; then
            if command -v dig &> /dev/null; then
                if dig +short "$DOMAIN" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
                    pass "DNS resolves for ${DOMAIN}"
                else
                    fail "DNS does not resolve for ${DOMAIN} (ensure your DNS record is configured)"
                fi
            elif command -v nslookup &> /dev/null; then
                if nslookup "$DOMAIN" &> /dev/null; then
                    pass "DNS resolves for ${DOMAIN}"
                else
                    fail "DNS does not resolve for ${DOMAIN} (ensure your DNS record is configured)"
                fi
            else
                warn "Cannot check DNS (install dig or nslookup)"
            fi
        fi

        # Check custom cert files if custom-certs profile is active
        if echo "${COMPOSE_PROFILES:-}" | grep -q "custom-certs"; then
            check_tls_files "${DOMAIN_NAME:-}"
        fi
    fi

    # Check GitLab URL is reachable
    GITLAB_TARGET="${GITLAB_URL:-}"
    if [ -n "$GITLAB_TARGET" ] && [ -z "${PLUMBER_PREFLIGHT_OFFLINE:-}" ]; then
        # The host's trust store first, then the custom CA bundle: a GitLab signed by a
        # private CA is reachable for Plumber (it reads the bundle) even though this
        # host's curl does not trust it.
        if ! command -v curl &> /dev/null; then
            warn "Cannot check that GitLab is reachable at ${GITLAB_TARGET} (install curl)"
        elif curl -sf --max-time 10 "${GITLAB_TARGET}" -o /dev/null 2>/dev/null; then
            pass "GitLab instance is reachable at ${GITLAB_TARGET}"
        elif [ -f "$CA_DIR/plumber-ca.bundle" ] && curl -sf --max-time 10 --cacert "$CA_DIR/plumber-ca.bundle" "${GITLAB_TARGET}" -o /dev/null 2>/dev/null; then
            pass "GitLab instance is reachable at ${GITLAB_TARGET} (verified with the custom CA bundle)"
        elif curl -sfk --max-time 10 "${GITLAB_TARGET}" -o /dev/null 2>/dev/null; then
            fail "GitLab answers at ${GITLAB_TARGET} but its certificate is not trusted: add its root CA to ${CA_DIR}/ and run ./scripts/ca-bundle.sh"
        else
            fail "Cannot reach GitLab at ${GITLAB_TARGET} (check URL and network)"
        fi
    fi
}

# =============================================================================
# Main
# =============================================================================

# Parse arguments
MODE="all"
while [ $# -gt 0 ]; do
    case "$1" in
        --pre) MODE="pre" ;;
        --post) MODE="post" ;;
        --local) LOCAL_MODE=true ;;
        --no-ports) CHECK_PORTS_ENABLED=false ;;
        --component) COMPONENT_WANTED=true ;;
        --tls) MODE="tls"; TLS_DOMAIN="${2:-}"; shift ;;
    esac
    shift
done

case "$MODE" in
    tls)
        echo ""
        echo "TLS certificate checks"
        echo "───────────────────────────────────────"
        check_tls_files "$TLS_DOMAIN"
        ;;
    pre)
        run_pre_checks
        ;;
    post)
        run_post_checks
        ;;
    *)
        run_pre_checks
        run_post_checks
        ;;
esac

echo ""
if [ "$ERRORS" -gt 0 ]; then
    echo -e "${RED}$ERRORS check(s) failed.${NC} Please fix the issues above before proceeding."
    exit 1
else
    echo -e "${GREEN}All checks passed.${NC}"
    exit 0
fi
