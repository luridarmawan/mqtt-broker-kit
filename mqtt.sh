#!/usr/bin/env bash
# ==========================================================================
#  Ad-hoc MQTT client through the broker container - nothing to install.
#
#    ./mqtt.sh monitor                follow ALL topics (Ctrl+C to stop)
#    ./mqtt.sh sub  <topic>           subscribe to one topic
#    ./mqtt.sh pub  <topic> <message> publish one message
#    ./mqtt.sh pub  <topic> <message> -r -q 1     (extra mosquitto_pub options)
#    ./mqtt.sh stats                  broker statistics from $SYS
#    ./mqtt.sh users                  list users in the password file
# ==========================================================================
set -uo pipefail
cd "$(dirname "$0")"

[ -f .env ] || { echo "FATAL: .env not found." >&2; exit 1; }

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

CONTAINER=$(envget CONTAINER_NAME); CONTAINER=${CONTAINER:-mosquitto}
PORT=$(envget MQTT_PORT);           PORT=${PORT:-1883}
MUSER=$(envget MQTT_USERNAME)
MPASS=$(envget MQTT_PASSWORD)

state=$(docker inspect -f '{{.State.Status}}' "$CONTAINER" 2>/dev/null || echo 'missing')
if [ "$state" != 'running' ]; then
  echo "FATAL: container '$CONTAINER' is not running (status: $state)." >&2
  exit 1
fi

AUTH=()
[ -n "$MUSER" ] && AUTH=(-u "$MUSER" -P "$MPASS")

dsub() { MSYS_NO_PATHCONV=1 docker exec -i "$CONTAINER" mosquitto_sub -h 127.0.0.1 -p "$PORT" "${AUTH[@]}" "$@"; }
dpub() { MSYS_NO_PATHCONV=1 docker exec -i "$CONTAINER" mosquitto_pub -h 127.0.0.1 -p "$PORT" "${AUTH[@]}" "$@"; }

CMD="${1:-}"
[ $# -gt 0 ] && shift

case "$CMD" in
  monitor)
    echo "Following every topic on $CONTAINER:$PORT (Ctrl+C to stop)"
    dsub -t '#' -v "$@"
    ;;
  sub)
    [ $# -ge 1 ] || { echo "Usage: ./mqtt.sh sub <topic> [mosquitto_sub options]" >&2; exit 2; }
    topic="$1"; shift
    dsub -t "$topic" -v "$@"
    ;;
  pub)
    [ $# -ge 2 ] || { echo "Usage: ./mqtt.sh pub <topic> <message> [mosquitto_pub options]" >&2; exit 2; }
    topic="$1"; msg="$2"; shift 2
    dpub -t "$topic" -m "$msg" "$@" && echo "sent -> $topic"
    ;;
  stats)
    echo "Broker statistics ($CONTAINER:$PORT)"
    for t in version uptime clients/connected clients/total subscriptions/count \
             messages/received messages/sent 'publish/messages/received' \
             'publish/messages/sent' 'retained messages/count' \
             'load/messages/received/1min' 'heap/current'; do
      v=$(dsub -t "\$SYS/broker/$t" -C 1 -W 3 2>/dev/null | tr -d '\r')
      printf '  %-34s %s\n' "$t" "${v:-<n/a>}"
    done
    ;;
  users)
    echo "Users in /mosquitto/config/passwd:"
    MSYS_NO_PATHCONV=1 docker exec "$CONTAINER" sh -c 'cut -d: -f1 /mosquitto/config/passwd 2>/dev/null' \
      | sed 's/^/  - /'
    ;;
  ''|-h|--help)
    sed -n '3,10p' "$0" | sed 's/^#\s\{0,1\}//'
    ;;
  *)
    echo "Unknown command: $CMD (see --help)" >&2
    exit 2
    ;;
esac
