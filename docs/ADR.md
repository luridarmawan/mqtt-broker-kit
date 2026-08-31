# Architecture Decision Records — MQTT Broker Kit

A single-repo Docker Compose stack: an `eclipse-mosquitto` broker plus a static browser playground, with a self-test suite. No application backend, no build step, no package manager. The source of truth for configuration is `.env`.

Stack at a glance:

| Piece | Where | Notes |
|---|---|---|
| Broker | `docker-compose.yml` service `mosquitto` | custom entrypoint, 1883/tcp + 9001/ws |
| Config generator | `scripts/entrypoint.sh` | writes `mosquitto.conf` + `passwd` at every start |
| Healthcheck | `scripts/healthcheck.sh` | `mosquitto_sub` on `$SYS/broker/uptime` |
| Test suite | `scripts/tests.sh` + `test.sh` / `test.ps1` | 19 tests, runs inside a container |
| Playground | `playground/` served by nginx | `app.js` (UI) + `mqtt-client.js` (MQTT.js wrapper) |
| Ad-hoc client | `mqtt.sh` / `mqtt.ps1` | `docker exec` into the broker container |

---

## ADR-001 — `mosquitto.conf` is generated, never hand-edited

**Status:** Accepted

**Context.** Mosquitto is configured by a text file. Committing that file means configuration lives in two places (the file and the compose environment) and drifts; mounting a hand-edited file means hidden state on the host that no clone reproduces.

**Decision.** `scripts/entrypoint.sh` replaces the image entrypoint. On every container start it writes `/mosquitto/config/mosquitto.conf` from environment variables, prints the result to the log, then `exec`s the image's own `/docker-entrypoint.sh`. `.env` is the single source of truth. Every knob has a default in three places that must stay in sync: `.env.example`, the `environment:` block of `docker-compose.yml`, and the `${VAR:-default}` fallbacks at the top of `entrypoint.sh`.

**Consequences.** Applying a config change requires `docker compose up -d --force-recreate`, not just a restart. Adding a new mosquitto option means editing three files. The generated config is echoed with a `[conf]` prefix on every boot, so what the broker actually runs is always visible in `docker compose logs`.

---

## ADR-002 — The password file is rebuilt from `.env` on every start

**Status:** Accepted

**Context.** `mosquitto_passwd` produces a hashed file that is normally created once by hand and kept. That is durable state living outside the repo: nobody can tell which users exist without inspecting the container.

**Decision.** `entrypoint.sh` deletes and regenerates `/mosquitto/config/passwd` at each start from `MQTT_USERNAME`/`MQTT_PASSWORD` plus `MQTT_EXTRA_USERS` (`u1:p1,u2:p2`). The entrypoint **exits 1** when `MQTT_ALLOW_ANONYMOUS=false` and no credentials are set, and when `MQTT_USERNAME` is set with an empty password. Malformed `MQTT_EXTRA_USERS` entries are warned about and skipped rather than aborting the boot.

**Consequences.** Failing loudly was chosen over silently starting an unauthenticated broker. Passwords sit in plaintext in `.env`, which is gitignored — acceptable for a development kit, and the reason `.env.example` ships without a password. Users cannot be added at runtime with `mosquitto_passwd`; such a change would be erased at the next start. `./mqtt.sh users` reads the file back for inspection.

---

## ADR-003 — Target mosquitto 2.1 while staying compatible with 2.0

**Status:** Accepted

**Context.** `eclipse-mosquitto:latest` currently resolves to 2.1.2. Two breaking changes separate it from the widely deployed 2.0.x line: 2.1 creates an implicit default listener if any global option is written before the first `listener` directive (which then collides with the explicit one), and `per_listener_settings` is deprecated. Privilege dropping also moved: 2.1 drops to the `mosquitto` user *before* reading the password file, 2.0 read it as root.

**Decision.** The generator writes listeners first, never writes `per_listener_settings`, and `chown`s the password file to `mosquitto:mosquitto` when running as root. The generated config is verified against both 2.0.22 and 2.1.2. `.env.example` defaults to `:latest` for convenience, and the README instructs pinning an explicit tag for production.

**Consequences.** Ordering inside the generator's output block is load-bearing — moving the `allow_anonymous`/limits section above the listeners breaks 2.1. The `:latest` default combined with `restart: unless-stopped` means a future `docker compose pull` can move release lines unattended; that risk is documented rather than removed, so that the out-of-the-box experience needs no version research.

---

## ADR-004 — The playground talks MQTT over WebSocket only; no backend bridge

**Status:** Accepted

**Context.** Browsers cannot open raw TCP sockets, so MQTT over WebSocket is the only transport available to a page. Reaching a TCP-only broker would require a server-side bridge.

**Decision.** No bridge. The playground connects over `ws://`/`wss://` only, and `MQTT_WS_ENABLE=true` (listener 9001) is the default so the bundled broker is reachable. Presets ship for the local broker, test.mosquitto.org (ws and wss), HiveMQ and EMQX.

