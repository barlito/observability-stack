# Observability Stack

Self-hosted monitoring stack running on Docker Swarm behind Traefik.

## At a glance

The stack gives you the three pillars of observability — **metrics**, **logs** and **traces** — plus host/container resource monitoring, all in one Grafana:

| Service | Pillar | What it does |
|---------|--------|--------------|
| **Prometheus** | Metrics | Stores time-series metrics (30-day retention), fed by Alloy remote write. Source of truth for all metric queries. |
| **node-exporter** | Metrics | Exposes **host** metrics (CPU, RAM, disk, network) — one agent per Swarm node. |
| **cAdvisor** | Metrics | Exposes **per-container** metrics (CPU, RAM, net, fs) from the Docker engine — one agent per node. |
| **Loki** | Logs | Stores and indexes logs (30-day retention). Queried from Grafana. |
| **Alloy** | Logs, metrics, traces | Edge agent, one per node: ships container logs to Loki (with redaction), scrapes node-exporter / cAdvisor / Traefik into Prometheus by remote write, and is the OTLP entry point for traces. |
| **Tempo** | Traces | Receives distributed traces over OTLP (gRPC/HTTP) from your applications and stores them. |
| **Grafana** | UI | Single pane of glass: dashboards + Explore over Prometheus, Loki and Tempo, with trace↔log↔metric correlation. |
| **Dozzle** | Logs (live) | Lightweight real-time Docker log viewer (no storage) for quick tailing. |

Everything is pre-wired: datasources and dashboards are provisioned automatically, and the three datasources are cross-linked (a trace in Tempo links to its logs in Loki and its service metrics in Prometheus).

## Services & URLs

| Service | Local | Prod |
|---------|-------|------|
| **Grafana** | `grafana.local.barlito.fr` | `grafana.barlito.fr` |
| **Prometheus** | not exposed (query it through Grafana) | not exposed (query it through Grafana) |
| **Dozzle** | `dozzle.local.barlito.fr` | `dozzle.barlito.fr` |
| **Alloy** (debug UI) | `alloy.local.barlito.fr` | `alloy.barlito.fr` |
| **Loki** | Internal only (overlay) | Internal only (overlay) |
| **Tempo** | Internal (overlay) | Internal (overlay) |
| **OTLP entry point** | `otlp:4317` / `otlp:4318` on `obs_ingest` (Alloy) | same |
| **node-exporter** | Internal (metrics only) | Internal (metrics only) |
| **cAdvisor** | Internal (metrics only) | Internal (metrics only) |

A `log-generator` service is included in local only, to exercise the Loki pipeline.

## Provisioned dashboards

Grafana loads these on startup (`grafana/dashboards/`, no manual import):

| Dashboard | Covers |
|-----------|--------|
| Node Exporter Full | Host CPU / RAM / disk / network |
| cAdvisor | Per-container resource usage |
| Prometheus Overview | Prometheus itself |
| Loki Logs | Log explorer (filter by `service_name`) |
| Traefik | Ingress traffic, latencies, status codes |

