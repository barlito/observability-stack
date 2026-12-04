#!/bin/sh
set -eu
apk add --no-cache -q curl jq busybox-extras

fail() { echo "FAIL: $1"; exit 1; }
pass() { echo "PASS: $1"; }

rules=8

# Mock Discord endpoint: a CGI that keeps the method, path and body of every request.
mkdir -p /hook /www/cgi-bin
cat > /www/cgi-bin/hook <<'CGI'
#!/bin/sh
{ echo "$REQUEST_METHOD $SCRIPT_NAME"; cat; } > /hook/req.$$
printf 'Status: 204 No Content\r\n\r\n'
CGI
chmod +x /www/cgi-bin/hook
httpd -p 8080 -h /www

api() { curl -sf -u admin:adminpw "http://$1:3000$2"; }

retry() {
	desc=$1; shift
	for _ in $(seq 1 90); do
		if "$@" >/dev/null 2>&1; then pass "$desc"; return 0; fi
		sleep 2
	done
	fail "$desc"
}

for g in grafana-hook grafana-placeholder; do
	retry "$g is healthy" api $g /api/health
	retry "$g provisioned the contact point" sh -c "curl -sf -u admin:adminpw http://$g:3000/api/v1/provisioning/contact-points | jq -e 'length == 1 and .[0].name == \"discord\"'"

	n=$(api $g /api/v1/provisioning/alert-rules | jq length)
	[ "$n" = "$rules" ] || fail "$g loaded $n rules, expected $rules"
	pass "$g loaded $rules alert rules"

	api $g /api/v1/provisioning/policies | jq -e '.receiver == "discord" and .group_by == ["alertname","service_name"] and .repeat_interval == "4h"' >/dev/null \
		|| fail "$g notification policy"
	pass "$g notification policy"
done

all_ok() {
	api $1 /api/prometheus/grafana/api/v1/rules | jq -e --argjson n $rules \
		'[.data.groups[].rules[]] | length == $n and all(.health == "ok" and (.lastEvaluation | startswith("0001") | not))'
}
for g in grafana-hook grafana-placeholder; do
	retry "$g evaluates every rule against Prometheus without error" all_ok $g
done

# The URL is stored as a secure setting: no API answer may carry it in clear.
for path in /api/v1/provisioning/contact-points /api/v1/provisioning/contact-points/export /api/alertmanager/grafana/config/api/v1/alerts \
	/apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers; do
	out=$(api grafana-hook "$path")
	echo "$out" | grep -q 'tester:8080' && fail "webhook URL readable in clear on $path"
done
api grafana-hook /api/v1/provisioning/contact-points | jq -e '.[0].settings.url == "[REDACTED]"' >/dev/null || fail "url not redacted"
pass "webhook URL is not readable in clear through the API"

# The provisioned URL really comes from the secret file: a test notification reaches the mock.
rec=$(api grafana-hook /apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers | jq -c '.items[0]')
name=$(echo "$rec" | jq -r .metadata.name)
body=$(echo "$rec" | jq -c '{integration: .spec.integrations[0]}')
curl -s -u admin:adminpw -X POST -H 'Content-Type: application/json' \
	"http://grafana-hook:3000/apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers/$name/test" -d "$body" >/dev/null || true
retry "test notification reaches the URL read from the secret" sh -c 'grep -qs "^POST /cgi-bin/hook" /hook/req.*'

# With the placeholder the same test fails cleanly, Grafana stays up.
rec=$(api grafana-placeholder /apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers | jq -c '.items[0]')
name=$(echo "$rec" | jq -r .metadata.name)
res=$(curl -s -u admin:adminpw -X POST -H 'Content-Type: application/json' \
	"http://grafana-placeholder:3000/apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers/$name/test" -d "$(echo "$rec" | jq -c '{integration: .spec.integrations[0]}')")
echo "$res" | jq -e '.status == "failure"' >/dev/null || fail "placeholder notification should fail: $res"
api grafana-placeholder /api/health >/dev/null || fail "grafana-placeholder died"
pass "placeholder URL: notification fails, Grafana keeps running"

echo "ALL ALERT CHECKS PASSED"
