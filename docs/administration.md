# Offline storage administration

`scripts/admin.py` provides storage checks, backups, and restores using Python
3.9+ and its standard library on Linux. Stop the server before checking or
backing up a data directory. The tool takes the same exclusive `.lock` file
lock as the native server and fails immediately if the directory is in use.

## Check and back up

```bash
python3 scripts/admin.py check --root ./data
python3 scripts/admin.py backup --root ./data --output ./backup.tar
```

Both commands print a JSON report with bucket, current object, historical version, delete marker, queued event, and unfinished upload
counts. Failures print a JSON error to stderr and exit with status 1. Checking
does not repair or delete data; it may create the `.lock` file if absent.

Checks validate the current storage layout, object/metadata pairs, encoded
keys, ETag syntax, bucket creation records, bucket CORS rules, and unfinished upload manifests.
Custom `x-amz-meta-*` values are validated and preserved in current metadata,
historical version records and multipart initiation manifests. Use the matching
admin version for the optional `user-metadata` storage field; older tools
reject these extended records. See [custom metadata](metadata.md).
Standard `Cache-Control`, `Content-Disposition`, `Content-Encoding`,
`Content-Language` and `Expires` fields use the same validation and matching
tool requirement. Object and bucket ACL records and bucket tag sets are also
validated. Delete markers must not carry ACL, tag or metadata values.
Object tags are also validated and preserved in metadata, versions and upload
manifests. Use matching tools for the optional `tags` field; see [tagging](tagging.md).
Keys over 117 UTF-8 bytes use SHA-256 filenames with original UTF-8 mappings
under each bucket's `.keys` directory; shorter keys retain their legacy hex
filenames. Checks and backups validate and preserve these mappings. Keys support
up to 1024 UTF-8 bytes. Use this version of the server and administration tool
when opening storage containing long keys; older versions do not understand it.
Mappings may remain after object deletion and are removed with their bucket.
Bucket policies are validated against the server's supported public-read subset;
malformed, duplicate, or unsupported policy fields cause checks to fail.
Queued webhook events are validated against their filename IDs and JSON envelope.
Unfinished event journals and staged queue entries require server recovery first.
Version checks validate bucket settings, version records, unique IDs and ordering,
historical content, and consistency between the latest version and current cache.
New object and version records include SHA-256, including completed multipart
content. When the client declares CRC32, CRC32C or SHA256, records also preserve
the checksum value and `FULL_OBJECT`/`COMPOSITE` type for later S3 responses.
Checks and backups validate both the stored SHA-256 and object-checksum fields.
Legacy single-part content retains MD5 ETag checking; legacy multipart content
without SHA-256 produces an explicit warning. Backup archives also carry
per-file SHA-256.
Completed multipart objects and versions store bounded part sidecars. Checks
validate their ETag, ordering, count, size and optional CRC32/CRC32C/SHA256 checksums;
backups preserve them. Legacy multipart content without part metadata warns but
remains readable.
Partially written upload artifacts are preserved and reported as warnings.

Run `python3 scripts/admin.py scrub --root ./data` while stopped for a bounded-buffer
patrol reporting all detected corrupt payload paths. Scheduling and resource limits
are described in [inventory and integrity](storage-index.md). The derived SQLite
inventory is excluded from backups and rebuilt from storage at startup.

Backups include empty buckets, object content and metadata, all historical versions
and delete markers, versioning settings, bucket policies, bucket and object ACLs,
bucket tag sets, bucket CORS rules, creation records, unfinished multipart uploads,
and pending webhook deliveries. They preserve file and directory modification
times, including the fallback creation time used by older buckets. The process
lock and environment variables, including credentials, are excluded. Save server
configuration and credentials separately through your usual secure process.

The archive is an uncompressed tar containing a versioned JSON manifest and
regular data files. The manifest records each path, size, modification time in
nanoseconds, and file SHA-256. Files are copied in bounded chunks and checked
against the manifest before publishing the backup. Backup output must be
outside the source directory; existing paths are never overwritten. A temporary
archive is synced and then published with an atomic link. Backup files use
permissions `0600` and are not encrypted or authenticated; store them securely.

Unfinished object transactions and unknown storage files cause checks and
backups to fail. For transaction leftovers, start the server to run its recovery
first, then stop it and retry. A malformed committed transaction requires
investigation; the administration tool does not guess or discard it. Symlinks,
hard links, devices, and other special files are rejected.
Interrupted streaming uploads can leave private `.request-ID.tmp` files at
the data root after a crash. These contain uncommitted payloads; the server
removes them during startup recovery under the exclusive storage lock. The
offline tool refuses them until recovery runs, and never includes them in a
completed backup. Source and bucket directories must share a filesystem so
verified uploads can be atomically renamed into storage.

## Restore into a new directory

```bash
python3 scripts/admin.py restore --archive ./backup.tar --root ./restored-data
python3 scripts/admin.py check --root ./restored-data
MOON_S3_ROOT=./restored-data _build/native/debug/build/cmd/main/main.exe
```

Use the same credentials and other environment settings as the original server
if you want existing signed requests to remain usable. Confirm application
reads and listings before switching clients to the restored service.
Public-read grants are restored with the data. Enable credentials on the restored
server to enforce private buckets and restrict management access.
The webhook endpoint and signing secret are environment configuration, excluded
from backups. Restored queued events are delivered to the currently configured
endpoint when webhooks are enabled. Restoring an older backup can replay events
already received; receivers must deduplicate by eventId.

Restore requires a nonexistent destination and an existing parent directory.
It never replaces an existing data root, even an empty one or a symlink.
It stages data in a private sibling directory, verifies every size and SHA-256,
checks the storage layout, and restores modification times. Only then does it
publish the directory using Linux `renameat2(RENAME_NOREPLACE)` and sync its
parent. Validation failures remove staging data and leave the destination
absent. A missing `renameat2` implementation fails without publishing data.

Absolute paths, parent traversal, duplicate or unlisted archive entries,
symlinks, hard links, devices, missing files, and corrupt checksums are rejected.
Files restore with permissions `0600` and directories with `0700`, owned by the
user running the command; original ownership and permission bits are not copied.
Run restore as the account that will run the service.

The default maximum total restored file size is 1 TiB, and the maximum manifest
size is 16 MiB. Adjust the file limit explicitly when needed:

```bash
python3 scripts/admin.py restore --archive ./backup.tar --root ./restored-data \
  --max-bytes 2199023255552
```

Allow space for the full restored data alongside any original directory and
the archive. Multipart upload IDs and initiation times are preserved; expired
uploads remain subject to normal server cleanup when the restored server starts.
An upload's lifetime does not restart when restored.

## Scope and failure recovery

This is an offline backup of the current single-node storage format, not an
online snapshot, replication service, or repair command. Do not edit the data
directory directly while administration runs. The lock is advisory and cannot
prevent writes by unrelated tools. Checksums detect accidental corruption; they
do not prove that an archive came from a trusted source.

Data and directory syncing follow the same local Linux filesystem assumptions
as the server. An unexpected process kill may leave a private
`.moon-s3-backup-*` or `.moon-s3-restore-*` staging path; these are not completed
backups or restored data roots. After confirming no administration process is
using them, they may be removed and the command retried. A kill after publication
can leave a valid output despite no success report; inspect it before retrying.

Run the complete regression with:

```bash
python3 scripts/admin_regression.py
```