Alert rules and the Discord contact point are provisioned too, see [Alerting](#alerting).

> **WSL note:** the cAdvisor dashboard stays empty on WSL2 — its cgroup v1 layout doesn't expose per-container cgroups to cAdvisor. It works on a real Linux server (prod).

## Prerequisites

- Docker with Swarm mode enabled (`docker swarm init`)
- [traefik-base](https://github.com/barlito/traefik-base) stack running with the `traefik_traefik_proxy` network and Authelia

## Setup

```bash
make deploy          # Local
make deploy.prod     # Production
```

No `.env` file needed — authentication is handled by Authelia via Traefik forwardAuth. Grafana uses auth proxy mode (auto-login from the Authelia session).

### CI deploy (production)

The **deploy** workflow (manual `workflow_dispatch`) calls the reusable `swarm-deploy` workflow of [barlito/ci](https://github.com/barlito/ci), which runs `make deploy.prod` over SSH against the Swarm manager (`DOCKER_HOST=ssh://…`). The deploy is an idempotent `docker stack deploy` that waits for convergence; the stack is never removed. Pull requests run `docker-check` to validate the prod compose file. The only app secret is the optional Discord webhook (see [Alerting](#alerting)); auth is Authelia's job. The rest is the connection to the server, set on the `production` environment:

| Kind | Name | Purpose |
|------|------|---------|
| Variable | `SERVER_HOST` | Server hostname |
| Secret | `SERVER_USERNAME`, `SERVER_PORT` | SSH user and port |
| Secret | `SERVER_HOST_KEY` | `known_hosts` line of the server ed25519 key |
| Secret | `SSH_PRIVATE_KEY` | deploy key with access to the Swarm manager |
| Secret | `DOCKER_HUB_USERNAME`, `DOCKER_HUB_READ_ONLY_ACCESS_TOKEN` | registry login of the deploy job |
| Secret | `DISCORD_WEBHOOK_URL` | optional (`optional-env-secrets`): Discord webhook of the alert notifications |

Deploy [traefik-base](https://github.com/barlito/traefik-base) **first** — this stack depends on its external `traefik_traefik_proxy` network and Authelia.

### How configs are shipped (local vs prod)

| | Local | Prod |
|---|-------|------|
| Mechanism | **Bind mounts** (`./prometheus`, `./grafana/…`) | **Swarm configs** |
| Where the files live | The repo on your machine | Inside Swarm (raft store) — **nothing on the server disk** |
| Editing | Edit the file, redeploy (live) | Edit the file, redeploy (content re-shipped) |

Prod uses Swarm `configs:` so the CI can deploy over SSH without the repo being present on the server. Config **names are versioned** with `CONFIG_VERSION` — a hash of all config files computed by `make deploy.prod`:

```makefile
export CONFIG_VERSION=$(cat prometheus/*.yml loki/*.yml … grafana/dashboards/*.json | sha1sum | cut -c1-10)
```

Any change to a config file produces new config objects (`obs_prometheus_cfg_<hash>`, …), so Swarm performs a **rolling update** instead of failing with `only updates to Labels are allowed` (Docker configs are immutable). Old config objects are left behind harmlessly and can be pruned with `docker config rm` / `docker config prune` if desired.

> Adding a dashboard in prod = drop the JSON in `grafana/dashboards/`, add a `configs:` entry (source + target) on the Grafana service and in the top-level `configs:` block, then redeploy.

## Networks

| Network | Scope | Members |
|---------|-------|---------|
| `obs_internal` | **Private** to the stack | Prometheus, Grafana, Loki, Tempo, Alloy, exporters (not the docker-socket-proxy nor Dozzle). Not reachable from app stacks. |
| `obs_ingest` | **Shared** with app stacks | **Alloy only**, aliased `otlp`. Apps join it to push traces; Alloy also exposes its debug UI (`:12345`) there. Real name in prod: `observability-stack_obs_ingest` (prefixed with the compose project, i.e. the checkout directory). |
| `obs_docker` | **Private** to the stack | **docker-socket-proxy, Alloy, Dozzle only.** Dozzle's only stack network, so nothing else in the stack can reach it. |
| `obs_query` | **Shared** with ops-mcp | **Loki, Prometheus, Tempo and Grafana.** Fixed name `obs_query`; ops-mcp joins it as an external network to query them. Must stay limited to ops-mcp (see Security notes). |
| `traefik_traefik_proxy` | External (traefik-base) | Services exposed through Traefik. Grafana and Dozzle are NOT on it. |
| `traefik_admin_edge` | External (traefik-base), `10.254.250.0/24` | **Traefik, Grafana, Dozzle only.** Header-trusting UIs; never attach anything else. Needs the label `traefik.swarm.network=traefik_admin_edge` on its services. |

An application stack that joins `obs_ingest` reaches Alloy only (OTLP `4317`/`4318` and the debug UI `12345`). Tempo is no longer on `obs_ingest`: Alloy is the only entry point.

### Auth

| Service | Auth method |
|---------|-------------|
| Grafana | Authelia forwardAuth + auth proxy (auto-login as server admin) |
| Dozzle | Authelia forwardAuth + forward-proxy (auto-login) |
| Alloy (debug UI) | Authelia forwardAuth |
| Loki / Tempo | Not exposed (internal only) |

Grafana's built-in admin account is renamed to the Authelia username (`GF_SECURITY_ADMIN_USER`), so the auth proxy login lands directly on the server admin account. Note: this only applies on first init — if `grafana_data` already exists with an `admin` user, reset the volume or rename the user via the API.

## Logs (Alloy → Loki)

Alloy runs as a global service (one agent per node), discovers every container through the Docker socket and streams their stdout/stderr to Loki — no logging driver, no plugin, no per-stack `logging:` config needed. Containers stay on the default `json-file` driver, so `docker logs` and Dozzle keep working.

The Alloy debug UI (live pipeline graph, discovered targets, component health) is exposed at `alloy.{local.}barlito.fr` behind Authelia.

### Canonical labels

Every log line and metric series carries the same labels, set by Alloy (`alloy/edge.alloy`):

| Loki / Prometheus label | OTel resource attribute | Source | Example |
|---|---|---|---|
| `server` | `server.name` | env `SERVER_NAME` | `ovh-prod-1` |
| `deployment_environment` | `deployment.environment.name` | env `DEPLOY_ENV` | `production` |
| `host_name` | `host.name` | Swarm `{{.Node.Hostname}}` | `ns3124613` |
| `service_namespace` | `service.namespace` | `com.docker.stack.namespace`, else `com.docker.compose.project` | `carapp` |
| `service_name` | `service.name` | full Swarm service name, else `<compose project>_<compose service>` | `carapp_php` |
| `container` | `container.name` | container name | `carapp_php.1.xyz` |

Local values are `local` / `development` (override through `.env`, see `.env.example`); prod values are set in `docker-compose-prod.yml`. Logs also keep the legacy `stack` and `service` labels (Swarm only) until nothing uses them anymore. Traefik services must be named after the Swarm service so HTTP metrics join with `service_name`.

Caveat: Loki normalises OTLP attribute names, so `deployment.environment.name` becomes `deployment_environment_name` on logs sent over OTLP; Docker logs use `deployment_environment`.

Loki itself logs at `warn` (`server.log_level` in `loki/loki.yml`): its per-query info lines would otherwise echo every ops-mcp query into the logs being searched.

### Levels, multiline and known noise

Docker logs go through a `loki.process "levels"` stage before redaction (the Traefik access log file does not):

- ANSI colour sequences (raw ESC or JSON-escaped `\u001b`) are stripped.
- A level is detected per format and normalised to `trace|debug|info|warn|error|critical|fatal`: JSON (`level_name`, `severity`, `lvl`, `level`, including numeric Monolog 100-600 / pino 10-60), Monolog text (`channel.LEVEL:`), Caddy/FrankenPHP console, PostgreSQL (`LOG`->info, `PANIC`->fatal), bracketed `[INF]`/`[info]` (Serilog, RabbitMQ) and logfmt (`level=`). `critical` (and Monolog 500) stays `critical`; `alert`, `emergency` and `panic` map to `fatal`; `notice`, `log` and Postgres `DETAIL`/`HINT`/`STATEMENT` to `info`.
- The result is written as the **`detected_level` structured metadata**. Loki (`discover_log_levels: true`) keeps a `detected_level` that is already present instead of guessing, and structured metadata is not indexed (an indexed `level` label would multiply streams). Lines with no recognised level carry none: Loki falls back to its own detection, then `unknown`.
- Stack traces of `*jellyfin` services are merged into the entry of their `[date]` line (multiline, 3s / 500 lines max), so one error is one entry. Other services are untouched.
- Dropped on purpose (counted in `loki_process_dropped_lines_total`): Tempo `no jobs found` (idle backend worker, warn and error every few seconds) and Alloy `could not transfer logs ... unexpected EOF`.

**About the `unexpected EOF` warnings.** docker-socket-proxy is HAProxy with a hard-coded `timeout server 10m`: it closes any log stream that was idle for 10 minutes, and the tailer reconnects at once from its last timestamp. About 40 mostly quiet containers hit this every 10 minutes, roughly 5,000 warnings a day. Checked on prod: Loki and `docker logs` line counts match over an hour, apart from blank lines, which are never shipped, and there are no duplicates. Nothing to fix on the data path; only the warning is filtered. Grafana's `search-manifest-watcher` warnings are silenced with `GF_LOG_FILTERS`.

### Redaction

`loki.process` masks secrets with `***` before anything is written to Loki: the password of `scheme://user:pass@host` DSNs, `Bearer <token>`, `password=` / `passwd=` / `pwd=` pairs (also `"password": "..."`) and JWTs (`eyJ...`). Redaction happens at ingestion: existing data is not rewritten, and Dozzle (live, no storage) shows raw lines.

### Traefik access logs (file source)

Traefik writes its **access log** to a file (`/var/log/traefik/access.log`, JSON, one object per request) instead of stdout, so the Docker source above no longer sees it. Alloy tails that file via a `loki.source.file` and ships it to the same Loki endpoint. Traefik's *application* log stays on stdout and is still collected through the Docker source.

This requires the host path `/var/log/traefik` to be bind-mounted read-only into the Alloy container (`/var/log/traefik:/var/log/traefik:ro`, wired in the prod compose file). Since Alloy is a **global** service, every node that runs Traefik must expose that directory.

Access-log lines carry `job="traefik-access"`, `service_namespace="traefik"`, `service_name="traefik_traefik"` (plus the legacy `service`/`stack`) and go through the same redaction. The mount exists in prod only: local Traefik has no access log file. The payload is JSON, so parse fields at query time in Grafana, e.g. `{job="traefik-access"} | json | DownstreamStatus >= 500`.

## Metrics from your apps

Alloy reaches node-exporter and cAdvisor through their Swarm VIPs, which is only correct on a single node. A multi-node setup needs `discovery.dns` on `tasks.<service>` filtered by node (phase 7).

Prometheus scrapes only itself. Alloy scrapes node-exporter, cAdvisor, Traefik and itself, then pushes to Prometheus by remote write (`PROM_RW_URL`) with the canonical labels, `server` and `deployment_environment` as `external_labels`, and a WAL that buffers samples if Prometheus is down (Prometheus accepts up to 8h of out-of-order samples to take the replay). cAdvisor only exports the four whitelisted Docker labels. To scrape one of your applications, add a `prometheus.scrape` block in `alloy/edge.alloy` pointing at its service DNS name (the app must share a network with Alloy).

## Sending traces

Applications push traces via OpenTelemetry (OTLP) to Alloy, which adds `server.name`, `deployment.environment.name` and `host.name` and forwards to Tempo:

- **HTTP**: `http://otlp:4318` (recommended — no gRPC dependency)
- **gRPC**: `http://otlp:4317`

The application stack must join the shared `obs_ingest` network (it exposes Alloy as `otlp`). In each app's compose:

```yaml
services:
  php:
    networks:
      - carapp_internal        # the app's own private network
      - obs_ingest             # gives access to the OTLP entry point only
networks:
  carapp_internal:
  obs_ingest:
    name: observability-stack_obs_ingest
    external: true
```

Tempo generates service-graph and span metrics (`traces_spanmetrics_*`) into Prometheus and keeps traces for 7 days. No stack in the sibling repos sends OTLP to `tempo:` today.

### PHP / Symfony

Instrument with OpenTelemetry (auto-instrumentation, no code changes):

```bash
pecl install opentelemetry        # PHP extension, then enable extension=opentelemetry.so
composer require \
  open-telemetry/sdk \
  open-telemetry/exporter-otlp \
  open-telemetry/opentelemetry-auto-symfony \
  open-telemetry/opentelemetry-auto-psr18      # traces outgoing HttpClient
# optional: -auto-doctrine (SQL), -auto-psr3 (correlate logs with traces)
```

Configure entirely via environment variables:

```env
OTEL_PHP_AUTOLOAD_ENABLED=true
OTEL_SERVICE_NAME=carapp                       # name shown in Tempo
OTEL_TRACES_EXPORTER=otlp
OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf
OTEL_EXPORTER_OTLP_ENDPOINT=http://otlp:4318
OTEL_PROPAGATORS=tracecontext,baggage
```

### Quick test

Generate a few traces from any host on the `obs_ingest` network:

```bash
docker run --rm --network observability-stack_obs_ingest \
  ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:latest \
  traces --otlp-endpoint otlp:4318 --otlp-http --traces 10 --service test-tempo
```

Then in Grafana → Explore → Tempo → Search, filter by service name `test-tempo`.

## Alerting

Grafana alerting is provisioned from files (`grafana/provisioning/alerting/`), nothing is created by hand. Rules query the `prometheus` datasource and notify one Discord contact point.

### Rules

All rules are in one group (`obs`, folder `Alerts`, evaluated every minute). Series without the `server` label (legacy, kept 30 days) are ignored with `server!=""`. `noDataState` is `OK` everywhere: the expressions return nothing when healthy, so no data means no problem. A broken query or an unreachable Prometheus is reported through `execErrState: Error` (a `DatasourceError` alert, which may come as several messages while rules fail one after the other).

| Rule | Fires when | For | Severity |
|------|-----------|-----|----------|
| `ContainerServiceMissing` | a `service_name` had containers for at least ~30 min of the last 6 hours and has none now, while the server still reports other containers | 10m | critical |
| `ContainerMetricsBlind` | cAdvisor is up but the server reports no container with a `service_name` at all | 10m | critical |
| `ContainerRestartLoop` | more than 5 new containers of one `service_name` in 15 min | 5m | critical |
| `DiskUsageHigh` | a real mountpoint (ext2/3/4, xfs, btrfs, zfs) is above 85% used (like `df`, reserved blocks excluded) | 15m | warning |
| `DiskFillingUp` | the same mountpoints are predicted full within 4 days on both the last 6h and the last day, with less than 25% free | 1h | warning |
| `HttpServerErrors` | a Traefik service returns more than 5% of 5xx with at least 0.1 req/s of them, or more than 50% with more than 10 of them in 15 min | 5m | critical |
| `HostMemoryHigh` | more than 90% of the host memory used (`MemAvailable`) | 10m | warning |
| `ScrapeTargetDown` | `up == 0` for a target scraped by Alloy | 5m | warning |
| `EdgeAgentAbsent` | a `server` that reported during the last day sends no `up` at all (edge Alloy dead) | 5m | critical |

Which rule speaks for which failure: edge Alloy dead gives only `EdgeAgentAbsent`; cAdvisor down gives only `ScrapeTargetDown`; cAdvisor up but exporting no container gives only `ContainerMetricsBlind`. `ContainerServiceMissing` stays quiet in all three, since it needs the server to still report other containers.

Limits to know:

- There is no desired-replica metric, so a service scaled down to fewer replicas, or with one replica of three dead, is not detected: only "no container at all". A removed stack fires after 10 min and resolves by itself about 6 hours after the removal (the rule looks 6 hours back so a real outage is not resolved while it lasts); after a planned `docker stack rm`, silence its `service_name`. A one-shot task that ran less than ~30 min never fires.
- `ContainerRestartLoop` counts containers created in the last 15 min (cAdvisor takes `container_start_time_seconds` from the container creation time). Swarm creates a new container per restart, so a crash loop is seen; a container restarted in place (Compose `restart: always`) keeps its creation time and is not detected. A deploy counts one container per replica, and a deploy followed by a rollback twice that: it stays under the threshold up to 2 replicas.
- `HttpServerErrors` low-traffic branch needs more than 10 errors in 15 min, so a single failed request never fires.
- `EdgeAgentAbsent` stays firing for a day after a server is decommissioned for good, then resolves.
- Disk rules look at the host filesystems seen by node-exporter, not at Docker volumes individually.

### Notifications

Policy: group by `alertname` and `service_name`, `group_wait` 30s, `group_interval` 5m, `repeat_interval` 4h, resolved messages on. Every rule has a `severity` label and `summary` / `description` annotations naming the service or host and a first thing to check.

### Discord webhook secret

The URL is never in the repository nor in the service environment (readable through the Docker API). `make deploy*` stores it in a Swarm secret named `obs_discord_webhook_<sha1 of the value, 10 chars>` (`scripts/ensure-secret.sh`), mounted in Grafana as `/run/secrets/discord_webhook_url`, which the provisioning file reads with `$__file{...}`. Grafana then keeps it as an encrypted secure setting: the API answers `[REDACTED]`. Only a Grafana admin can still export it decrypted (`.../contact-points/export?decrypt=true`), which is the Authelia user.

To enable notifications, create the secret `DISCORD_WEBHOOK_URL` on the GitHub `production` environment (Discord: channel settings, Integrations, Webhooks) and run the deploy workflow. Without it the deploy still works: Grafana gets the placeholder `unset`, the rules are evaluated and visible in Grafana, and sending fails (`Contact points` page shows the error). A changed value gives a new secret name, so Grafana rolls on its own; old `obs_discord_webhook_*` secrets can be pruned with `docker secret rm`.

Do not remove the secret from the Grafana service: with the file missing Grafana starts but silently skips the whole alerting provisioning.

### Test it

```bash
make alerts.test
```

Runs the promtool unit tests of the expressions (5xx branches, missing service and its mutes, rolling update, one-shot task, restart loop, deploy and rollback, disk and one-off steps, memory, targets, absent agent), then starts Grafana and Prometheus in the throwaway `obs-alerts` project, twice (with a webhook URL, with the placeholder), and checks that every rule loads and evaluates without error, that the URL is not readable through the API, and that a test notification reaches the URL read from the secret.

On a running stack, send a real notification from Grafana: Alerting, Contact points, `discord`, Test.

### Silence

Alerting, Silences, New silence, with matchers such as `alertname=ContainerServiceMissing` and `service_name=<stack>_<service>`, for the duration of the maintenance. A planned `docker stack rm` of a stack is the typical case: silence its `service_name` for an hour.

## Security notes

- Alloy and Dozzle reach the Docker API through the read-only `docker-socket-proxy` (containers, networks, events, info; no writes). cAdvisor keeps direct mounts of the Docker and containerd (prod) sockets, the one documented exception. Both are root-equivalent: `:ro` does not restrict API calls.
- Loki, Prometheus and Tempo are reachable from `obs_internal` and `obs_query`. Residual risk: `obs_query` is attachable, so any stack declaring it can reach Loki push, Prometheus remote write and Tempo. Prometheus is not on `traefik_traefik_proxy`: its remote-write receiver has no authentication.
- Grafana (`GF_AUTH_PROXY_ENABLED`) and Dozzle (`forward-proxy`) trust a `Remote-User` header, so they sit on `traefik_admin_edge` (Traefik, Grafana, Dozzle only), not on the shared `traefik_traefik_proxy` that every app stack joins. Grafana also sets `GF_AUTH_PROXY_WHITELIST=10.254.250.0/24`: the header is ignored from any other source. Dozzle has no equivalent setting (no trusted-source option in v11), so network isolation is its only protection: it is only on `traefik_admin_edge` and `obs_docker` (docker-socket-proxy, Alloy), not on `obs_internal`. Never add another service to `traefik_admin_edge` or `obs_docker`.
- Grafana is on `obs_query` so ops-mcp can call `http://grafana:3000` with its Viewer service-account Bearer token. That subnet is deliberately NOT in the Grafana whitelist, so a forged `Remote-User` from `obs_query` is ignored and only a valid token authenticates. `obs_query` must stay limited to ops-mcp: any attachable consumer could still try tokens or reach Loki/Prometheus/Tempo.
- Alloy's debug UI (`:12345`) is reachable from `obs_ingest`.
- Secrets in logs are masked at ingestion (see Redaction).
- The Discord webhook is a Docker secret file, not an environment variable (see Alerting).

## Commands

```bash
make deploy                  # Deploy (local)
make deploy.prod             # Deploy (production)
make undeploy                # Remove the stack
make restart                 # Redeploy (local)
make restart.prod            # Redeploy (production)
make logs service=grafana    # Follow logs for a service
make validate                # Lint configs and compose files (Docker only)
make smoke                   # End-to-end check in an isolated `obs-smoke` compose project
make alerts.test             # Alert expressions (promtool) and Grafana provisioning in an isolated `obs-alerts` project
```

## Data retention

- **Prometheus**: 30 days
- **Loki**: 30 days (compactor purges expired chunks)
- **Tempo**: 7 days

Image tags are pinned on the minor and patches float, except where upstream publishes no minor tag (Prometheus, Tempo, Alloy, node-exporter, cAdvisor): those use an exact patch tag, bumped by hand.

## Rollback

Revert on `master` and run the deploy workflow (the `production` environment only accepts `master` and `v*` tags), or run `make deploy.prod` from the previous sha with `DOCKER_HOST` set. Volumes are untouched. After a rollback Prometheus scrapes again and series lose the remote-write labels (`server`, `service_name`, ...); the legacy `stack`/`service` log labels are kept in both directions. Detect a failure fast with `up` in Grafana, the provisioned dashboards, and Loki ingestion (`sum(rate({server="ovh-prod-1"}[1m]))`).

`obs_query` stays after a rollback (`docker stack deploy` does not prune networks; harmless). During a deploy Alloy may get 404s from Prometheus until the receiver flag is live, so a few samples can be lost. The Loki `service_name` of the Traefik access log changes from `traefik` to `traefik_traefik`, which matters for the Loki dashboard variable.

Deploy order for the admin edge change: traefik-base first (it creates `traefik_admin_edge`), then this stack. Rolling back this stack puts Grafana and Dozzle back on `traefik_traefik_proxy` (and re-exposes the header-forgery issue); rolling back traefik-base afterwards is only possible once nothing uses `traefik_admin_edge` (`docker stack deploy` never prunes it, so leaving it is harmless).
