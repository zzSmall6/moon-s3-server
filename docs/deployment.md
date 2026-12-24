# Deployment and operations

The delivery target is one native process on one machine, storing objects on a
local disk and serving path-style S3 URLs. Authentication, storage recovery and
the data-directory lock apply equally to native and container deployments.

## Configuration files

Optional startup [bucket quotas](quotas.md) limit retained payload per bucket.
Use `bucket_quotas` in the JSON file or `MOON_S3_BUCKET_QUOTAS` to replace the
whole map through the environment. This is independent of the disk reserve
and in-flight staging limits described below.

Copy `deploy/config.example.json` to a local file, then start the server:

```bash
moon build cmd/main --target native --release
MOON_S3_CONFIG=./deploy/config.example.json \
  MOON_S3_ACCESS_KEY=local-access MOON_S3_SECRET_KEY=replace-this-secret \
  _build/native/release/build/cmd/main/main.exe
```

`MOON_S3_CONFIG` explicitly selects a UTF-8 JSON file of at most 64 KiB. With no
file selected, the existing defaults apply. Keys are lowercase versions of the
environment variable suffix: `root`, `listen`, `access_key`, `secret_key`,
`cors_origin`, `multipart_ttl_seconds`, `webhook_url`, `webhook_secret`,
`webhook_timeout_ms`, `shutdown_timeout_ms`, `max_request_bytes`,
`max_buffered_bytes`, `max_staged_bytes`, `min_free_disk_bytes`, `max_connections` and `request_timeout_ms`, plus the
structured `credentials` array for [multiple access keys](credentials.md). The timeout,
lifetime and resource-limit settings are JSON integers; credentials is an array of
objects, `bucket_quotas` is an object of byte limits, and the remaining settings are strings. Unknown keys,
duplicate keys, invalid types and unreadable files fail startup.

Environment variables override matching file values, including empty strings;
omitted file keys use the defaults below. Relative paths
are resolved against the process working directory. Credentials must both be
nonempty or both absent. A file can contain credentials, but environment or
platform secret injection is preferable; restrict file permissions if used.
Configuration is loaded once at startup; restart to apply changes.

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `MOON_S3_CONFIG` | Unset | JSON configuration file |
| `MOON_S3_ROOT` | `./data` | Data directory |
| `MOON_S3_LISTEN` | `127.0.0.1:9000` | Listen address |
| `MOON_S3_ACCESS_KEY` / `MOON_S3_SECRET_KEY` | Unset | Legacy SigV4 credential pair |
| `MOON_S3_CREDENTIALS` | Unset | JSON credential array |
| `MOON_S3_BUCKET_QUOTAS` | `{}` | Bucket names to retained-payload byte limits |
| `MOON_S3_CORS_ORIGIN` | `*` | Fallback origin without bucket CORS rules |
| `MOON_S3_MULTIPART_TTL_SECONDS` | `604800` | Upload lifetime |
| `MOON_S3_WEBHOOK_URL` / `MOON_S3_WEBHOOK_SECRET` | Unset | Event receiver and optional HMAC secret |
| `MOON_S3_WEBHOOK_TIMEOUT_MS` | `5000` | Callback timeout |
| `MOON_S3_SHUTDOWN_TIMEOUT_MS` | `10000` | Graceful shutdown deadline |
| `MOON_S3_MAX_REQUEST_BYTES` | `67108864` | Per-request body limit |
| `MOON_S3_MAX_BUFFERED_BYTES` | `134217728` | Shared upload windows and control-body buffers |
| `MOON_S3_MAX_STAGED_BYTES` | `536870912` | Shared in-flight upload payload on disk |
| `MOON_S3_MIN_FREE_DISK_BYTES` | `67108864` | Upload filesystem reserve |
| `MOON_S3_MAX_CONNECTIONS` | `128` | Concurrent connections |
| `MOON_S3_REQUEST_TIMEOUT_MS` | `30000` | Header and request deadlines |

`MOON_S3_SHUTDOWN_TIMEOUT_MS` defaults to `10000` and accepts 100–300000 ms.
`MOON_S3_WEBHOOK_TIMEOUT_MS` accepts 100–60000 ms; multipart TTL accepts
1–31536000 seconds. Invalid ranges fail startup.

