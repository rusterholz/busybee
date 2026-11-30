#!/usr/bin/env bash
# Start a local Zeebe broker (embedded gateway, gRPC on localhost:26500) as a
# plain Java process, without Docker. Idempotent: if it is already running and
# ready, exits 0 immediately. Downloads the distribution from Maven Central if
# it is missing. See README.md next to this script.
set -euo pipefail

ZEEBE_VERSION="${ZEEBE_VERSION:-8.10.9}"
ZEEBE_HOME="${ZEEBE_HOME:-/tmp/claude-0/-home-user-busybee/0dcf41fe-c8df-5cd1-be81-f3bd0f1da262/scratchpad/zeebe}"
GRPC_PORT=26500
MGMT_PORT=9600
STARTUP_TIMEOUT="${STARTUP_TIMEOUT:-180}"

DIST_DIR="$ZEEBE_HOME/dist/camunda-zeebe-$ZEEBE_VERSION"
TARBALL="$ZEEBE_HOME/download/camunda-zeebe-$ZEEBE_VERSION.tar.gz"
URL="https://repo1.maven.org/maven2/io/camunda/camunda-zeebe/$ZEEBE_VERSION/camunda-zeebe-$ZEEBE_VERSION.tar.gz"
PID_FILE="$ZEEBE_HOME/zeebe.pid"
LOG_DIR="$ZEEBE_HOME/logs"
DATA_DIR="$ZEEBE_HOME/data"

port_open() { (echo > "/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
ready() {
  port_open "$GRPC_PORT" &&
    [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$MGMT_PORT/actuator/health/readiness")" = "200" ]
}
running() { [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; }

if ready; then
  echo "Zeebe already running and ready on localhost:$GRPC_PORT"
  exit 0
fi

if ! running && port_open "$GRPC_PORT"; then
  echo "Port $GRPC_PORT is in use by another process; refusing to start" >&2
  exit 1
fi

if ! running; then
  if [ ! -x "$DIST_DIR/bin/broker" ]; then
    mkdir -p "$ZEEBE_HOME/download" "$ZEEBE_HOME/dist"
    if [ ! -f "$TARBALL" ]; then
      echo "Downloading $URL"
      curl -sSfL -o "$TARBALL.part" "$URL"
      curl -sSfL -o "$TARBALL.sha1" "$URL.sha1"
      echo "$(cat "$TARBALL.sha1")  $TARBALL.part" | sha1sum -c --quiet
      mv "$TARBALL.part" "$TARBALL"
    fi
    echo "Extracting to $ZEEBE_HOME/dist"
    tar -xzf "$TARBALL" -C "$ZEEBE_HOME/dist"
  fi

  mkdir -p "$LOG_DIR" "$DATA_DIR"
  echo "Starting Zeebe $ZEEBE_VERSION (log: $LOG_DIR/zeebe.out)"
  # bin/broker = StandaloneBroker (profiles broker,standalone): broker plus
  # embedded gRPC gateway, no Operate/Tasklist webapps. bin/camunda fails to
  # boot with secondary storage "none" (webapp beans need it).
  (
    cd "$ZEEBE_HOME"
    export CAMUNDA_DATA_SECONDARYSTORAGE_TYPE=none
    export CAMUNDA_SECURITY_AUTHENTICATION_UNPROTECTEDAPI=true
    export CAMUNDA_SECURITY_AUTHORIZATIONS_ENABLED=false
    export CAMUNDA_MULTITENANCY_ENABLED="${MULTITENANCY_ENABLED:-false}"
    export CAMUNDA_DATA_PRIMARYSTORAGE_DIRECTORY="$DATA_DIR"
    export JAVA_OPTS="${JAVA_OPTS:--Xms512m -Xmx1g}"
    nohup setsid "$DIST_DIR/bin/broker" >> "$LOG_DIR/zeebe.out" 2>&1 < /dev/null &
    echo $! > "$PID_FILE"
  )
fi

start=$(date +%s)
until ready; do
  if ! running; then
    echo "Zeebe process exited; last log lines:" >&2
    tail -n 30 "$LOG_DIR/zeebe.out" >&2
    exit 1
  fi
  if [ $(( $(date +%s) - start )) -ge "$STARTUP_TIMEOUT" ]; then
    echo "Timed out after ${STARTUP_TIMEOUT}s waiting for Zeebe readiness" >&2
    exit 1
  fi
  sleep 1
done
echo "Zeebe $ZEEBE_VERSION ready on localhost:$GRPC_PORT (pid $(cat "$PID_FILE"), waited $(( $(date +%s) - start ))s)"
