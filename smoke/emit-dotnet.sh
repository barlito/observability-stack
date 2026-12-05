#!/bin/sh
# Serilog-style lines with a stack trace: the stack must stay attached to its [ERR] line.
while true; do
	echo '[2026-12-05 10:00:00.123 +00:00] [INF] [1] Emby.Server.Implementations.ApplicationHost: started'
	echo '[2026-12-05 10:00:01.123 +00:00] [ERR] [7] Jellyfin.Api.Middleware.ExceptionMiddleware: Error processing request'
	echo 'System.InvalidOperationException: Sequence contains no elements'
	echo '   at System.Linq.ThrowHelper.ThrowNoElementsException()'
	echo '   at Jellyfin.Api.Controllers.ItemsController.GetItems()'
	echo '[2026-12-05 10:00:02.123 +00:00] [WRN] [7] Jellyfin.Api.Auth: slow login'
	sleep 5
done
