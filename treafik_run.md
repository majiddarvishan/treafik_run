# AI Agent Implementation Context: Infrastructure Audit & Observability Stack (`treafik_run`)

## Objective
Implement and update a local-first, audit-ready observability and identity stack inside the `treafik_run` repository (`https://github.com/majiddarvishan/treafik_run.git`) using **Traefik**, **Keycloak**, **OpenTelemetry Collector**, **Grafana Loki**, and **Grafana**.

Core design constraints:
- **Zero backend code instrumentation:** Do not require changes to application/backend code for request auditing or identity extraction.
- **Local-first HTTP configuration:** Optimize for local testing over HTTP (`localhost`) without Let's Encrypt ACME challenges or forced HTTP-to-HTTPS redirects.
- **Scope exclusions:** Do **not** add a `POST /audit-ingest` endpoint or frontend ingestion route.

---

## Repository Structure to Create / Update
```text
treafik_run/
├── setup_stack.sh
├── docker-compose.yml
├── traefik/
│   ├── traefik.yml
│   └── dynamic.yml
├── otel/
│   └── otel-collector-config.yaml
├── loki/
│   └── loki-config.yaml
└── grafana/
    └── provisioning/
        ├── datasources/
        │   └── loki.yml
        ├── dashboards/
        │   ├── dashboards.yml
        │   └── audit-traefik-keycloak.json
        └── alerting/
            └── audit-alerts.yml
```

---

## Component & Configuration Requirements

### 1. `docker-compose.yml`
Define services on a shared bridge network (`app_net`) with persistent named volumes (`traefik_logs`, `keycloak_logs`, `otel_data`, `loki_data`, `grafana_data`):
- **`traefik` (`traefik:v3.2`):** Expose `80:80` and `8080:8080`; mount `./traefik/traefik.yml`, `./traefik/dynamic.yml`, and `traefik_logs:/var/log/traefik`.
- **`keycloak` (`quay.io/keycloak/keycloak:26.0`):** Run `start-dev` with `--http-relative-path=/auth`, `--log-format=json`, `--log-file=/var/log/keycloak/keycloak.log`, `--event-metrics-user-enabled=true`, `--event-metrics-admin-enabled=true`; configure `KC_BOOTSTRAP_ADMIN_USERNAME`, `KC_BOOTSTRAP_ADMIN_PASSWORD`, `KC_PROXY_HEADERS=xforwarded`, `KC_HTTP_ENABLED="true"`; expose `8180:8080`; mount `keycloak_logs:/var/log/keycloak`.
- **Sample upstream services (`frontend`, `orders-api`, `users-api`):** Lightweight placeholders (`nginx:alpine` and `hashicorp/http-echo:0.2.3`) structured so real microservices can replace them easily.
- **`otel-collector` (`otel/opentelemetry-collector-contrib:0.114.0`):** Mount `./otel/otel-collector-config.yaml`, `traefik_logs:/var/log/traefik:ro`, `keycloak_logs:/var/log/keycloak:ro`, and `otel_data:/var/lib/otelcol`; depend on `loki`.
- **`loki` (`grafana/loki:3.2.1`):** Expose `3100:3100`; mount `./loki/loki-config.yaml` and `loki_data:/loki`.
- **`grafana` (`grafana/grafana:11.3.1`):** Expose `3000:3000`; configure admin credentials; mount `grafana_data:/var/lib/grafana` and provisioning directories for `datasources`, `dashboards`, and `alerting`; depend on `loki`.

### 2. Traefik Configuration (`traefik/traefik.yml` & `traefik/dynamic.yml`)
- Enable API dashboard (`insecure: true` for local dev) and `:80` (`web`) entrypoint without TLS/ACME resolvers.
- Configure JSON `accessLog` at `/var/log/traefik/access.log` keeping headers `X-Request-Id`, `X-Auth-Sub`, and `X-Auth-User` while dropping other headers by default.
- Configure `experimental.plugins.jwt-claims` (`github.com/traefik-plugins/jwt-claims`, `v0.1.0`) and define `extract-jwt-claims` middleware mapping JWT `sub` -> `X-Auth-Sub` and `preferred_username` -> `X-Auth-User`.
- Define routers for `Host(\`localhost\`)` across `/`, `/auth`, `/api/orders`, and `/api/users`, attaching `extract-jwt-claims` and `rateLimit` (`average: 100`, `burst: 200`) on API routes along with basic security headers.

### 3. OpenTelemetry Collector (`otel/otel-collector-config.yaml`)
- Configure `filelog/traefik` (`/var/log/traefik/access.log`) and `filelog/keycloak` (`/var/log/keycloak/keycloak.log`) receivers with `file_storage` extension and `json_parser` operators.
- Normalize Traefik method/status attributes and tag Keycloak logs with `log_source: "keycloak"`.
- Add `filter/keycloak_events` processor (`error_mode: ignore`) to retain Keycloak auth and admin lifecycle events (`LOGIN`, `LOGIN_ERROR`, `LOGOUT`, `LOGOUT_ERROR`, `REGISTER`, `REGISTER_ERROR`, `REFRESH_TOKEN`, `REFRESH_TOKEN_ERROR`, `CREATE`, `UPDATE`, `DELETE`, `ACTION`, `org.keycloak.events`) while dropping noisy routine logs.
- Use `memory_limiter` and `batch` processors, exporting to `http://loki:3100/loki/api/v1/push` with mapped labels (`method`, `status`, `source`, `service`).

### 4. Loki Configuration (`loki/loki-config.yaml`)
- Single-node local filesystem configuration on port `3100` (`auth_enabled: false`), `tsdb` + `schema: v13` from `2024-01-01`, `reject_old_samples: true`, `reject_old_samples_max_age: 168h`, and `allow_structured_metadata: true`.

### 5. Grafana Provisioning, Dashboard & Alerting
- **Datasource (`grafana/provisioning/datasources/loki.yml`):** Provision `Loki` (`uid: loki`, `url: http://loki:3100`, `isDefault: true`).
- **Dashboard (`grafana/provisioning/dashboards/dashboards.yml` & `audit-traefik-keycloak.json`):**
  - Template variables: `$search` (textbox), `$status` (`.*`, `200`, `401`, `403`, `404`, `500`), `$traefik_method` (`.*`, `GET`, `POST`, `PUT`, `PATCH`, `DELETE`).
  - Panels:
    1. `Traefik Requests by Status` (time series)
    2. `Keycloak Auth & Admin Events Rate` (time series)
    3. `Unified Audit Timeline (Keycloak + Traefik Correlation)` (logs panel combining `filelog/(traefik|keycloak)` with `| json` and `line_format` to correlate user identity, HTTP requests, and Keycloak events chronologically)
    4. `Traefik Formatted User Access Logs` (logs panel formatted as `user=... | sub=... | METHOD /path -> status`)
    5. `Keycloak Login & Admin Events` (logs panel filtering auth/admin events)
- **Alerting (`grafana/provisioning/alerting/audit-alerts.yml`):** Provision group `audit-security-alerts` under folder `Audit` with rules for:
  1. High Keycloak login errors (`LOGIN_ERROR` count over `5m` > `5`)
  2. High Traefik `401|403` responses (count over `5m` > `10`)
  3. Sensitive `DELETE` requests on `/api/.*` (count over `5m` > `0`)

### 6. Automation Script (`setup_stack.sh`)
Provide an executable bash script (`set -euo pipefail`) that creates all directories and writes all configuration, dashboard, and alerting files idempotently so the user can run `./setup_stack.sh` and `docker compose up -d` directly inside `treafik_run`.
