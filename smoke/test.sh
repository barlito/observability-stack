#!/bin/sh
set -eu
apk add --no-cache -q curl jq

fail() { echo "FAIL: $1"; exit 1; }

# retry <description> <command...>: up to 90s
retry() {
	desc=$1; shift
	for _ in $(seq 1 45); do
		if "$@" >/dev/null 2>&1; then echo "PASS: $desc"; return 0; fi
		sleep 2
	done
	fail "$desc"
}

now=$(date +%s)
loki() { curl -sfG http://loki:3100/loki/api/v1/query_range --data-urlencode "query=$1" --data-urlencode "start=$((now - 600))000000000" --data-urlencode "limit=100"; }
prom() { curl -sfG http://prometheus:9090/api/v1/query --data-urlencode "query=$1"; }

wait_ready() {
	for _ in $(seq 1 60); do
		curl -sf http://loki:3100/ready >/dev/null && curl -sf http://prometheus:9090/-/ready >/dev/null && curl -sf http://tempo:3200/ready >/dev/null && return 0
		sleep 2
	done
	fail "backends ready"
}
wait_ready

trace_id=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
span_id=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')
t0=$(date +%s)
send_trace() {
	curl -sf -X POST http://otlp:4318/v1/traces -H 'Content-Type: application/json' -d "{
	\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"smoke-app\"}}]},
	\"scopeSpans\":[{\"spans\":[{\"traceId\":\"$trace_id\",\"spanId\":\"$span_id\",\"name\":\"GET /smoke\",\"kind\":2,
	\"startTimeUnixNano\":\"${t0}000000000\",\"endTimeUnixNano\":\"$((t0 + 1))000000000\"}]}]}]}"
}
retry "OTLP trace accepted on otlp:4318" send_trace

logs_ok() {
	loki '{server="local",service_namespace="obs-smoke",service_name="obs-smoke_log-emitter"}' \
		| jq -e '.data.result | length > 0'
}
retry "Loki has logs with server/service_namespace/service_name" logs_ok

lines=$(loki '{service_name="obs-smoke_log-emitter"}' | jq -r '.data.result[].values[][1]')
for secret in S3cretPw abcdef0123456789token hunter2hunter2 c2lnbmF0dXJl RedisPw99 EscJsonPw1 ConfirmPw77 EncPw55 dXNlcjpCYXNpY1B3; do
	echo "$lines" | grep -q "$secret" && fail "secret $secret not redacted"
done
echo "$lines" | grep -q 'postgres://app:\*\*\*@db' || fail "DSN redaction keeps scheme and user"
echo "$lines" | grep -q 'plain line without secrets' || fail "plain line untouched"
echo "PASS: secrets redacted (DSN with and without user, bearer, basic, password variants, JWT)"

# ---- Level detection (loki.process "levels") ----
# level_is <service> <line fragment> <level>: a line holding the fragment is stored with that detected_level
level_is() {
	loki "{service_name=\"obs-smoke_$1\"} |= \"$2\" | detected_level=\"$3\"" | jq -e '.data.result | length > 0'
}
retry "level: Monolog JSON level_name ERROR -> error" level_is level-emitter 'boom' error
retry "level: Caddy JSON level warn -> warn" level_is level-emitter 'slow upstream' warn
retry "level: Monolog text CRITICAL -> critical" level_is level-emitter 'request.CRITICAL' critical
retry "level: Monolog text INFO -> info" level_is level-emitter 'User Deprecated' info
retry "level: Caddy console INFO (ANSI) -> info" level_is level-emitter 'http.handlers' info
retry "level: Caddy console ERROR (ANSI) -> error" level_is level-emitter 'dial tcp' error
retry "level: Postgres LOG -> info" level_is level-emitter 'ready to accept' info
retry "level: Postgres FATAL -> fatal" level_is level-emitter 'does not exist' fatal
retry "level: Postgres PANIC -> fatal" level_is level-emitter 'could not write' fatal
retry "level: logfmt level=warn -> warn" level_is level-emitter 'could not transfer' warn
retry "level: RabbitMQ [info] -> info" level_is level-emitter 'accepting AMQP' info
retry "level: .NET [INF] -> info" level_is jellyfin 'started' info
retry "level: .NET [WRN] -> warn" level_is jellyfin 'slow login' warn

ansi=$(loki '{service_name=~"obs-smoke_(level-emitter|jellyfin)"}' | jq -r '.data.result[].values[][1]')
echo "$ansi" | grep -q 'http.handlers' || fail "Caddy line stored"
echo "$ansi" | grep -qE '\\u001b|\x1b' && fail "ANSI sequences left in stored lines"
echo "PASS: no ANSI sequences in stored lines"

# the stack trace stays in the [ERR] entry: one error entry, no trace/unknown entry for its stack lines
stack_joined() {
	loki '{service_name="obs-smoke_jellyfin"} |= "ExceptionMiddleware" | detected_level="error"' \
		| jq -e '[.data.result[].values[][1]] | map(select(contains("ThrowNoElementsException") and contains("ItemsController"))) | length > 0'
}
retry "level: .NET stack trace joined into a single error entry" stack_joined
stray=$(loki '{service_name="obs-smoke_jellyfin"} |= "   at "' | jq -r '[.data.result[].values[][1] | select(startswith("   at "))] | length')
[ "$stray" = 0 ] || fail "stack lines left as separate entries ($stray)"
echo "PASS: no orphan stack lines"

echo "$(loki '{service_name="obs-smoke_level-emitter"} |= "plain line without any level"' | jq -r '.data.result[0].stream.detected_level // "none"')" | grep -qE '^(unknown|none)$' || fail "line without level must stay unknown"
echo "PASS: line without level stays unknown"

# prom_has <query>: the instant query returns at least one series
prom_has() { prom "$1" | jq -e '.data.result | length > 0'; }

retry "Prometheus up{server=local,job=node-exporter} = 1" prom_has 'up{server="local",deployment_environment="development",host_name="smoke-host",job="node-exporter"} == 1'
retry "Prometheus up{server=local,job=integrations/self} = 1" prom_has 'up{server="local",job="integrations/self"} == 1'
retry "cAdvisor swarm labels mapped to canonical labels" \
	prom_has 'container_memory_working_set_bytes{server="local",service_namespace="carapp",service_name="carapp_php",container="carapp_php.1.abc"}'
retry "alert rule series carry server, host_name and service_name" \
	prom_has 'container_last_seen{server="local",host_name="smoke-host",service_name="carapp_php"} and container_start_time_seconds{server="local",host_name="smoke-host",service_name="carapp_php"}'
retry "cAdvisor compose labels mapped to canonical labels" \
	prom_has 'container_memory_working_set_bytes{server="local",service_namespace="proj",service_name="proj_web"}'

tempo_has_trace() {
	curl -sf "http://tempo:3200/api/traces/$trace_id" \
		| jq -e '[.. | .stringValue? // empty] | index("local") != null and index("smoke-host") != null'
}
retry "Tempo returns the trace with server.name and host.name added by Alloy" tempo_has_trace

retry "Tempo span metrics reach Prometheus" prom_has 'traces_spanmetrics_calls_total{service="smoke-app"}'

echo "ALL SMOKE CHECKS PASSED"
