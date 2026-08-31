# MQTT Broker Kit

An `eclipse-mosquitto` MQTT broker configured entirely through `.env`, shipped with an automated test suite and a browser-based playground for pub/sub.

The test suite and the playground are broker-agnostic — both can be pointed at any MQTT broker, not just the one this repo runs.

`mosquitto.conf` is **never written by hand**. It is regenerated on every container start by `scripts/entrypoint.sh` from the `.env` variables, so `.env` stays the single source of truth.

![Screen Shot](docs/screenshot.png)

## Layout

```
docker-compose.yml       # 2 services: mosquitto + playground
.env                     # active configuration (not committed)
.env.example             # template

scripts/
  entrypoint.sh          # generates mosquitto.conf + password file from .env
  healthcheck.sh         # broker container healthcheck
  tests.sh               # 19-test suite, runs inside a container

test.sh / test.ps1       # test runners (Git Bash / PowerShell)
mqtt.sh / mqtt.ps1       # ad-hoc MQTT client through the container

playground/              # browser-based MQTT tester
data/                    # persistence (mosquitto.db) - bind mount
log/                     # log file (when MQTT_LOG_TO_FILE=true)

docs/ADR.md              # architecture decision records - why the design is the way it is
```

## Getting started

```bash
cp .env.example .env      # then set MQTT_USERNAME & MQTT_PASSWORD
docker compose up -d
docker compose logs -f
```

| | |
|---|---|
| MQTT broker | `localhost:1883` |
| WebSocket broker | `localhost:9001` |
| Web playground | <http://localhost:8091> |

After changing `.env`:

```bash
docker compose up -d --force-recreate
```

> Use `docker compose up`, **not** `docker compose run`. `run` does not publish ports to the host unless you pass `--service-ports`, so the playground would be unreachable.

## Web playground

<http://localhost:8091> — comes up together with `docker compose up -d`. It works against this broker as well as any external broker that exposes a WebSocket endpoint.

### Why WebSocket, not TCP

Browsers **cannot** speak raw MQTT over TCP. MQTT over WebSocket is the only transport available to them, which has three consequences:

- `MQTT_WS_ENABLE=true` is required (it is the default now), with the listener on port 9001.
- External brokers are reachable only if they expose a `ws://` or `wss://` endpoint. A broker that only opens 1883/8883 over TCP **cannot** be reached from this page — that would need a backend bridge, which was deliberately left out so there is no extra moving part to maintain.
- If the page is served over HTTPS, the connection must use `wss://`, because browsers block mixed content.

Verified end-to-end in a real browser against the local broker as well as `test.mosquitto.org`, `broker.hivemq.com`, and `broker.emqx.io`.

### Features

| Area | Details |
|---|---|
| Connection | ws/wss, host, port, path, client ID, username/password, MQTT 3.1 / 3.1.1 / 5.0, keepalive, clean session, auto-reconnect, Last Will & Testament |
| Presets | local broker, test.mosquitto.org (ws & wss), HiveMQ, EMQX |
| Profiles | save / load / delete connection settings in the browser's localStorage |
| Subscribe | multiple topics at once, `+` and `#` wildcards, QoS 0/1/2, per-topic message counter, unsubscribe |
| Publish | QoS 0/1/2, retain, format-as-JSON button, rejects wildcards in publish topics |
| Log | RX/TX, millisecond timestamps, QoS/retained/dup/size badges, automatic JSON pretty-printing, binary payloads shown as hex, text and direction filters, pause, JSON export |

The log keeps the last 500 entries so a long session cannot exhaust the tab's memory.

The broker password is deliberately **not** baked into the presets — type it when you connect. Saved profiles store the password as-is in localStorage, so avoid them for production credentials on a shared machine.

### Playground layout

```
playground/
  index.html
  app.js           <- UI logic
  mqtt-client.js   <- MQTT.js wrapper
  style.css
  nginx.conf       <- blocked from public access
  vendor/
    mqtt.min.js    <- MQTT.js 5.15.2, vendored so it works offline
```

No build step: edit a file and refresh the browser. Caching is deliberately disabled in `nginx.conf` so changes show up immediately.

## Testing

```bash
./test.sh                    # Linux / macOS / Git Bash
```
```powershell
.\test.ps1                   # Windows PowerShell
```