**Consequences.** The stack stays at two containers with no application code to maintain or secure. Brokers that expose only 1883/8883 cannot be tested from this page. A page served over HTTPS must use `wss://` or the browser blocks it as mixed content. `MQTT_WS_ENABLE=false` silently makes the playground useless against the local broker — the README's troubleshooting section covers this.

---

## ADR-005 — Playground is static, dependency-free and vendored

**Status:** Accepted

**Context.** A debugging tool that needs `npm install` before it can be opened is a tool that stops working when the network or the toolchain moves.

**Decision.** Plain HTML/CSS/JS served by nginx from a read-only bind mount. MQTT.js 5.15.2 is vendored under `playground/vendor/` rather than pulled from a CDN. Two modules split by concern: `mqtt-client.js` (connection, URL building, topic matching, payload decoding) and `app.js` (DOM, log, profiles). `nginx.conf` disables caching so an edit shows up on the next refresh, and serves `/vendor/` with a one-day cache since it only changes on a version bump.

**Consequences.** Edit and refresh; no build, no watcher, no lockfile. Upgrading MQTT.js is a manual file replacement plus a bump in `vendor/VERSION.txt`. `nginx.conf` sits inside the document root because the whole folder is mounted, so it is explicitly denied with `location = /nginx.conf { deny all; }`.

---

## ADR-006 — Client-side state stays in `localStorage`, and the log is capped

**Status:** Accepted

**Context.** Connection profiles are worth keeping between sessions, and a subscription to `#` on a busy broker produces unbounded message volume.

**Decision.** Profiles are saved to `localStorage`. Broker passwords are deliberately **not** baked into the shipped presets — they are typed at connect time — but a profile the user saves does store its password as-is. The log keeps the last `MAX_LOG = 500` entries (`playground/app.js:8`), trimming the head on overflow, and the counter tells the user when the cap is active.

**Consequences.** No server, no session, nothing to log out of. Saved profiles are readable by anything with access to that origin's storage, which the README calls out as unsuitable for production credentials on a shared machine. A long capture loses its oldest entries; JSON export is the escape hatch for keeping a full run.

---

## ADR-007 — Tests run from a separate container against `host.docker.internal`

**Status:** Accepted

**Context.** Running the suite inside the broker container over loopback proves the broker works but says nothing about whether the published ports actually reach the host — the most common real failure.

**Decision.** `test.sh` / `test.ps1` default to `docker run --rm --add-host=host.docker.internal:host-gateway`, mounting `scripts/` read-only and pointing `TEST_HOST` at the host gateway, so the port mapping is exercised. `--local` / `-Local` forces loopback mode, and the runners fall back to it automatically when `MQTT_BIND_IP` is not `0.0.0.0`, since a bound-to-localhost port is not reachable from another container. The test logic itself lives in one POSIX `sh` file, `scripts/tests.sh`, which both runners invoke; the two runners only parse flags and marshal environment.

**Consequences.** Test logic is written once and behaves identically on Git Bash and PowerShell, at the cost of two thin runner scripts that must keep matching flag sets. `mosquitto-clients` never has to be installed on the host. Exit codes are CI-shaped: `0` pass, `1` fail, `2` the `--only` filter matched nothing.

---

## ADR-008 — The WebSocket test performs a real HTTP 101 handshake

**Status:** Accepted

**Context.** Docker's userland port proxy accepts TCP connections on a published port even when nothing is listening inside the container. A `nc -z`-style reachability check therefore passes against a broker whose WebSocket listener never started.

**Decision.** The WebSocket test sends an actual upgrade request and requires `101 Switching Protocols`. The request keeps stdin open with a `sleep`, because busybox `nc` would otherwise close the connection before the broker's reply arrives.

**Consequences.** The check is slower and more code than a port probe, and it is the only test that speaks HTTP rather than MQTT — but it is the one that would otherwise produce a false green. The same reasoning applies to any future port-level assertion in this repo: probe the protocol, not the socket.

---

## ADR-009 — `data/` and `log/` are tracked via `.gitkeep`

**Status:** Accepted

**Context.** Both directories are bind mounts. Docker's short mount syntax creates missing host directories automatically, so a fresh clone comes up without them — but that relies on daemon behavior rather than on the repo describing its own layout.

**Decision.** Keep both directories in git through `.gitkeep`, and write the ignore rules as `data/*` plus `!data/.gitkeep` rather than a bare `data/`.

**Consequences.** The pattern choice is not cosmetic: a bare `data/` excludes the directory itself, so the negation never applies and the folder is never committed. On Linux, Docker-created directories are owned by root — harmless here because the image entrypoint runs `chown -R mosquitto:mosquitto /mosquitto`, but the explicit layout also keeps the door open for switching to the long mount syntax with `create_host_path: false`, which refuses to start on a missing folder.

