#!/usr/bin/env bash
set -euo pipefail

mkdir -p \
  traefik \
  otel \
  loki \
  grafana/provisioning/datasources \
  grafana/provisioning/dashboards \
  grafana/provisioning/alerting

cat <<'EOF' > docker-compose.yml
services:
  traefik:
    image: traefik:v3.2
    container_name: traefik
    restart: unless-stopped
    command:
      - "--configFile=/etc/traefik/traefik.yml"
    ports:
      - "80:80"
      - "8080:8080"
    volumes:
      - ./traefik/traefik.yml:/etc/traefik/traefik.yml:ro
      - ./traefik/dynamic.yml:/etc/traefik/dynamic.yml:ro
      - traefik_logs:/var/log/traefik
    networks:
      - app_net
    depends_on:
      - keycloak
      - frontend
      - orders-api
      - users-api

  keycloak:
    image: quay.io/keycloak/keycloak:26.0
    container_name: keycloak
    restart: unless-stopped
    command:
      - start-dev
      - --http-relative-path=/auth
      - --log-format=json
      - --log-file=/var/log/keycloak/keycloak.log
      - --event-metrics-user-enabled=true
      - --event-metrics-admin-enabled=true
    environment:
      KC_BOOTSTRAP_ADMIN_USERNAME: admin
      KC_BOOTSTRAP_ADMIN_PASSWORD: change_me_admin_pass
      KC_PROXY_HEADERS: xforwarded
      KC_HTTP_ENABLED: "true"
    ports:
      - "8180:8080"
    volumes:
      - keycloak_logs:/var/log/keycloak
    networks:
      - app_net

  frontend:
    image: nginx:alpine
    container_name: frontend
    restart: unless-stopped
    networks:
      - app_net

  orders-api:
    image: hashicorp/http-echo:0.2.3
    container_name: orders-api
    restart: unless-stopped
    command: ["-listen=:8081", "-text={\"service\":\"orders-api\",\"status\":\"ok\"}"]
    networks:
      - app_net

  users-api:
    image: hashicorp/http-echo:0.2.3
    container_name: users-api
    restart: unless-stopped
    command: ["-listen=:8082", "-text={\"service\":\"users-api\",\"status\":\"ok\"}"]
    networks:
      - app_net

  otel-collector:
    image: otel/opentelemetry-collector-contrib:0.114.0
    container_name: otel-collector
    restart: unless-stopped
    command: ["--config=/etc/otelcol-contrib/config.yaml"]
    volumes:
      - ./otel/otel-collector-config.yaml:/etc/otelcol-contrib/config.yaml:ro
      - traefik_logs:/var/log/traefik:ro
      - keycloak_logs:/var/log/keycloak:ro
      - otel_data:/var/lib/otelcol
    networks:
      - app_net
    depends_on:
      - loki

  loki:
    image: grafana/loki:3.2.1
    container_name: loki
    restart: unless-stopped
    command: ["-config.file=/etc/loki/local-config.yaml"]
    ports:
      - "3100:3100"
    volumes:
      - ./loki/loki-config.yaml:/etc/loki/local-config.yaml:ro
      - loki_data:/loki
    networks:
      - app_net

  grafana:
    image: grafana/grafana:11.3.1
    container_name: grafana
    restart: unless-stopped
    ports:
      - "3000:3000"
    environment:
      GF_SECURITY_ADMIN_USER: admin
      GF_SECURITY_ADMIN_PASSWORD: change_me_grafana_pass
      GF_AUTH_ANONYMOUS_ENABLED: "false"
    volumes:
      - grafana_data:/var/lib/grafana
      - ./grafana/provisioning/datasources:/etc/grafana/provisioning/datasources:ro
      - ./grafana/provisioning/dashboards:/etc/grafana/provisioning/dashboards:ro
      - ./grafana/provisioning/alerting:/etc/grafana/provisioning/alerting:ro
    networks:
      - app_net
    depends_on:
      - loki

volumes:
  traefik_logs:
  keycloak_logs:
  otel_data:
  loki_data:
  grafana_data:

networks:
  app_net:
    driver: bridge
EOF

cat <<'EOF' > traefik/traefik.yml
api:
  dashboard: true
  insecure: true

entryPoints:
  web:
    address: ":80"

providers:
  file:
    filename: /etc/traefik/dynamic.yml
    watch: true

experimental:
  plugins:
    jwt-claims:
      moduleName: "github.com/traefik-plugins/jwt-claims"
      version: "v0.1.0"

