#!/bin/sh
# One sample per log format, repeated; the tester checks the level Loki stores for each.
while true; do
	esc=$(printf '\033')
	echo '{"message":"boom","context":{},"level":400,"level_name":"ERROR","channel":"request","datetime":"2026-12-05T10:00:00+00:00"}'
	echo '{"level":"warn","ts":1764928800.1,"logger":"http.log","msg":"slow upstream"}'
	echo '[2026-12-05T10:00:00.123456+00:00] request.CRITICAL: Uncaught PHP Exception RuntimeException {"x":1}'
	echo '[2026-12-05T10:00:00.123456+00:00] php.INFO: User Deprecated: foo'
	echo "2026/12/05 10:00:00.123 ${esc}[34mINFO${esc}[0m	http.handlers	served ${esc}[1mstatic${esc}[0m"
	echo "2026/12/05 10:00:01.123 ${esc}[31mERROR${esc}[0m	http.log.error	dial tcp: refused"
	echo '2026-12-05 10:00:00.000 UTC [1] LOG:  database system is ready to accept connections'
	echo '2026-12-05 10:00:00.000 UTC [88] FATAL:  role "root" does not exist'
	echo '2026-12-05 10:00:00.000 UTC [88] PANIC:  could not write to file'
	echo 'ts=2026-12-05T10:00:00Z level=warn msg="could not transfer logs" component=tailer'
	echo '2026-12-05 10:00:00.123456+00:00 [info] <0.1.0> accepting AMQP connection'
	echo 'plain line without any level'
	sleep 2
done
