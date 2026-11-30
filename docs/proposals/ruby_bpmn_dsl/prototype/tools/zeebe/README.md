# Local Zeebe engine (no Docker)

Runs a real Camunda/Zeebe **8.10.9** broker as a plain Java process, with the gRPC
gateway embedded and listening on `localhost:26500`. Use it to deploy BPMN with
busybee and run process instances against it. Zeebe validates BPMN at deploy
time, which is much stricter than XSD validation.

```sh
./start.sh          # idempotent; downloads if needed, waits for readiness, exits 0
./stop.sh           # stop the broker (keeps data)
./stop.sh --clean   # stop it and delete the data directory
```

## What it runs

- The distribution is `io.camunda:camunda-zeebe:8.10.9:tar.gz` from Maven Central
  (about 400 MB). It is checked against Maven's `.sha1` file. Override the version
  with `ZEEBE_VERSION=...`.
- It runs `bin/broker` (`StandaloneBroker`, Spring profiles `broker,standalone`):
  one broker, one partition, and the embedded gateway. Operate, Tasklist and the
  web UIs do not run.
- The settings match `docker-compose.yml`, except for storage:
  - `CAMUNDA_DATA_SECONDARYSTORAGE_TYPE=none`: there is no Elasticsearch and no exporter.
  - `CAMUNDA_SECURITY_AUTHENTICATION_UNPROTECTEDAPI=true` and `CAMUNDA_SECURITY_AUTHORIZATIONS_ENABLED=false`.
  - `CAMUNDA_MULTITENANCY_ENABLED=${MULTITENANCY_ENABLED:-false}`.
  - `JAVA_OPTS` defaults to `-Xms512m -Xmx1g`. Override it with `JAVA_OPTS=...`.
- Ports:
  - 26500: gRPC gateway.
  - 9600: management. `start.sh` polls `/actuator/health/readiness` there.
  - 8080: REST API. This port is incidental and unused here.
- Readiness means port 26500 accepts connections and the readiness endpoint returns 200.

## Where things live

Everything is outside the repo, under
`ZEEBE_HOME=/tmp/claude-0/-home-user-busybee/0dcf41fe-c8df-5cd1-be81-f3bd0f1da262/scratchpad/zeebe`
(override with `ZEEBE_HOME=...`):

| Path | Contents |
|------|----------|
| `download/` | The tarball and its `.sha1` file |
| `dist/camunda-zeebe-8.10.9/` | The extracted distribution |
| `dist/camunda-zeebe-8.10.9/logs/zeebe.log` | The broker's own log4j log (rolling) |
| `logs/zeebe.out` | stdout/stderr of the process (console log, appended on each start) |
| `data/` | Broker state (RocksDB/raft). It persists across restarts; `stop.sh --clean` wipes it. |
| `zeebe.pid` | The PID of the java process |

If `ZEEBE_HOME` is gone (for example after the container is recycled),
`start.sh` downloads and extracts the distribution again.

## Timing and footprint (measured in this container)

| Measurement | Result |
|-------------|--------|
| Startup to ready, distribution already present | about 9 to 11 s |
| Cold start (download, extract, start) | about 18 s |
| Resident memory | about 0.7 to 0.9 GB |
| Disk | about 400 MB tarball + 430 MB extracted |

## Caveats

- There is no secondary storage, so Operate, Tasklist and search queries are
  unavailable. The REST search endpoints and the gRPC/REST calls that read
  exported data will not work. Busybee's gRPC client calls do not need any of
  these: deploy, start, cancel, messages, signals, jobs and variables all work.
- `bin/camunda`, the full app with webapps, does **not** boot with secondary
  storage `none` in 8.10.9. It fails with a missing `operateObjectMapper` bean.
  That is why the script uses `bin/broker`.
