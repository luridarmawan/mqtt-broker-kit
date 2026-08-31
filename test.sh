#!/usr/bin/env bash
# ==========================================================================
#  Runs the self-test suite against the running Mosquitto broker.
#
#  Usage:
#    ./test.sh                  run every test
#    ./test.sh --full           also run the persistence test (RESTARTS the broker)
#    ./test.sh --local          force the tests to run inside the broker container
#    ./test.sh --only retained  only tests whose name contains "retained"
#
#  By default the tests run from a SEPARATE container aimed at
#  host.docker.internal, so the port mapping is exercised too - not just
#  loopback inside the broker container.
# ==========================================================================
set -uo pipefail
cd "$(dirname "$0")"

FULL=0
LOCAL=0
ONLY=''
while [ $# -gt 0 ]; do
  case "$1" in
    --full)  FULL=1 ;;
    --local) LOCAL=1 ;;
    --only)  shift; ONLY="${1:-}" ;;
    -h|--help) sed -n '3,13p' "$0" | sed 's/^#\s\{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

if [ ! -f .env ]; then
  echo "FATAL: .env not found. Copy it first: cp .env.example .env" >&2
  exit 1
fi

# Read .env WITHOUT sourcing it: values may contain spaces (e.g. MQTT_LOG_TYPES)
# and the file's contents must never be executed as shell commands.
envget() {
  local v
  v=$(grep -E "^[[:space:]]*$1=" .env | tail -1 | cut -d= -f2-)
  v="${v%$'\r'}"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  printf '%s' "$v"
}

CONTAINER_NAME=$(envget CONTAINER_NAME);           CONTAINER_NAME=${CONTAINER_NAME:-mosquitto}
MOSQUITTO_IMAGE=$(envget MOSQUITTO_IMAGE);         MOSQUITTO_IMAGE=${MOSQUITTO_IMAGE:-eclipse-mosquitto:latest}
MQTT_BIND_IP=$(envget MQTT_BIND_IP);               MQTT_BIND_IP=${MQTT_BIND_IP:-0.0.0.0}
MQTT_PORT=$(envget MQTT_PORT);                     MQTT_PORT=${MQTT_PORT:-1883}
MQTT_WS_PORT=$(envget MQTT_WS_PORT);               MQTT_WS_PORT=${MQTT_WS_PORT:-9001}
MQTT_WS_ENABLE=$(envget MQTT_WS_ENABLE);           MQTT_WS_ENABLE=${MQTT_WS_ENABLE:-false}
MQTT_ALLOW_ANONYMOUS=$(envget MQTT_ALLOW_ANONYMOUS); MQTT_ALLOW_ANONYMOUS=${MQTT_ALLOW_ANONYMOUS:-false}
MQTT_USERNAME=$(envget MQTT_USERNAME)
MQTT_PASSWORD=$(envget MQTT_PASSWORD)

# ---- precondition: the container must be running ---------------------------
state=$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo 'missing')
if [ "$state" != 'running' ]; then
  echo "FATAL: container '$CONTAINER_NAME' is not running (status: $state)." >&2
  echo "       Start it first: docker compose up -d" >&2
  exit 1
fi
health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' "$CONTAINER_NAME" 2>/dev/null)
echo "Container '$CONTAINER_NAME': $state (health: $health)"

# Allocate a TTY when running on a terminal, so colors and the progress line render properly
TTYFLAG=()
[ -t 1 ] && TTYFLAG=(-t)

ENVS=(
  -e "MQTT_PORT=$MQTT_PORT"
  -e "MQTT_WS_PORT=$MQTT_WS_PORT"
  -e "MQTT_WS_ENABLE=$MQTT_WS_ENABLE"
  -e "MQTT_ALLOW_ANONYMOUS=$MQTT_ALLOW_ANONYMOUS"
  -e "MQTT_USERNAME=$MQTT_USERNAME"
  -e "MQTT_PASSWORD=$MQTT_PASSWORD"
  -e "TEST_ONLY=$ONLY"
)

SCRIPTS_DIR="$PWD/scripts"
# Git Bash / MSYS on Windows needs a Windows-style path for -v
if command -v cygpath >/dev/null 2>&1; then
  SCRIPTS_DIR="$(cygpath -w "$PWD")\\scripts"
fi

if [ "$LOCAL" = '1' ] || [ "$MQTT_BIND_IP" != '0.0.0.0' ]; then
  if [ "$MQTT_BIND_IP" != '0.0.0.0' ] && [ "$LOCAL" != '1' ]; then
    echo "Note: MQTT_BIND_IP=$MQTT_BIND_IP - the port is not reachable from another container."
  fi
  echo "Mode: from inside the broker container (loopback)"
  MSYS_NO_PATHCONV=1 docker exec "${TTYFLAG[@]}" "${ENVS[@]}" -e TEST_HOST=127.0.0.1 \
    "$CONTAINER_NAME" sh /opt/scripts/tests.sh
  RC=$?
else
  echo "Mode: separate container -> host.docker.internal (port mapping is exercised too)"
  MSYS_NO_PATHCONV=1 docker run --rm "${TTYFLAG[@]}" \
    --add-host=host.docker.internal:host-gateway \
    -v "${SCRIPTS_DIR}:/opt/scripts:ro" \
    "${ENVS[@]}" -e TEST_HOST=host.docker.internal \
    --entrypoint sh "$MOSQUITTO_IMAGE" /opt/scripts/tests.sh
  RC=$?
fi

# ---- persistence test: needs a broker restart, so it runs from the host ----
if [ "$FULL" = '1' ]; then
  printf '\n\033[1m6. Persistence across a restart\033[0m\n'
  TOPIC='selftest/persistence-restart'
  VALUE="value-before-restart-$(date +%s)"

  bpub() {
    MSYS_NO_PATHCONV=1 docker exec "$CONTAINER_NAME" \
      mosquitto_pub -h 127.0.0.1 -p "$MQTT_PORT" \
      ${MQTT_USERNAME:+-u "$MQTT_USERNAME" -P "$MQTT_PASSWORD"} "$@"
  }

  bpub -t "$TOPIC" -m "$VALUE" -q 1 -r 2>/dev/null

  echo '  ....  restarting the broker'
  docker compose restart >/dev/null 2>&1
  for _ in $(seq 1 30); do
    h=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}healthy{{end}}' "$CONTAINER_NAME" 2>/dev/null)
    [ "$h" = 'healthy' ] && break
    sleep 1
  done

  got=$(MSYS_NO_PATHCONV=1 docker exec "$CONTAINER_NAME" \
    mosquitto_sub -h 127.0.0.1 -p "$MQTT_PORT" \
    ${MQTT_USERNAME:+-u "$MQTT_USERNAME" -P "$MQTT_PASSWORD"} \
    -t "$TOPIC" -C 1 -W 8 2>/dev/null | tr -d '\r')

  if [ "$got" = "$VALUE" ]; then
    printf '  \033[32m[ OK ]\033[0m  Retained message survived the restart (data/mosquitto.db)\n'
  else
    printf '  \033[31m[FAIL]\033[0m  Retained message lost after the restart: %s\n' "'${got:-<no message>}'"
    RC=1
  fi

  bpub -t "$TOPIC" -r -n 2>/dev/null
fi

exit $RC
