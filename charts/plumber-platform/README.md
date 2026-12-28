# Helm chart: plumber-platform

Installs the [Plumber Platform](https://getplumber.io/) v2 (backend + frontend) on Kubernetes.
The previous product line keeps its own chart, `plumber` (see
[`https://github.com/getplumber/platform`](https://github.com/getplumber/platform)); the two
are not compatible and do not share a database.

```bash
helm repo add plumber-platform https://getplumber.github.io/plumber-platform
helm repo update
helm upgrade --install plumber plumber-platform/plumber-platform -n plumber --create-namespace -f values.yaml
```

## Minimal values

```yaml
platform:
  baseUrl: https://plumber.example.com     # public origin (also the OIDC audience)
  gitlabUrl: https://gitlab.example.com
  existingSecret: plumber-secrets          # key tokenEncryptionKey = openssl rand -hex 32
ingress:
  enabled: true
  className: nginx
  host: plumber.example.com                # one host: /api -> backend, / -> frontend
  tls:
    enabled: true
postgresql:
  deploy: true                             # or point custom.host at your own instance (PostgreSQL 15 or later)
  global:
    postgresql:
      auth:
        existingSecret: plumber-pg         # key password
redis:
  deploy: true
  auth:
    existingSecret: plumber-redis          # key password
```

Inline `platform.tokenEncryptionKey`, `postgresql.global.postgresql.auth.password` and
`redis.auth.password` are accepted for evaluation setups; the chart then writes them into the
Secret `<release>-plumber-platform`.

## Gateway API

On a cluster that routes through the Gateway API, the chart renders an HTTPRoute that attaches to
a Gateway you own:

```yaml
httpRoute:
  enabled: true
  parentRefs:
    - name: forge-gateway
      namespace: gateway-system
      sectionName: https
  host: plumber.example.com                # one host: /api -> backend, / -> frontend
```

The chart creates no Gateway and handles no certificate: the listener for the hostname and its
TLS termination live on your Gateway. When the Gateway sits in another namespace, its listener
must allow routes from the release namespace (`allowedRoutes`). `ingress` and `httpRoute` can be
enabled together while you migrate from one to the other.

## First run

Create a GitLab OAuth application (redirect URI `<platform.baseUrl>/api/v1/auth/callback`,
confidential, scope `api`), then either run the command printed by `helm install` (NOTES), or let
the chart do it once with a post-install Job:

```yaml
bootstrap:
  enabled: true
  gitlabUrl: https://gitlab.example.com
  clientId: <application-id>
  scope: instance                          # or group + rootGroup
  existingSecret: plumber-bootstrap        # key clientSecret
```

With `scope: group` the same Secret must also carry a `token` key, a GitLab access token that is
Maintainer or above on `rootGroup`. An instance scope needs no token here (an Admin sets one in
Settings); a group scope requires one, because a group stored unresolved cannot be repaired
afterwards and `plumber-bootstrap` refuses to create that state.

The Job waits for the backend, whose first boot can take a few minutes (image pull, migrations). Pass
`--timeout 15m` to `helm install` when `bootstrap.enabled` is true so Helm does not mark the release
failed while the Job is still waiting.

The Job waits for the backend `/readyz` (migrations run on the backend's first boot) and refuses an
already-configured instance, so it is safe to leave enabled.

Before it writes anything, `plumber-bootstrap` asks `gitlabUrl` for `/api/v4/version` and stops
unless a GitLab answers, so a mistyped URL fails the Job (and the release: it is a post-install
hook with no retry) instead of being stored. If the backend cannot reach GitLab at install time
(the network path is opened later), set `bootstrap.skipUrlCheck: true`: the Job then passes
`-skip-url-check` and the URL is stored unchecked. It is `false` by default; leave it so whenever
GitLab is reachable.

## Operations

- Upgrade: `helm repo update`, then `helm upgrade`. The chart pins both images to its own
  version (`front.tag` and `backend.tag` default to `v<appVersion>`): leave them unset in your
  values, a pinned tag freezes the install on that version through every upgrade (NOTES warns).
  The backend Deployment uses `Recreate` and one replica by design: the process owns the job
  queues, and two versions must never run at once. Rollback = roll the image back; never run a
  database downgrade.
- Private CA for GitLab: `customCertificateAuthority.{existingSecret|configMapName|certificates}`;
  the chart mounts it in both apps and builds the single PEM bundle the backend reads.
- Air-gapped: `platform.updateCheckUrl: "off"`.
- Component copy on your GitLab: after each upgrade, refresh it from a clone of this repository
  with `./scripts/component-update.sh` (it asks for the GitLab URL, the project path and an Owner
  token unless `GITLAB_URL`, `PLUMBER_COMPONENT_PROJECT` and `PLUMBER_COMPONENT_TOKEN` are set).
- Probes: liveness `/healthz`, readiness `/readyz` (database-backed). Metrics: `/metrics` on the
  backend Service (not exposed by the ingress).

## Values

See `values.yaml`; every key is commented.
