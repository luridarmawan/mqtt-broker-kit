#!/bin/sh
# ==========================================================================
#  Mosquitto broker self-test.
#  Runs INSIDE a container that has mosquitto_pub / mosquitto_sub available.
#  Do not call it directly from the host - use ./test.sh or .\test.ps1
#
#  Environment variables it reads:
#    TEST_HOST, MQTT_PORT, MQTT_WS_PORT, MQTT_WS_ENABLE,
#    MQTT_ALLOW_ANONYMOUS, MQTT_USERNAME, MQTT_PASSWORD,
#    TEST_TOPIC_PREFIX, TEST_ONLY (substring filter on test names)
# ==========================================================================
set -u

HOST="${TEST_HOST:-127.0.0.1}"
PORT="${MQTT_PORT:-1883}"
WS_PORT="${MQTT_WS_PORT:-9001}"
WS_ENABLE="${MQTT_WS_ENABLE:-false}"
ANON="${MQTT_ALLOW_ANONYMOUS:-false}"
MUSER="${MQTT_USERNAME:-}"
MPASS="${MQTT_PASSWORD:-}"
PREFIX="${TEST_TOPIC_PREFIX:-selftest}"
ONLY="${TEST_ONLY:-}"
TMP="/tmp/selftest.$$"
mkdir -p "$TMP"

if [ -z "${NO_COLOR:-}" ]; then
  G=$(printf '\033[32m'); R=$(printf '\033[31m'); Y=$(printf '\033[33m')
  C=$(printf '\033[36m'); B=$(printf '\033[1m');  N=$(printf '\033[0m')
else
  G=''; R=''; Y=''; C=''; B=''; N=''
fi

PASS_N=0
FAIL_N=0
SKIP_N=0
FAILED_LIST=''
CURRENT=''

# The in-progress line is only useful on a terminal; when the output is piped,
# the carriage return leaves duplicated text behind. So it is TTY-gated.
if [ -t 1 ]; then TTY=1; else TTY=0; fi
CR=$(printf "\r")

start() {
  CURRENT="$1"
  [ "$TTY" = 1 ] && printf "  ....  %s" "$1"
  return 0
}
result() {  # $1=color  $2=label  $3=optional detail
  [ "$TTY" = 1 ] && printf "%s" "$CR"
  printf "  %s[%s]%s  %s\n" "$1" "$2" "$N" "$CURRENT"
  [ -n "${3:-}" ] && printf "          %s%s%s\n" "$Y" "$3" "$N"
  return 0
}
ok()   { PASS_N=$((PASS_N + 1)); result "$G" " OK " ""; }
skip() { SKIP_N=$((SKIP_N + 1)); CURRENT="$CURRENT  (${1:-skipped})"; result "$Y" "SKIP" ""; }
ko()   {
  FAIL_N=$((FAIL_N + 1))
  FAILED_LIST="${FAILED_LIST}${CURRENT}|"
  result "$R" "FAIL" "${1:-}"
}
section() { printf '\n%s%s%s\n' "$B" "$1" "$N"; }

# TEST_ONLY filter: run only tests whose name contains the given substring.
# Matching is case-insensitive so --only retained still matches
# "Retained delivered to a new subscriber".
MATCHED=0
want() {
  if [ -z "$ONLY" ]; then MATCHED=$((MATCHED + 1)); return 0; fi
  _n=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  _o=$(printf '%s' "$ONLY" | tr 'A-Z' 'a-z')
  case "$_n" in
    *"$_o"*) MATCHED=$((MATCHED + 1)); return 0 ;;
    *) return 1 ;;
  esac
}

# Client wrappers: these keep passwords containing spaces intact
msub() {
  if [ -n "$MUSER" ]; then
    mosquitto_sub -h "$HOST" -p "$PORT" -u "$MUSER" -P "$MPASS" "$@"
  else
    mosquitto_sub -h "$HOST" -p "$PORT" "$@"
  fi
}
mpub() {
  if [ -n "$MUSER" ]; then
    mosquitto_pub -h "$HOST" -p "$PORT" -u "$MUSER" -P "$MPASS" "$@"
  else
    mosquitto_pub -h "$HOST" -p "$PORT" "$@"
  fi
}

printf '%s=========================================================%s\n' "$C" "$N"
printf '%s  Mosquitto self-test%s\n' "$B" "$N"
printf '  target    : %s:%s\n' "$HOST" "$PORT"
if [ -n "$MUSER" ]; then
  printf "  auth      : user '%s'\n" "$MUSER"