accessLog:
  filePath: "/var/log/traefik/access.log"
  format: json
  fields:
    headers:
      names:
        X-Request-Id: keep
        X-Auth-Sub: keep
        X-Auth-User: keep
      defaultMode: drop
EOF

cat <<'EOF' > traefik/dynamic.yml
http:
  routers:
    frontend:
      rule: "Host(`localhost`) && PathPrefix(`/`)"
      entryPoints:
        - web
      service: frontend-svc
      priority: 10
      middlewares:
        - security-headers

    keycloak:
      rule: "Host(`localhost`) && PathPrefix(`/auth`)"
      entryPoints:
        - web
      service: keycloak-svc
      priority: 50
      middlewares:
        - security-headers

    backend-orders:
      rule: "Host(`localhost`) && PathPrefix(`/api/orders`)"
      entryPoints:
        - web
      service: orders-api-svc
      priority: 100
      middlewares:
        - security-headers
        - extract-jwt-claims
        - rate-limit-api

    backend-users:
      rule: "Host(`localhost`) && PathPrefix(`/api/users`)"
      entryPoints:
        - web
      service: users-api-svc
      priority: 100
      middlewares:
        - security-headers
        - extract-jwt-claims
        - rate-limit-api

  middlewares:
    extract-jwt-claims:
      plugin:
        jwt-claims:
          claims:
            - name: "sub"
              header: "X-Auth-Sub"
            - name: "preferred_username"
              header: "X-Auth-User"

    security-headers:
      headers:
        frameDeny: true
        contentTypeNosniff: true
        referrerPolicy: "strict-origin-when-cross-origin"

    rate-limit-api:
      rateLimit:
        average: 100
        burst: 200

  services:
    frontend-svc:
      loadBalancer:
        servers:
          - url: "http://frontend:80"

    keycloak-svc:
      loadBalancer:
        servers:
          - url: "http://keycloak:8080"

    orders-api-svc:
      loadBalancer:
        servers:
          - url: "http://orders-api:8081"

    users-api-svc:
      loadBalancer:
        servers:
          - url: "http://users-api:8082"
EOF

cat <<'EOF' > otel/otel-collector-config.yaml
receivers:
  filelog/traefik:
    include:
      - /var/log/traefik/access.log
    start_at: end
    storage: file_storage
    operators:
      - type: json_parser
        parse_from: body
        on_error: send
      - type: move
        from: attributes["request.method"]
        to: attributes["http_method"]
        if: 'attributes["request.method"] != nil'
      - type: move
        from: attributes["DownstreamStatus"]
        to: attributes["status_code"]
        if: 'attributes["DownstreamStatus"] != nil'

  filelog/keycloak:
    include:
      - /var/log/keycloak/keycloak.log
    start_at: end
    storage: file_storage
    operators:
      - type: json_parser
        parse_from: body
        on_error: send
      - type: add
        field: attributes["log_source"]
        value: "keycloak"

extensions:
  file_storage:
    directory: /var/lib/otelcol/filelog

processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 512
    spike_limit_mib: 128

  filter/keycloak_events:
    error_mode: ignore
    logs:
      include:
        match_type: regexp
        bodies:
          - '(?i)org\.keycloak\.events'
          - '(?i)"type"\s*:\s*"(LOGIN|LOGIN_ERROR|LOGOUT|LOGOUT_ERROR|REGISTER|REGISTER_ERROR|REFRESH_TOKEN|REFRESH_TOKEN_ERROR)"'
          - '(?i)"operationType"\s*:\s*"(CREATE|UPDATE|DELETE|ACTION)"'

  batch:
    send_batch_size: 200
    timeout: 2s

exporters:
  loki:
    endpoint: "http://loki:3100/loki/api/v1/push"
    default_labels_enabled:
      exporter: false
      job: true
    labels:
      attributes:
        http_method: "method"
        status_code: "status"
        log_source: "source"
      resource:
        service.name: "service"

service:
  extensions: [file_storage]
  pipelines:
    logs/traefik_audit:
      receivers: [filelog/traefik]
      processors: [memory_limiter, batch]
      exporters: [loki]

    logs/keycloak_audit:
      receivers: [filelog/keycloak]
      processors: [memory_limiter, filter/keycloak_events, batch]
      exporters: [loki]
EOF

cat <<'EOF' > loki/loki-config.yaml
auth_enabled: false

server:
  http_listen_port: 3100

common:
  ring:
    instance_addr: 127.0.0.1
    kvstore:
      store: inmemory
  replication_factor: 1
  path_prefix: /loki

