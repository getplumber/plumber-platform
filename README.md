# Plumber Platform (self-managed)

[![CI](https://github.com/getplumber/plumber-platform/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/getplumber/plumber-platform/actions/workflows/ci.yml)

Everything needed to self-host the [Plumber](https://getplumber.io/) Platform, the CI/CD security
and compliance control plane. Analysis stays in the open-source
[CLI](https://github.com/getplumber/plumber), which pushes results here over native CI OIDC.

This is the **v2** line: images `docker.io/getplumber/platform-backend` and
`docker.io/getplumber/platform-frontend`, one version for both (pinned in the compose files), Helm chart
`plumber-platform`. The previous product line (v1) lives in the separate repo
[`github.com/getplumber/platform`](https://github.com/getplumber/platform): its Helm chart
`plumber`, its Compose install and its installer are unchanged there. The two lines are not
compatible and do not share a database (see [Legacy v1](#legacy-v1) for what can be carried over).

## Docker Compose

Requirements: a Linux host with Docker (Compose plugin 2.20+), git, openssl, ports 80 and 443
free, a DNS record for your domain, and a GitLab instance (17.7+ recommended).

Outbound access from the host (HTTPS). The installer checks each one and says what a missing
one costs; only the image registry is required:

| Host | Needed for |
|---|---|
| `registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com` | pulling the images (the Docker daemon, not the shell), unless you pull from [your own registry](#private-registry-or-mirror) |
| `github.com` | cloning this repository and `./scripts/update.sh` |
| `raw.githubusercontent.com` | the one-line `curl` install below and the daily update check (`PLUMBER_UPDATE_CHECK_URL="off"` disables it) |
| `gitlab.com` | only the optional copy of the Plumber component: it is cloned from `https://gitlab.com/getplumber/plumber.git` |
| your GitLab instance | always |

### Quick start

```bash
curl -fsSL https://raw.githubusercontent.com/getplumber/plumber-platform/main/install.sh | bash
```

Choose **Production**. The installer checks prerequisites, asks for the domain, the GitLab URL,
the connection scope (whole instance or one root group), the GitLab OAuth application (it prints
the exact redirect URI, `https://<domain>/api/v1/auth/callback`, and the link to create it), the
TLS method (Let's Encrypt or your own certificates), an optional private CA, the database
(bundled or external) and an optional copy of the Plumber CI/CD component into your GitLab
(published to its CI/CD catalog, see below). It pulls the images before the first question, so a
blocked registry is found before anything is written. With your own certificates it waits for
the two files and checks them (a matching pair, valid for the domain) before anything starts;
the component group and token are checked as soon as they are typed. It generates the secrets,
writes `.env`, starts the stack and configures the GitLab connection.

If it stops part-way (an image that cannot be pulled, a failed start, a GitLab connection or a
component that did not go through), it prints where the install stands and the exact commands
that are left. `./install.sh --resume` continues from there: it keeps `.env` and its secrets and
asks again only for what is never stored (the OAuth application, the connection scope and the
tokens), plus the GitLab URL, which it shows and lets you correct in `.env`. Without `--resume`,
an existing `.env` is never touched.

The GitLab URL is checked when it is typed: `<url>/api/v4/version` must answer the way a GitLab
does (HTTP 401 with JSON), with your private CA when you give one. Anything else is shown and
the URL is asked again; you can continue without the check when the host cannot reach GitLab but
the containers can.

`./install.sh --no-ports` skips the check that ports 80 and 443 (3000 for a local install) are
free, for a host where a Compose override named in `COMPOSE_FILE` remaps them. Then open `https://<domain>` and sign in with GitLab as a Plumber Admin (a
GitLab instance Admin, or at least Maintainer of the root group for a group connection) to finish
the setup: the GitLab access token, SMTP and the licence are set in Settings.

Choose **Local** for a laptop install on `http://localhost:3000` (no TLS).

### Manual install

```bash
git clone https://github.com/getplumber/plumber-platform.git plumber-platform
cd plumber-platform
cp .env.example .env
```

Fill `.env`: `DOMAIN_NAME`, `GITLAB_URL`, `PLUMBER_TOKEN_ENCRYPTION_KEY` (`openssl rand -hex 32`,
back it up: it seals every stored secret and cannot be rotated in place), `PLUMBER_DB_PASSWORD`
and `PLUMBER_REDIS_PASSWORD` (`openssl rand -hex 16`), then pick a profile:

| `COMPOSE_PROFILES` | `CERT_RESOLVER` | Meaning |
|---|---|---|
| `letsencrypt,internal-db` | `le` | Let's Encrypt + bundled Postgres |
| `custom-certs,internal-db` | (empty) | Your certificates in `.docker/traefik/certs/plumber_fullchain.pem` and `plumber_privkey.pem` + bundled Postgres |
| `letsencrypt` or `custom-certs` | as above | External Postgres, which must be PostgreSQL 15 or later: set `PLUMBER_DB_HOST` and friends in `.env` |

Private CA for GitLab: drop the `.pem`/`.crt` files in `.docker/ca-certificates/` and run
`./scripts/ca-bundle.sh` (both containers trust them). Run it again whenever a CA file is added
or changed later, then `docker compose up -d --force-recreate backend frontend`.

With your own certificates, `./scripts/preflight.sh --tls <domain>` checks the two files on their
own: both parse, the key matches the certificate, the certificate covers the domain.

```bash
./scripts/preflight.sh
docker compose up -d
```

Then configure the GitLab connection once (create an OAuth application first: redirect URI
`https://<domain>/api/v1/auth/callback`, confidential, scope `api`):

```bash
read -rs -p "OAuth application secret: " PLUMBER_BOOTSTRAP_CLIENT_SECRET; echo; export PLUMBER_BOOTSTRAP_CLIENT_SECRET
docker compose exec -T -e PLUMBER_BOOTSTRAP_CLIENT_SECRET \
  backend plumber-bootstrap -base-url https://gitlab.example.com -client-id <application-id> -scope instance
```

Use `-scope group -root-group <path>` to scope to one root group.
The command refuses an already-configured instance, so it is safe to retry on a fresh install.

### Private registry or mirror

On a host that cannot pull from Docker Hub, the stack pulls from your own registry through a
Compose override file. `compose.yml` is not changed.

1. Copy the images to your registry, from a machine that reaches Docker Hub and your registry
   (a clone of this repository at the release you install):

   ```bash
   ./scripts/list-images.sh                                        # the list
   ./scripts/list-images.sh --registry registry.example.com | sh   # pull, tag, push each one
   ```

   An image keeps its path: `docker.io/getplumber/platform-backend:vX.Y.Z` becomes
   `registry.example.com/getplumber/platform-backend:vX.Y.Z`, and `redis:8.4` becomes
   `registry.example.com/library/redis:8.4`. A pull-through cache of Docker Hub (Harbor proxy
   project, Artifactory remote, Nexus proxy) serves that same layout and needs no copy: skip
   this step and give its prefix as the registry (`registry.example.com/dockerhub`).

2. On the Plumber host, write the override (`docker login` first if the registry needs it):

   ```bash
   ./scripts/list-images.sh --registry registry.example.com --write-override
   ```

   It writes `compose.registry.yml`, which sets `image:` for every service (git-ignored).

3. Tell Compose to read it. The installer does it when the variable is in its environment:

   ```bash
   COMPOSE_FILE=compose.yml:compose.registry.yml ./install.sh
   ```

   It writes `COMPOSE_FILE='compose.yml:compose.registry.yml'` to `.env`; on a manual install add
   that line yourself. Compose reads it from `.env` for every command, typed by hand or run by
   the scripts. `docker compose config --images` shows what will be pulled.

To update: run step 1 again from a clone at the new release, then `./scripts/update.sh` on the
host. It writes the override again after pulling the repository, because the two Plumber image
tags change with each release.

`scripts/backup.sh` and `scripts/restore.sh` run `postgres:<version>` with `docker run`, outside
Compose. Give the host that name once:
`docker pull registry.example.com/library/postgres:18 && docker tag registry.example.com/library/postgres:18 postgres:18`.

For the local stack, use `--local` in step 2 and `COMPOSE_FILE=compose.local.yml:compose.registry.yml`.

### Plumber component in your GitLab

Pipelines include the Plumber CI/CD component from `gitlab.com/getplumber/plumber`. When your
GitLab cannot reach gitlab.com (or you want a copy you control), the installer offers to copy it.
The same step runs on its own, on any Plumber install (Compose, Helm or other), from a clone of
this repository. Despite its name, `component-update.sh` is also what creates the copy the first
time:

```bash
./scripts/component-update.sh --gitlab-url https://gitlab.example.com --project my-group/plumber
```

Each value comes from the environment when set (`GITLAB_URL`, `PLUMBER_COMPONENT_PROJECT`,
`PLUMBER_COMPONENT_TOKEN`), else from the option, else the script asks for it. The token (`api`
scope, Owner of the group or instance Admin) is never an option: export it or type it at the
prompt; it is used for this run only.

It creates or reuses `my-group/plumber` (with the description the catalog requires), copies every
branch and tag, flags the project as a CI/CD catalog project, runs the release pipeline on the
latest tag and verifies the version is in the catalog before reporting `Component published`
(`scripts/component-mirror.sh` does that work; `--publish-only`, `--timeout` and `--dry-run` pass
through to it). A runner able to pull `registry.gitlab.com/gitlab-org/release-cli` must be
available to the project. Then, in Plumber, an Admin sets `Settings > Component` to
`my-group/plumber`.

### Update, backup, restore

```bash
./scripts/update.sh            # pulls the repo (the new image tags come with it) and restarts
./scripts/update.sh --component # same, then refreshes and publishes the component copy
./scripts/backup.sh 18         # database dump + .env (+ CA files) into backups/, optional S3 upload
./scripts/restore.sh 18 <file> # the reverse
```

Every release pins both images to one version. Upgrades are sequential and additive (the backend
migrates the database on boot); rolling back is checking out the previous release tag
(`git checkout vX.Y.Z`) and `docker compose up -d`. Never downgrade the database by hand.

### Coming from v1: carry your dismissed issues

Issues you dismissed in Plumber v1 (accepted risks, false positives) can be dismissed again in v2
without redoing it by hand. The first command reads your v1 database (read only) into a file, the
second finds the same issues in v2 and dismisses them:

```bash
./scripts/v1-dismissals.sh export          # v1 database -> ./v1-config.json (asks where v1 is)
./scripts/v1-dismissals.sh apply           # dry run: prints the counts, writes dismissals-report.md
./scripts/v1-dismissals.sh apply --apply   # dismisses the matched issues in v2
```

Run the export while v1 is still running and keep the file: the second command can then be run as
often as needed, including after v1 is gone. An issue exists in v2 only after its project has run
Plumber, so run `apply --apply` again as your projects come onto v2 (exit code 4 means some
dismissals are still waiting). `./scripts/v1-dismissals.sh --help` lists the options.

The export file is readable by you only. It holds your v1 configuration and, for each dismissed
issue, what identifies it, the GitLab username of who dismissed it, when, and the reason they
typed; never the value of a CI/CD variable. The command that reads it ships with the Plumber
releases after v2.18.0: on an older install, update first.

## Kubernetes (Helm)

```bash
helm repo add plumber-platform https://getplumber.github.io/plumber-platform
helm repo update
helm upgrade --install plumber plumber-platform/plumber-platform -n plumber --create-namespace -f values.yaml
```

See [`charts/plumber-platform/README.md`](charts/plumber-platform/README.md) for the minimal
values (one ingress host serves both apps), the secrets, the bundled or external Postgres and
Redis, the private CA options and the first-run bootstrap (manual command or the post-install Job).
An external PostgreSQL must be version 15 or later.
A copy of the Plumber CI/CD component on your GitLab is refreshed the same way as on Compose:
`./scripts/component-update.sh` from a clone of this repository (see above).

## Releases

Each release is a git tag `vX.Y.Z` with a GitHub Release carrying the changelog and the packaged
chart; `latest.json` is what installs poll for the update banner. `releases/` holds the notes.

## Legacy v1

The previous product line (v1) lives in the separate repo
[`github.com/getplumber/platform`](https://github.com/getplumber/platform): its Helm chart
`plumber`, its Compose install and its installer are unchanged there. The two lines are not
compatible and do not share a database, and analysis history is not migrated. Your
configuration and your dismissed issues can be carried over: see
[Coming from v1](#coming-from-v1-carry-your-dismissed-issues).

## Contributions

You are welcome to help us improve this repository! Open an Issue or create a Pull Request from
your fork.

### Changing GitHub workflows

Every action our workflows use is locked in `.github/workflows/actions.lock`: its commit, its owner and repository ids, and the actions it calls in turn. The `Lockfile` check fails a PR whose workflows the lockfile doesn't fully cover.

- After adding a workflow or changing any `uses:`, run `gh actions-lock` from the repository root (install it with `gh extension install github/gh-actions-lock`) and commit the updated lockfile with the workflow change.
- Never edit `actions.lock` by hand.
- Optional, before committing: `gh actions-lock --verify-local --no-fix` checks coverage offline. CI runs the full `gh actions-lock --verify`.
- Review a lockfile change as a dependency change: a changed `commit` is new code that will run, and a changed `owner_id` or `repo_id` means the repository behind the name is not the one we locked.