Exit code `0` means everything passed, `1` means something failed, and `2` means the filter did not match any test. Suitable for CI.

| Option | Meaning |
|---|---|
| `--full` / `-Full` | also run the persistence test — **restarts the broker** |
| `--local` / `-Local` | run the tests from inside the broker container (loopback) |
| `--only X` / `-Only X` | only tests whose name contains X (case-insensitive) |
| `-NoColor` (PS) | disable ANSI colors |

By default the tests run from a **separate container** aimed at `host.docker.internal`, so the port mapping is exercised too — not just loopback inside the broker container. When `MQTT_BIND_IP` is not `0.0.0.0`, the script automatically falls back to loopback mode.

### What is covered (19 tests)

| Group | Tests |
|---|---|
| Connectivity | TCP port, MQTT CONNECT, `$SYS/broker/uptime`, WebSocket handshake |
| Authentication | anonymous rejected, wrong password rejected, correct credentials accepted |
| Publish/Subscribe | QoS 0/1/2, `+` wildcard, `#` wildcard, UTF-8 payload |
| Message delivery | retained delivered and clearable, offline queue for persistent sessions, 256 KB payload, burst of 200 QoS 1 messages, request/response via `mosquitto_rr` |
| Persistence (`--full`) | retained message survives a container restart |

The WebSocket check deliberately performs an HTTP `101 Switching Protocols` handshake instead of `nc -z`. Docker's port proxy accepts TCP connections even when nothing is listening inside the container, so a plain "port is open" check would pass falsely.

## Ad-hoc client

No need to install mosquitto-clients on the host — everything runs through the container:

```bash
./mqtt.sh monitor              # follow ALL topics (Ctrl+C to stop)
./mqtt.sh sub sensor/#
./mqtt.sh pub sensor/temp 28.5
./mqtt.sh pub sensor/temp 28.5 -r -q 1
./mqtt.sh stats                # broker statistics from $SYS
./mqtt.sh users                # list users in the password file
```
```powershell
.\mqtt.ps1 monitor
.\mqtt.ps1 pub sensor/temp 28.5 -Extra '-r','-q','1'
.\mqtt.ps1 stats
```

## `.env` variables

### Broker

| Variable | Default | Description |
|---|---|---|
| `MOSQUITTO_IMAGE` | `eclipse-mosquitto:latest` | image version — see the note below |
| `CONTAINER_NAME` / `RESTART_POLICY` / `TZ` | `mosquitto` / `unless-stopped` / `Asia/Jakarta` | container settings |
| `MQTT_BIND_IP` | `0.0.0.0` | use `127.0.0.1` to expose the broker only to this host |
| `MQTT_PORT` | `1883` | MQTT port |
| `MQTT_WS_ENABLE` / `MQTT_WS_PORT` | `true` / `9001` | WebSocket listener — required by the playground |
| `MQTT_ALLOW_ANONYMOUS` | `false` | `true` disables authentication entirely (avoid in production) |
| `MQTT_USERNAME` / `MQTT_PASSWORD` | `admin` / — | primary user, required when anonymous access is off |
| `MQTT_EXTRA_USERS` | — | additional users: `u1:p1,u2:p2` |
| `MQTT_PERSISTENCE` | `true` | persist retained messages and sessions to `./data/mosquitto.db` |
| `MQTT_PERSISTENCE_INTERVAL` | `1800` | seconds between autosaves |
| `MQTT_AUTOSAVE_ON_CHANGES` | `false` | `true` counts the interval in changes rather than seconds |
| `MQTT_MAX_CONNECTIONS` | `-1` | `-1` means unlimited |
| `MQTT_MAX_QUEUED_MESSAGES` | `1000` | queued QoS>0 messages per client |
| `MQTT_MESSAGE_SIZE_LIMIT` | `0` | `0` means unlimited; above 0 it becomes `max_packet_size` in bytes |
| `MQTT_MAX_KEEPALIVE` | `65535` | seconds |
| `MQTT_RETAIN_AVAILABLE` | `true` | allow retained messages |
| `MQTT_LOG_TYPES` | `error warning notice information` | space-separated; add `debug` when needed |
| `MQTT_LOG_TO_FILE` | `false` | `true` also writes to `./log/mosquitto.log` |
| `MQTT_LOG_TIMESTAMP_FORMAT` | `%Y-%m-%dT%H:%M:%S` | log timestamp format |
| `LOG_MAX_SIZE` / `LOG_MAX_FILE` | `10m` / `3` | Docker log rotation |