schema_config:
  configs:
    - from: 2024-01-01
      store: tsdb
      object_store: filesystem
      schema: v13
      index:
        prefix: index_
        period: 24h

storage_config:
  filesystem:
    directory: /loki/chunks

limits_config:
  reject_old_samples: true
  reject_old_samples_max_age: 168h
  allow_structured_metadata: true
EOF

cat <<'EOF' > grafana/provisioning/datasources/loki.yml
apiVersion: 1

datasources:
  - name: Loki
    type: loki
    access: proxy
    url: http://loki:3100
    isDefault: true
    editable: true
EOF

cat <<'EOF' > grafana/provisioning/dashboards/dashboards.yml
apiVersion: 1

providers:
  - name: "Audit Dashboards"
    orgId: 1
    folder: "Audit"
    type: file
    disableDeletion: false
    editable: true
    options:
      path: /etc/grafana/provisioning/dashboards
EOF

cat <<'EOF' > grafana/provisioning/alerting/audit-alerts.yml
apiVersion: 1

groups:
  - orgId: 1
    name: audit-security-alerts
    folder: Audit
    interval: 1m
    rules:
      - uid: alert-keycloak-login-errors
        title: High Keycloak Login Errors
        condition: C
        for: 1m
        noDataState: OK
        execErrState: Alerting
        annotations:
          summary: "تعداد خطاهای ورود در Keycloak از حد مجاز فراتر رفت"
        labels:
          severity: warning
        data:
          - refId: A
            relativeTimeRange:
              from: 300
              to: 0
            datasourceUid: loki
            model:
              expr: 'sum(count_over_time({job="filelog/keycloak"} |~ "(?i)LOGIN_ERROR" [5m]))'
              queryType: range
              refId: A
          - refId: B
            datasourceUid: __expr__
            model:
              type: reduce
              expression: A
              reducer: last
              refId: B
          - refId: C
            datasourceUid: __expr__
            model:
              type: threshold
              expression: B
              conditions:
                - evaluator:
                    type: gt
                    params: [5]
              refId: C

      - uid: alert-traefik-auth-failures
        title: High Traefik 401/403 Responses
        condition: C
        for: 1m
        noDataState: OK
        execErrState: Alerting
        annotations:
          summary: "افزایش درخواست‌های غیرمجاز (401/403) در Traefik"
        labels:
          severity: warning
        data:
          - refId: A
            relativeTimeRange:
              from: 300
              to: 0
            datasourceUid: loki
            model:
              expr: 'sum(count_over_time({job="filelog/traefik", status=~"401|403"} [5m]))'
              queryType: range
              refId: A
          - refId: B
            datasourceUid: __expr__
            model:
              type: reduce
              expression: A
              reducer: last
              refId: B
          - refId: C
            datasourceUid: __expr__
            model:
              type: threshold
              expression: B
              conditions:
                - evaluator:
                    type: gt
                    params: [10]
              refId: C

      - uid: alert-traefik-delete-actions
        title: Sensitive DELETE Request Detected
        condition: C
        for: 0s
        noDataState: OK
        execErrState: Alerting
        annotations:
          summary: "درخواست DELETE روی مسیرهای API ثبت شد"
        labels:
          severity: info
        data:
          - refId: A
            relativeTimeRange:
              from: 300
              to: 0
            datasourceUid: loki
            model:
              expr: 'sum(count_over_time({job="filelog/traefik", method="DELETE"} | json | RequestPath=~"/api/.*" [5m]))'
              queryType: range
              refId: A
          - refId: B
            datasourceUid: __expr__
            model:
              type: reduce
              expression: A
              reducer: last
              refId: B
          - refId: C
            datasourceUid: __expr__
            model:
              type: threshold
              expression: B
              conditions:
                - evaluator:
                    type: gt
                    params: [0]
              refId: C
EOF