Request bodies default to at most 64 MiB each (up to 512 MiB). Ordinary
PutObject and UploadPart requests stream to private files on the data-root
filesystem, with incremental SHA-256/MD5 and optional CRC32 checks. Each
receiving upload reserves a 16 KiB window (or the smaller per-request limit).
Disk writes finish before the next read, providing backpressure. Configuration
and other control bodies remain buffered in memory. The shared buffered-byte
budget defaults to 128 MiB (16 KiB–512 MiB), independently of the request limit.
It can be smaller than an upload: for example, a 32 KiB budget allows two
16 KiB windows while accepting 128 MiB uploads if the other limits permit.
This is a payload budget, not a process RSS limit: parsing, hashing, control
buffer copies and HTTP dependency buffers require additional memory. Fixed
Content-Length requests exceeding the per-request limit receive 413 immediately;
chunked requests are bounded while reading. Shared-budget exhaustion returns
503 SlowDown. Both responses close the connection. Limits apply before
authentication, and capacity is released on completion, error or timeout.

`min_free_disk_bytes` reserves 64 MiB of available filesystem capacity by
default (0–1 TiB, configured in bytes). PutObject and UploadPart check the
data-root filesystem before creating a staging file and before each chunk
write. Known Content-Length must fit above the reserve at admission; chunked
requests are checked incrementally. Insufficient capacity or an unavailable
capacity probe returns `507 InsufficientStorage` and closes the connection.
Existing objects/parts remain intact and staging resources are released.
Reads and deletions remain usable to reclaim space. The check uses `statvfs`
capacity available to the service user and accounts conservatively for its
outstanding chunk writes. Other processes, filesystem allocation granularity
and metadata can consume space after a check: this is best-effort admission
protection, not a filesystem quota. Copy, copied parts and multipart assembly
also check the reserve before payload writes and between chunks. Versioning
metadata, current-version cache refreshes and offline backups remain outside
this guard. A value of zero
removes the reserve but still requires capacity for the next payload write.

Authenticated metrics expose `moon_s3_disk_available_bytes` (fresh observation,
-1 on probe failure), `moon_s3_disk_min_free_bytes` and
`moon_s3_upload_disk_rejections_total`. Counters reset on restart.
Run `python3 scripts/disk_regression.py` for real-probe and controlled
capacity-failure acceptance without filling the host disk.

`max_staged_bytes` bounds all in-flight upload payloads on disk, including
completed bodies waiting for the mutation lock. It defaults to 512 MiB and
accepts 1–536870912 bytes. Exhaustion returns 503 SlowDown; it is not a disk
free-space guarantee or a quota for committed objects. Allow additional room
for object history, multipart parts, transactions and backups. File-system
write errors fail the request without publishing its staged body.

Temporary `.request-ID.tmp` files use mode 0600 at the data root. Authentication,
digests and write conditions must succeed before the file is renamed into
the existing journaled transaction or multipart part. A failed upload preserves
the prior object/part. The staging file is synced before publication; completed
part renames also sync the upload directory. Disconnects, errors and timeouts
remove temporary files; startup under the exclusive data lock discards files
left by a process crash. Offline admin refuses unfinished staging files: start
the server for recovery, stop it, then retry. Startup rejects non-regular or
invalidly named request staging entries. Data-root and bucket storage must be
on the same filesystem for these atomic renames.

`python3 scripts/streaming_regression.py --report /tmp/streaming.json` validates
128 MiB uploads with a 32 KiB shared memory budget, samples the Linux server's
RSS and upload gauges, verifies SHA-256/MD5/CRC32, and tests two concurrent
large uploads. It also exercises truncated/chunked requests, timeout cleanup,
disk/window budget exhaustion, version conditions, existing-part preservation
and process-kill recovery. The output is local evidence, not a throughput SLA
or a process-memory bound for arbitrary workloads.

`max_connections` defaults to 128 (range 1–4096); excess connections are closed.
`request_timeout_ms` defaults to 30000 (range 100–3600000) and bounds each header
read, then separately bounds request handling including body reads, lock waits
and response writes. Timeout closes the connection; a write may have committed,
so clients must inspect object state before retrying a conditional operation.
Metadata rejects control characters, Content-Type over 1024 UTF-8 bytes and
parsed request headers/target over 16 KiB. The HTTP dependency parses headers
before this size check; also configure a raw header-size limit at the reverse
proxy. Upload part sizes must fit the configured request limit. Use
`python3 scripts/safety_regression.py` to verify rejection and cleanup behavior.

