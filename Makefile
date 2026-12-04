stack_name=obs
smoke_project=obs-smoke
compose_smoke=docker compose -p $(smoke_project) -f docker-compose.smoke.yml
compose_alerts=docker compose -p obs-alerts -f docker-compose.alerts-test.yml

# Image of a service in compose file $$f, so tags are defined once per file.
image=$$(docker compose -f $$f config --images 2>/dev/null | grep '$(1)')

# Swarm secrets are immutable: the webhook URL lives in one named after a hash of its value.
# DISCORD_WEBHOOK_URL unset or empty gives a placeholder, so Grafana still starts (notifications then fail).
define discord_secret
DISCORD_WEBHOOK_SECRET_NAME=$$(printf %s "$${DISCORD_WEBHOOK_URL:-unset}" | scripts/ensure-secret.sh obs_discord_webhook)
endef

# Compose renders numeric `published` ports and secret `mode` as strings, which the stack schema rejects.
stack_sed=sed '/^name:/d; s/published: "\([0-9]*\)"/published: \1/g; s/mode: "\([0-9]*\)"/mode: \1/g'

.PHONY: deploy
deploy:
	docker compose pull || true
	$(discord_secret); export DISCORD_WEBHOOK_SECRET_NAME; \
	  docker compose config | $(stack_sed) | docker stack deploy -c - $(stack_name)

.PHONY: undeploy
undeploy:
	docker stack rm $(stack_name)

.PHONY: restart
restart:
	$(MAKE) undeploy
	sleep 5
	$(MAKE) deploy

# CONFIG_VERSION = hash of every config file, injected into the Swarm config
# names so a content change rolls out cleanly (see docker-compose-prod.yml).
CONFIG_VERSION := $(shell cat prometheus/prometheus.yml loki/loki.yml tempo/tempo.yml alloy/edge.alloy grafana/provisioning/datasources/datasources.yml grafana/provisioning/dashboards/dashboards.yml grafana/provisioning/alerting/alerting.yml grafana/provisioning/alerting/rules.yml grafana/dashboards/*.json | sha1sum | cut -c1-10)
export CONFIG_VERSION

.PHONY: deploy.prod
deploy.prod:
	docker compose -f docker-compose-prod.yml pull
	$(discord_secret); export DISCORD_WEBHOOK_SECRET_NAME; \
	  docker compose -f docker-compose-prod.yml config | $(stack_sed) | docker stack deploy --detach=false -c - $(stack_name)

.PHONY: restart.prod
restart.prod:
	$(MAKE) undeploy
	sleep 5
	$(MAKE) deploy.prod

.PHONY: logs
logs:
	docker service logs -f $(stack_name)_$(service)

.PHONY: validate
validate:
	@set -e; \
	for f in docker-compose.yaml docker-compose-prod.yml; do \
		echo "== $$f"; \
		out=$$(docker compose -f $$f config -q 2>&1) || { echo "$$out"; exit 1; }; \
		docker run --rm -v $(CURDIR)/alloy:/alloy $(call image,grafana/alloy) fmt /alloy/edge.alloy | diff -u alloy/edge.alloy -; \
	docker run --rm -e SERVER_NAME=x -e DEPLOY_ENV=x -e HOST_NAME=x -e LOKI_URL=http://x -e PROM_RW_URL=http://x -e OTLP_URL=x:4317 \
		-v $(CURDIR)/alloy:/alloy $(call image,grafana/alloy) validate /alloy/edge.alloy; \
	docker run --rm --entrypoint promtool -v $(CURDIR)/prometheus:/prometheus $(call image,prom/prometheus) check config /prometheus/prometheus.yml; \
	docker run --rm -v $(CURDIR)/loki:/etc/loki $(call image,grafana/loki) -config.file=/etc/loki/loki.yml -verify-config; \
	docker run --rm -v $(CURDIR)/tempo:/etc/tempo $(call image,grafana/tempo) -config.file=/etc/tempo/tempo.yml -config.verify=true; \
	done; \
	echo "validate: OK"

.PHONY: smoke
smoke:
	@$(compose_smoke) up -d --quiet-pull 2>&1 | grep -v 'level=warning'; \
	$(compose_smoke) run --rm tester; rc=$$?; \
	if [ $$rc -ne 0 ]; then $(compose_smoke) logs --tail 40 alloy loki tempo; fi; \
	$(compose_smoke) --profile test down --volumes 2>&1 | grep -v 'level=warning'; \
	exit $$rc

# Promtool unit tests of the rule expressions (extracted from the Grafana rules), then an
# isolated Grafana + Prometheus pair that loads the real provisioning files.
.PHONY: alerts.test
alerts.test:
	@set -e; \
	f=docker-compose.yaml; generated=tests/alerts/rules.generated.yml; \
	docker run --rm -v $(CURDIR)/grafana/provisioning/alerting:/a:ro alpine:3.24 sh -c 'apk add -q yq-go >/dev/null 2>&1 && yq "{\"groups\":[{\"name\":\"obs\",\"rules\":[.groups[].rules[] | {\"alert\": .title, \"expr\": \"(\" + .data[0].model.expr + \") > 0\", \"for\": .for}]}]}" /a/rules.yml' > $$generated; \
	docker run --rm --entrypoint promtool -v $(CURDIR)/tests/alerts:/t:ro $(call image,prom/prometheus) test rules /t/rules.test.yml || { rm -f $$generated; exit 1; }; \
	rm -f $$generated; \
	$(compose_alerts) up -d --quiet-pull 2>&1 | grep -v 'level=warning' || true; \
	rc=0; $(compose_alerts) run --rm --use-aliases tester || rc=$$?; \
	if [ $$rc -ne 0 ]; then $(compose_alerts) logs --tail 40 grafana-hook grafana-placeholder; fi; \
	$(compose_alerts) --profile test down --volumes 2>&1 | grep -v 'level=warning' || true; \
	exit $$rc