else
  printf '  auth      : anonymous (no credentials)\n'
fi
printf '  anonymous : %s\n' "$ANON"
if [ -n "$ONLY" ]; then printf '  filter    : %s\n' "$ONLY"; fi
printf '%s=========================================================%s\n' "$C" "$N"

# ==========================================================================
section '1. Connectivity'
# ==========================================================================
if want 'TCP port is open'; then
  start 'TCP port is open'
  if nc -z -w 3 "$HOST" "$PORT" 2>/dev/null; then
    ok
  else
    ko "cannot open a TCP connection to $HOST:$PORT"
  fi
fi

if want 'MQTT CONNECT accepted'; then
  start 'MQTT CONNECT accepted'
  out=$(msub -t '$SYS/broker/version' -C 1 -W 5 2>&1)
  case "$out" in
    mosquitto*) ok ;;
    *) ko "unexpected response: ${out:-<empty>}" ;;
  esac
fi

if want 'Broker reports its uptime'; then
  start 'Broker reports its uptime'
  out=$(msub -t '$SYS/broker/uptime' -C 1 -W 5 2>&1)
  case "$out" in
    *seconds*) ok ;;
    *) ko "cannot read \$SYS/broker/uptime: ${out:-<empty>}" ;;
  esac
fi

# Deliberately NOT using 'nc -z': Docker's port proxy accepts TCP connections
# even when nothing is listening inside the container, so that check would
# pass falsely. A real WebSocket handshake proves the listener is actually up.
# The 'sleep' keeps stdin open - without it busybox nc closes the connection
# before the broker's reply arrives.
if want 'WebSocket listener answers the handshake'; then
  start 'WebSocket listener answers the handshake'
  if [ "$WS_ENABLE" != 'true' ]; then
    skip 'MQTT_WS_ENABLE=false'
  else
    ws_out=$(
      {
        printf 'GET /mqtt HTTP/1.1\r\n'
        printf 'Host: %s\r\n' "$HOST"
        printf 'Upgrade: websocket\r\n'
        printf 'Connection: Upgrade\r\n'
        printf 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
        printf 'Sec-WebSocket-Version: 13\r\n'
        printf 'Sec-WebSocket-Protocol: mqtt\r\n\r\n'
        sleep 3
      } | timeout 6 nc "$HOST" "$WS_PORT" 2>/dev/null | head -c 40 | tr -d '\r\n'
    )
    case "$ws_out" in
      *101*) ok ;;
      '')    ko "no response from $HOST:$WS_PORT - the websocket listener is not up" ;;
      *)     ko "handshake refused: $ws_out" ;;
    esac
  fi
fi

# ==========================================================================
section '2. Authentication'
# ==========================================================================
if want 'Anonymous connection rejected'; then
  start 'Anonymous connection rejected'
  if [ "$ANON" = 'true' ]; then
    skip 'MQTT_ALLOW_ANONYMOUS=true, anonymous access is intentional'
  else
    if mosquitto_pub -h "$HOST" -p "$PORT" -t "$PREFIX/anon" -m x >/dev/null 2>&1; then
      ko 'the broker ACCEPTED a connection with no credentials - auth is not active!'
    else
      ok
    fi
  fi
fi

if want 'Wrong password rejected'; then
  start 'Wrong password rejected'
  if [ -z "$MUSER" ]; then
    skip 'no credentials configured'
  else
    if mosquitto_pub -h "$HOST" -p "$PORT" -u "$MUSER" -P "wrong-${MPASS}" \
        -t "$PREFIX/badpass" -m x >/dev/null 2>&1; then
      ko 'the broker ACCEPTED a wrong password!'
    else
      ok
    fi
  fi
fi

if want 'Correct credentials accepted'; then
  start 'Correct credentials accepted'
  if mpub -t "$PREFIX/auth" -m ok 2>"$TMP/auth.err"; then
    ok
  else
    ko "$(head -1 "$TMP/auth.err")"
  fi
fi

