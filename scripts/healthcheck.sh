#!/bin/sh
# Healthcheck: subscribe to a single message from $SYS/broker/uptime.
set -e
PORT="${MQTT_PORT:-1883}"
if [ "${MQTT_ALLOW_ANONYMOUS:-false}" != "true" ] && [ -n "${MQTT_USERNAME}" ]; then
  exec mosquitto_sub -h 127.0.0.1 -p "$PORT" \
    -u "$MQTT_USERNAME" -P "$MQTT_PASSWORD" \
    -t '$SYS/broker/uptime' -C 1 -W 5 -q 0
else
  exec mosquitto_sub -h 127.0.0.1 -p "$PORT" \
    -t '$SYS/broker/uptime' -C 1 -W 5 -q 0
fi