Unsupported S3 subresources (including lifecycle, website, replication, object
lock/retention and encryption configuration), encryption, and checksum
algorithms other than CRC32/CRC32C/CRC64NVME/SHA-256 receive 501 without
changing objects. Custom metadata follows the [2 KiB ASCII profile](metadata.md).
Unknown query parameters are rejected; `x-id` is accepted for SDK operation IDs.
Content-MD5 mismatch returns BadDigest, and malformed digests return
InvalidDigest. Object keys and query strings require valid percent encoding and
UTF-8.
CRC32/CRC32C/CRC64NVME use S3 big-endian Base64; SHA-256 uses the 32-byte digest.
Present checksums are verified, including SDK-generated CORS and policy
checksums. A CRC32/CRC32C/CRC64NVME/SHA-256 declaration requires its matching
digest, from a header or an unsigned/SigV4-signed `aws-chunked` trailer. Signed
chunks verify the seed-to-final signature chain; signed trailers also verify
`x-amz-trailer-signature`; decoded lengths are always checked. Multipart
initiation accepts `x-amz-checksum-type`: CRC64NVME permits only `FULL_OBJECT`
(default), SHA256 only `COMPOSITE`, and CRC32/CRC32C both (`COMPOSITE` default).
Complete rejects a type or value mismatch with `400 BadDigest`.
`ChecksumMode=ENABLED` returns the persisted checksum and `x-amz-checksum-type`
on full GET/HEAD responses and omits checksums for partial content. Objects
without a declared checksum fall back to the stored full-object SHA-256.

Object PUT, CopyObject, DELETE and multipart completion support If-Match and
If-None-Match under the mutation lock. If-Match accepts strong ETags or `*`;
If-None-Match supports `*` only. Failed conditions return 412 without mutating
objects or consuming multipart uploads. Date conditions on writes and conditions
on multipart initiation/part upload/abort are rejected. Read conditions retain
their existing behavior.

## Shutdown and restart

Send SIGTERM or SIGINT to begin draining. The server closes its listener and
idle connections, completes requests already being handled, and closes their
connections instead of accepting another keep-alive request. After the drain
deadline, remaining requests are cancelled. Interrupted storage transactions
are handled by recovery on the next startup. A successful shutdown exits with
status 0, including when the drain deadline expires; inspect `shutdown_timeout`
logs to detect interrupted requests. Clients should retry interrupted operations
using their usual S3 retry rules and check the resulting object state.

Webhook delivery stops during shutdown; unacknowledged events stay in the
durable queue and may be delivered again after restart. Receivers must deduplicate
by event ID. The data-directory lock remains held until request tasks and the
webhook worker have stopped. Do not start an offline backup before the process
has exited. The deadline bounds request draining; filesystem cleanup or blocked
disk I/O can extend total shutdown time. Configure an external stop timeout with
headroom (Compose uses 15 seconds for a 10-second drain).

## Logs and metrics

The server writes one flushed JSON record per line to stdout. Every record has
`timestamp_ms` (Unix milliseconds), `level` and `event`. Startup and shutdown
records carry a message. `request_completed` records include `request_id`,
`method`, HTTP `status`, `duration_ms` and `cancelled`. The response header
`x-moon-request-id` allows correlation within one process lifetime. IDs reset
on restart. Status 0 means no response headers were successfully sent.
Request paths, query strings, authorization headers, bodies and credentials
are excluded from request logs. Lifecycle diagnostics can include configured
listen/data paths and storage recovery errors. Route stdout to your log
collector and configure retention there.

`GET /healthz` is an unauthenticated liveness check. It becomes available after
recovery completes. During draining, the listener is closed.
`GET /metrics` (or `HEAD`) exposes Prometheus text and uses the same SigV4
authentication as S3 requests. With authentication disabled, metrics are public.
Query parameters and other methods are unsupported. A scraper must sign its
requests or use a trusted signing proxy; ordinary unauthenticated Prometheus
scraping is rejected when credentials are enabled.
The top-level paths `/healthz` and `/metrics` are reserved for operations;
use other names for S3 buckets.

Metrics include uptime, draining state, open connections, active requests,
completed requests by HTTP status, request exception count, and total/count of
request durations. Counters reset on restart. The metrics request itself is
active while rendering and becomes completed after its response. Durations
include body reads, lock waits and response writes. These metrics describe the
HTTP process; they do not report disk capacity or persisted object inventory.
Labels contain only HTTP statuses, never bucket names or object keys.
`moon_s3_buffered_request_bytes` exposes the reserved body payload budget.
It includes fixed upload windows while receiving and buffered control bodies.
`moon_s3_staged_request_bytes` reports in-flight upload payload bytes on disk.
Both return to zero after requests finish; they do not measure total storage.

## Docker