# ==========================================================================
section '3. Publish / Subscribe'
# ==========================================================================
for q in 0 1 2; do
  want "Pub/sub at QoS $q" || continue
  start "Pub/sub at QoS $q"
  topic="$PREFIX/qos$q"
  expected="hello-qos$q"
  msub -t "$topic" -q "$q" -C 1 -W 6 >"$TMP/q$q.out" 2>&1 &
  sub_pid=$!
  sleep 0.7
  mpub -t "$topic" -m "$expected" -q "$q" 2>/dev/null
  wait $sub_pid
  got=$(cat "$TMP/q$q.out")
  if [ "$got" = "$expected" ]; then
    ok
  else
    ko "expected '$expected', received '${got:-<no message>}'"
  fi
done

if want 'Single-level wildcard (+)'; then
  start 'Single-level wildcard (+)'
  msub -t "$PREFIX/wc/+/data" -C 1 -W 6 >"$TMP/wc.out" 2>&1 &
  sub_pid=$!
  sleep 0.7
  mpub -t "$PREFIX/wc/sensor1/data" -m 'value-42' -q 1 2>/dev/null
  wait $sub_pid
  got=$(cat "$TMP/wc.out")
  if [ "$got" = 'value-42' ]; then
    ok
  else
    ko "received '${got:-<no message>}'"
  fi
fi

if want 'Multi-level wildcard (#)'; then
  start 'Multi-level wildcard (#)'
  msub -t "$PREFIX/multi/#" -C 2 -W 6 >"$TMP/multi.out" 2>&1 &
  sub_pid=$!
  sleep 0.7
  mpub -t "$PREFIX/multi/a" -m 'one' -q 1 2>/dev/null
  mpub -t "$PREFIX/multi/b/c/d" -m 'two' -q 1 2>/dev/null
  wait $sub_pid
  n=$(wc -l <"$TMP/multi.out" | tr -d ' ')
  if [ "$n" = '2' ]; then
    ok
  else
    ko "expected 2 messages from 2 different topic depths, received $n"
  fi
fi

if want 'UTF-8 payload survives intact'; then
  start 'UTF-8 payload survives intact'
  topic="$PREFIX/temp"
  expected='temperature 28 degrees - cafe'
  msub -t "$topic" -C 1 -W 6 >"$TMP/utf.out" 2>&1 &
  sub_pid=$!
  sleep 0.7
  mpub -t "$topic" -m "$expected" -q 1 2>/dev/null
  wait $sub_pid
  got=$(cat "$TMP/utf.out")
  if [ "$got" = "$expected" ]; then
    ok
  else
    ko "payload was altered: '${got:-<no message>}'"
  fi
fi

# ==========================================================================
section '4. Message delivery (retained, sessions, load)'
# ==========================================================================
if want 'Retained delivered to a new subscriber'; then
  start 'Retained delivered to a new subscriber'
  topic="$PREFIX/retained"
  mpub -t "$topic" -m 'stored-value' -q 1 -r 2>/dev/null
  sleep 0.5
  got=$(msub -t "$topic" -C 1 -W 5 2>&1)
  if [ "$got" = 'stored-value' ]; then
    ok
  else
    ko "a new subscriber did not receive the retained message: '${got:-<no message>}'"
  fi
fi

if want 'Retained can be cleared'; then
  start 'Retained can be cleared'
  topic="$PREFIX/retained"
  mpub -t "$topic" -r -n 2>/dev/null
  sleep 0.5
  got=$(msub -t "$topic" -C 1 -W 2 2>/dev/null)
  if [ -z "$got" ]; then
    ok
  else
    ko "the retained message is still there after clearing: '$got'"
  fi
fi

if want 'Offline queue for a persistent session (QoS 1)'; then
  start 'Offline queue for a persistent session (QoS 1)'
  topic="$PREFIX/persist"
  cid="selftest-persist-$$"
  # 1) create a persistent session + subscription, then disconnect
  msub -i "$cid" -c -q 1 -t "$topic" -C 1 -W 2 >/dev/null 2>&1
  # 2) publish while the client is OFFLINE
  mpub -t "$topic" -m 'message-while-offline' -q 1 2>/dev/null
  sleep 0.5
  # 3) reconnect -> the message must be delivered
  got=$(msub -i "$cid" -c -q 1 -t "$topic" -C 1 -W 6 2>&1)
  if [ "$got" = 'message-while-offline' ]; then
    ok
  else
    ko "the message was not queued for the offline session: '${got:-<no message>}'"
  fi
  # tear the session down again (clean session = true)
  msub -i "$cid" -t "$topic" -C 1 -W 1 >/dev/null 2>&1
