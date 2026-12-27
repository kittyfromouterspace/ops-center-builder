#!/bin/sh
# Platform start script for static sites (B-5432). The build writes it to
# bin/<release> when the site ships no start script of its own. The host runs
# `bin/<release> daemon` and `bin/<release> stop` and watches /run/app.pid.
#
# It serves /opt/app with nginx: /health answers "ok", folders are not
# listed, and bin/ and dot files (.fusebox-packages, .opscenter/) are not
# served. It also reports to the control plane, which counts the site as
# running only once something inside the machine does: every 30 seconds
# (every 3 until nginx is up) it asks the page's own /health and, only when
# nginx answers, sends the heartbeat. A dead nginx sends nothing.

# Ends the heartbeat loop and the sleep it is waiting in.
stop_heartbeat() {
  if [ -f /run/app-heartbeat.pid ]; then
    hb="$(cat /run/app-heartbeat.pid)"
    kill "$hb" $(pgrep -P "$hb") 2>/dev/null
    rm -f /run/app-heartbeat.pid
  fi
}

case "$1" in
  daemon)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    port="${PORT:-8080}"
    cat > /run/app-nginx.conf <<CONF
worker_processes 1;
user nginx;
pid /run/app.pid;
error_log /var/log/app.log warn;

events { worker_connections 512; }

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    charset utf-8;
    sendfile on;
    server_tokens off;
    autoindex off;
    access_log off;

    server {
        listen 0.0.0.0:$port default_server;
        root /opt/app;
        index index.html;
        absolute_redirect off;

        add_header X-Content-Type-Options "nosniff" always;

        location = /health { default_type text/plain; return 200 "ok\n"; }
        location ^~ /bin/ { return 404; }
        location ~ /\. { return 404; }
        location / { try_files \$uri \$uri/index.html =404; }
    }
}
CONF

    stop_heartbeat
    if [ -n "$HEARTBEAT_ENDPOINT" ] && [ -n "$HEARTBEAT_TOKEN" ]; then
      (
        host="$(hostname)"
        body="{\"project_slug\":\"${HEARTBEAT_PROJECT_SLUG}\",\"server_name\":\"${SERVER_NAME:-$host}\",\"vm_name\":\"${VM_NAME:-$host}\",\"placement_name\":\"${PLACEMENT_NAME:-default}\",\"health\":\"ok\",\"draining\":false}"
        while :; do
          if curl -fs -m 2 -o /dev/null "http://127.0.0.1:$port/health"; then
            curl -fs -m 10 -o /dev/null -X POST \
              -H "Authorization: Bearer $HEARTBEAT_TOKEN" \
              -H "Content-Type: application/json" \
              --data "$body" "$HEARTBEAT_ENDPOINT"
            sleep 30
          else
            sleep 3
          fi
        done
      ) </dev/null >/dev/null 2>&1 &
      echo $! > /run/app-heartbeat.pid
    fi

    exec nginx -c /run/app-nginx.conf
    ;;
  stop)
    stop_heartbeat
    [ -f /run/app.pid ] && kill -QUIT "$(cat /run/app.pid)" 2>/dev/null
    exit 0
    ;;
  *)
    echo "usage: $0 daemon|stop" >&2
    exit 2
    ;;
esac