The Dockerfile packages a native **Linux** release binary built locally with
the tested MoonBit toolchain (`moon 0.1.20261126`). Build on the same CPU
architecture as the image target, with glibc compatible with Debian Bookworm
(2.36 or older). This keeps compiler installation separate from deployment;
the image contains only the server and runtime dependencies. Cross-compilation
and macOS/Windows host binaries are not supported by this packaging workflow.

```bash
moon build cmd/main --target native --release
docker build -t moon-s3-server:local .
docker run -d --name moon-s3 --stop-timeout 15 \
  -p 127.0.0.1:9000:9000 -v moon-s3-data:/data \
  -e MOON_S3_ACCESS_KEY=local-access \
  -e MOON_S3_SECRET_KEY=replace-this-secret moon-s3-server:local
docker logs moon-s3
docker stop moon-s3
```

Run `python3 scripts/docker_smoke.py` after building the image to check its
health check, nonroot execution, signed requests, shutdown and persistence.

Or export both credential variables and use `docker compose up --build -d`
after building the binary. Compose requires credentials, uses a named volume
and binds the host port to localhost. The image runs as UID/GID 10001 and uses
SIGTERM as its stop signal. Ensure bind-mounted data directories are writable
by that UID. The health check expects the default container port 9000; override
it if changing the container listen address. HTTPS webhook delivery requires
trusted CA certificates, included in the image.

To load a file inside Docker, mount it read-only under `/etc/moon-s3/config.json`
and set `MOON_S3_CONFIG` to that path. The image's `MOON_S3_ROOT=/data` and
`MOON_S3_LISTEN=0.0.0.0:9000` override file settings unless explicitly changed.
The Docker build context includes only the compiled binary; local proposals,
credentials, configuration files and storage data are excluded.

For access beyond localhost, place a TLS reverse proxy in front of the server
and preserve Host, path, query and signed headers. Set request size/time limits
to match multipart usage. Bound concurrent uploads, staging disk usage and
part sizes through server settings, the proxy and container resource
limits. Keep data on a durable local filesystem and follow
[offline backup and restore](administration.md). The Web console runs as a
separate process; see [console deployment](console.md).
Version 0.1.2 passed deployment and recovery acceptance on the current Linux host;
see the [acceptance record](acceptance.md). Repeat the
[deployment recovery drill](recovery-drill.md) when changing machines or storage.

## TLS reverse proxy

[deploy/nginx.conf](../deploy/nginx.conf) is a complete Nginx configuration
tested with the image digest in [compatibility-lock.json](../scripts/compatibility-lock.json).
It expects the backend on `127.0.0.1:9000` and listens on `127.0.0.1:8443`.
Install a trusted certificate at `/etc/nginx/tls/fullchain.pem` and its key at
`/etc/nginx/tls/privkey.pem`. Change the TLS listen address to the intended
interface for remote access; keep the backend bound to loopback or a private
container network. Run `nginx -t -c /absolute/path/to/deploy/nginx.conf` before
loading it. When Nginx runs in a separate container, replace the upstream with
the S3 service address; `127.0.0.1` refers to that container unless using host
networking on Linux.

The proxy preserves the original Host (including port) and raw request URI;
do not add a URI suffix to `proxy_pass`, rewrite paths, merge slashes in the
upstream URL, or replace Host with the backend hostname. Generate presigned
URLs against the public HTTPS origin. The sample disables access logs so
temporary credentials in query strings are not logged. Adapt error-log
collection and retention to your environment; Nginx diagnostics may contain
request targets.

The proxy allocates a 1 KiB initial header buffer and at most two 4 KiB large
header buffers. A request line or individual header exceeding 4 KiB is rejected;
many smaller headers are also bounded by the available buffers. These limits
apply before the MoonBit HTTP parser, whose own check runs after parsing.
Tests cover both individual and aggregate header overflow, request line 414,
and body 413. The 64 MiB body limit matches the server's default per-request
limit. Request buffering is disabled. Change both request-size limits together
if needed, including multipart part sizes. Object/part payloads stream to
bounded disk staging; control bodies still use bounded memory. Proxy timeouts measure inactivity; server deadlines
still bound each header read and request handler.

`mc cp` over HTTP uses SigV4 signed streaming, which the server verifies.
HTTPS through this proxy remains the recommended transport; the acceptance
suite covers both plain HTTP signed streaming and TLS with ordinary file
uploads using `--disable-multipart`. See the
[tested client workflows](compatibility.md). The regression generates a
temporary self-signed certificate and uses `mc --insecure` only for that local
test. Deployments should use trusted certificates and normal verification.