fi

if want 'Large payload (256 KB)'; then
  start 'Large payload (256 KB)'
  topic="$PREFIX/big"
  head -c 262144 /dev/zero | tr '\0' 'x' >"$TMP/big.bin"
  msub -t "$topic" -C 1 -W 15 >"$TMP/big.out" 2>&1 &
  sub_pid=$!
  sleep 0.7
  mpub -t "$topic" -f "$TMP/big.bin" -q 1 2>/dev/null
  wait $sub_pid
  # mosquitto_sub appends one newline after the payload
  n=$(wc -c <"$TMP/big.out" | tr -d ' ')
  if [ "$n" = '262145' ]; then
    ok
  else
    ko "payload not intact: expected 262145 bytes (newline included), received $n"
  fi
fi

if want 'Burst of 200 QoS 1 messages with no loss'; then
  start 'Burst of 200 QoS 1 messages with no loss'
  topic="$PREFIX/burst"
  msub -t "$topic" -q 1 -C 200 -W 25 >"$TMP/burst.out" 2>&1 &
  sub_pid=$!
  sleep 0.7
  seq 1 200 | sed 's/^/msg-/' | mpub -t "$topic" -q 1 -l 2>/dev/null
  wait $sub_pid
  n=$(wc -l <"$TMP/burst.out" | tr -d ' ')
  first=$(head -1 "$TMP/burst.out")
  last=$(tail -1 "$TMP/burst.out")
  if [ "$n" = '200' ] && [ "$first" = 'msg-1' ] && [ "$last" = 'msg-200' ]; then
    ok
  else
    ko "received $n/200 messages (first='$first', last='$last')"
  fi
fi

if want 'Request/response (mosquitto_rr)'; then
  start 'Request/response (mosquitto_rr)'
  req="$PREFIX/rr/request"
  resp="$PREFIX/rr/response"
  # simple responder: wait for one request, then reply
  (
    msub -t "$req" -C 1 -W 8 >/dev/null 2>&1
    mpub -t "$resp" -m 'pong' -q 1 2>/dev/null
  ) &
  helper_pid=$!
  sleep 0.7
  if [ -n "$MUSER" ]; then
    got=$(mosquitto_rr -h "$HOST" -p "$PORT" -u "$MUSER" -P "$MPASS" \
      -t "$req" -e "$resp" -m 'ping' -W 8 2>&1)
  else
    got=$(mosquitto_rr -h "$HOST" -p "$PORT" -t "$req" -e "$resp" -m 'ping' -W 8 2>&1)
  fi
  wait $helper_pid 2>/dev/null
  if [ "$got" = 'pong' ]; then
    ok
  else
    ko "no reply received: '${got:-<empty>}'"
  fi
fi

# ==========================================================================
section '5. Cleanup'
# ==========================================================================
# Not a test, so it is not counted in the summary
for t in retained qos0 qos1 qos2 auth big burst persist temp; do
  mpub -t "$PREFIX/$t" -r -n 2>/dev/null
done
printf '  %s[ -- ]%s  Retained messages left by the tests cleared\n' "$C" "$N"
rm -rf "$TMP"

# ==========================================================================
TOTAL=$((PASS_N + FAIL_N + SKIP_N))
printf '\n%s=========================================================%s\n' "$C" "$N"
if [ -n "$ONLY" ] && [ "$MATCHED" -eq 0 ]; then
  printf '  %sThe filter "%s" did not match any test.%s\n' "$R" "$ONLY" "$N"
  printf '%s=========================================================%s\n' "$C" "$N"
  exit 2
fi
printf '  %s tests total: %s%s passed%s' "$TOTAL" "$G" "$PASS_N" "$N"
if [ "$FAIL_N" -gt 0 ]; then printf ', %s%s failed%s' "$R" "$FAIL_N" "$N"; fi
if [ "$SKIP_N" -gt 0 ]; then printf ', %s%s skipped%s' "$Y" "$SKIP_N" "$N"; fi
printf '\n'
if [ "$FAIL_N" -gt 0 ]; then
  printf '%s  Failed tests:%s\n' "$R" "$N"
  echo "$FAILED_LIST" | tr '|' '\n' | sed '/^$/d' | sed 's/^/    - /'
fi
printf '%s=========================================================%s\n' "$C" "$N"

if [ "$FAIL_N" -gt 0 ]; then exit 1; fi
exit 0