### Playground

| Variable | Default | Description |
|---|---|---|
| `PLAYGROUND_PORT` | `8091` | host port |
| `PLAYGROUND_BIND_IP` | `0.0.0.0` | use `127.0.0.1` to expose it only to this host |
| `NGINX_IMAGE` | `nginx:1.29-alpine` | web server image |

## Design notes

Every non-obvious decision in this repo — the trade-off it settled, and what it costs — is recorded as an ADR in [`docs/ADR.md`](docs/ADR.md): generated configuration, the regenerated password file, mosquitto 2.0/2.1 compatibility, the WebSocket-only playground, the vendored frontend, how the tests are run, and the `.gitkeep` pattern. Read it before changing any of them. The three that come up most often are below.

### Password file

It is regenerated from `.env` on every container start, so there is no hidden state. The broker **refuses to start** when `MQTT_ALLOW_ANONYMOUS=false` but no credentials are set — failing loudly beats silently running without authentication.

Since mosquitto 2.1, privileges are dropped to the `mosquitto` user **before** the password file is read, so the entrypoint chowns that file. On 2.0 it was still read as root.

### Image version

The current `.env.example` default is `eclipse-mosquitto:latest`, which points at **2.1.2** — not 2.0.x, since `latest` can jump release lines at any time. The generated configuration has been verified to work on **both 2.0.22 and 2.1.2**.

For production, pin an explicit version:

```
MOSQUITTO_IMAGE=eclipse-mosquitto:2.1.2
```

The reason is that with `restart: unless-stopped`, a single `docker compose pull` months from now can upgrade the broker without you changing anything, and then fail to start at a time you did not choose. A pinned version also keeps development and production identical.

Two things changed in 2.1 that the entrypoint already handles: `listener` must be declared before any global option (otherwise 2.1 creates a default listener that then collides), and `per_listener_settings` is deprecated so it is no longer written.

### The `data/` and `log/` folders

Docker creates them automatically on `docker compose up`, because the short bind-mount syntax (`./data:/mosquitto/data`) creates missing host directories. A fresh clone can therefore be brought up right away.

They are still tracked in git through `.gitkeep`, for two reasons. On Linux, directories created by Docker are owned by `root` — harmless here because the image's own entrypoint runs `chown -R mosquitto:mosquitto /mosquitto`, but an explicit repo layout does not depend on daemon behavior. And if the bind mount is ever switched to the long syntax with `create_host_path: false`, Docker refuses to start when the folder is missing.

That is why `.gitignore` uses the `data/*` plus `!data/.gitkeep` pattern rather than `data/`. A plain `data/` pattern excludes the whole directory, so the `.gitkeep` inside it is ignored as well and the folder never gets committed.

## Troubleshooting

**The playground shows a different app, or the console reports `config.js 404` or `/static/media/...`**

This page never loads `config.js` or anything under `/static/media/`. If you see those, the browser is serving a different app from the same origin — usually a **service worker or cache** left behind by an app that previously ran on that port. Two ways to fix it:

- DevTools → **Application → Service Workers** → *Unregister*, then *Empty cache and hard reload*; or
- change `PLAYGROUND_PORT` to another port, since a new origin has no stale service worker.

To confirm the server itself is fine, check it without a browser:

```bash
curl -s http://localhost:8091/ | grep '<title>'                            # expects: MQTT Playground
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8091/config.js   # expects: 404
```

**The playground is not reachable at all**

Make sure it was started with `docker compose up -d` rather than `docker compose run`, which does not publish ports. `docker compose ps` should show `0.0.0.0:8091->80/tcp`.

**The playground cannot connect to the local broker**

Check that `MQTT_WS_ENABLE=true` in `.env`, then run `docker compose up -d --force-recreate`. Verify the listener with `./test.sh --only websocket`.

**The broker refuses connections**

Run `./mqtt.sh users` to see which users exist, and `docker compose logs mosquitto` for the rejection reason. When `MQTT_ALLOW_ANONYMOUS=false`, credentials are mandatory.