cat <<'EOF' > grafana/provisioning/dashboards/audit-traefik-keycloak.json
{
  "title": "Audit Trail - Traefik & Keycloak",
  "uid": "audit-traefik-keycloak",
  "timezone": "browser",
  "schemaVersion": 39,
  "version": 3,
  "refresh": "10s",
  "tags": ["audit", "traefik", "keycloak", "loki"],
  "templating": {
    "list": [
      {
        "name": "search",
        "label": "جستجو (User / Sub / Regex)",
        "type": "textbox",
        "query": "",
        "current": { "text": "", "value": "" },
        "hide": 0
      },
      {
        "name": "status",
        "label": "Traefik Status",
        "type": "custom",
        "query": "All : .*, 200 : 200, 401 : 401, 403 : 403, 404 : 404, 500 : 500",
        "current": { "text": "All", "value": ".*" },
        "hide": 0
      },
      {
        "name": "traefik_method",
        "label": "Traefik Method",
        "type": "custom",
        "query": "All : .*, GET : GET, POST : POST, PUT : PUT, PATCH : PATCH, DELETE : DELETE",
        "current": { "text": "All", "value": ".*" },
        "hide": 0
      }
    ]
  },
  "panels": [
    {
      "id": 1,
      "title": "Traefik Requests by Status",
      "type": "timeseries",
      "gridPos": { "h": 7, "w": 12, "x": 0, "y": 0 },
      "datasource": { "type": "loki", "uid": "loki" },
      "targets": [
        {
          "refId": "A",
          "expr": "sum by (status) (count_over_time({job=\"filelog/traefik\", status=~\"$status\", method=~\"$traefik_method\"} |~ \"$search\" [$__rate_interval]))",
          "legendFormat": "{{status}}"
        }
      ]
    },
    {
      "id": 2,
      "title": "Keycloak Auth & Admin Events Rate",
      "type": "timeseries",
      "gridPos": { "h": 7, "w": 12, "x": 12, "y": 0 },
      "datasource": { "type": "loki", "uid": "loki" },
      "targets": [
        {
          "refId": "A",
          "expr": "sum(count_over_time({job=\"filelog/keycloak\"} |~ \"(?i)(LOGIN|LOGIN_ERROR|LOGOUT|CREATE|UPDATE|DELETE|ACTION)\" |~ \"$search\" [$__rate_interval]))",
          "legendFormat": "Keycloak Events"
        }
      ]
    },
    {
      "id": 5,
      "title": "Unified Audit Timeline (Keycloak + Traefik Correlation)",
      "type": "logs",
      "gridPos": { "h": 9, "w": 24, "x": 0, "y": 7 },
      "datasource": { "type": "loki", "uid": "loki" },
      "options": {
        "showTime": true,
        "showLabels": true,
        "wrapLogMessage": true,
        "enableLogDetails": true
      },
      "targets": [
        {
          "refId": "A",
          "expr": "{job=~\"filelog/(traefik|keycloak)\"} | json | line_format \"[{{.job}}] {{if eq .job \\\"filelog/traefik\\\"}}user={{or .request_X_Auth_User .request_header_X_Auth_User \\\"anon\\\"}} | sub={{or .request_X_Auth_Sub .request_header_X_Auth_Sub \\\"-\\\"}} | {{.RequestMethod}} {{.RequestPath}} -> {{.DownstreamStatus}}{{else}}{{.message}}{{end}}\" |~ \"$search\""
        }
      ]
    },
    {
      "id": 3,
      "title": "Traefik Formatted User Access Logs",
      "type": "logs",
      "gridPos": { "h": 9, "w": 12, "x": 0, "y": 16 },
      "datasource": { "type": "loki", "uid": "loki" },
      "options": {
        "showTime": true,
        "showLabels": false,
        "wrapLogMessage": true,
        "enableLogDetails": true
      },
      "targets": [
        {
          "refId": "A",
          "expr": "{job=\"filelog/traefik\", status=~\"$status\", method=~\"$traefik_method\"} | json | line_format \"user={{or .request_X_Auth_User .request_header_X_Auth_User \\\"anonymous\\\"}} | sub={{or .request_X_Auth_Sub .request_header_X_Auth_Sub \\\"-\\\"}} | {{.RequestMethod}} {{.RequestPath}} -> {{.DownstreamStatus}}\" |~ \"$search\""
        }
      ]
    },
    {
      "id": 4,
      "title": "Keycloak Login & Admin Events",
      "type": "logs",
      "gridPos": { "h": 9, "w": 12, "x": 12, "y": 16 },
      "datasource": { "type": "loki", "uid": "loki" },
      "options": {
        "showTime": true,
        "showLabels": false,
        "wrapLogMessage": true,
        "enableLogDetails": true
      },
      "targets": [
        {
          "refId": "A",
          "expr": "{job=\"filelog/keycloak\"} | json |~ \"(?i)(LOGIN|LOGIN_ERROR|LOGOUT|CREATE|UPDATE|DELETE|ACTION)\" |~ \"$search\""
        }
      ]
    }
  ]
}
EOF

echo "All stack, dashboard, and alerting files generated successfully."
