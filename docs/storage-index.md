# Inventory index and integrity

## Disk inventory

The server requires `libsqlite3.so.0` (Debian/Ubuntu package `libsqlite3-0`).
Docker images install it. The derived database is stored at
`DATA_ROOT/.inventory/index.sqlite`; payloads and transaction journals remain
the authoritative storage. Do not modify database files while the service runs.

Startup recovers storage and rebuilds the database, so legacy data, restores
and interrupted writes cannot leave a stale quota or key list. A damaged
database is discarded on restart. Unexpected files or symlinks in the index
directory are rejected. Backup/restore excludes this derived directory.

Object commits update the affected key and bucket byte total before removing
their journal. Multipart mutations update the affected upload. A failed update
invalidates the index; the next indexed operation recovers storage and rebuilds
before serving results. A successful payload commit followed by an index failure
can return an error; clients should inspect object state before retrying.

ListObjects V1 and V2 use ordered `(bucket, live, key)` queries. Keys are stored
as UTF-8 hex, preserving S3 byte order. V2 tokens encode the last object or common
prefix; inserting/deleting earlier keys does not shift subsequent pages.
Delimiter groups jump to the next indexed prefix instead of scanning descendants.
Tokens are cursors, not a snapshot: mutations after a page may affect later pages.
Old numeric offset tokens are accepted for migration but require walking that
offset. New clients should use returned tokens without interpreting them.

Each query returns at most 128 keys; each response contains at most 1000 entries.
SQLite's page cache is limited to 1 MiB with temporary data on disk. Startup still
enumerates storage and reads version metadata, and a write to a heavily versioned
key still reads that key's history. Version listing and multipart inventory retain
their existing directory-based implementations. These are not million-object
throughput guarantees.

## Content integrity patrol

New PUT, CopyObject and completed multipart objects persist a lowercase SHA-256
in the same metadata transaction as the payload. Historical versions and current
version caches preserve it. Public S3 ETags retain their existing MD5/multipart
semantics. This at-rest SHA-256 is separate from the client-declared object
checksum. When a PUT, CopyObject or completed multipart upload declares CRC32,
CRC32C or SHA256, its Base64 value and `FULL_OBJECT`/`COMPOSITE` type are stored
alongside the object and returned by checksum mode and `GetObjectAttributes`.
Objects without a declared checksum retain the SHA-256 response fallback.

Stop the service before checking storage:

```bash
python3 scripts/admin.py scrub --root ./data
```

The patrol uses 1 MiB buffers, reports all detected corrupt content paths in JSON
and exits nonzero on failure. `admin.py check`, backup and restore also validate
stored SHA-256. Legacy single-part objects retain MD5 checking; legacy multipart
objects without a stored checksum are explicitly listed as unverified. Rewriting
them creates a checksum for the rewritten bytes; it cannot prove their prior
integrity. Neither patrol nor checksum records repair damaged content. Restore a
verified backup after investigating a failure.

For scheduled offline checks, adapt `deploy/moon-s3-scrub.service` and `.timer`
to your installation paths/user. The unit limits CPU to 20%, memory to 256 MiB
and uses idle I/O priority. It refuses the data lock if the server is running;
schedule a maintenance stop before the timer, or run it manually. The timer
never stops or restarts an existing service automatically. Inspect its JSON
output and exit status with `journalctl -u moon-s3-scrub.service`.

## Verification

`python3 scripts/p0_regression.py` tests ranged/versioned part copying,
conditions, quotas, V1 pagination, mutation-safe V2 cursors, indexed query plans,
crash/index rebuilding and corruption of multipart/historical content.
`--sdk` adds boto3 part-copy and V1 paginator interoperability. The fixture uses
165 empty listing objects and small payloads. Existing storage and disk suites
cover publication errors, disk reserve refusal and interrupted transactions.
