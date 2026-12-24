# v0.1.5

## Release hardening

- Lock the official versioned archive URLs for the verified MoonBit toolchain,
  keeping `moon 0.1.20261126` and `moonc v1.0.0-rc1+3c0520448` reproducible
  without relying on moving `latest` downloads.
- Update JSON parsing calls for the current core API while retaining duplicate
  key rejection and the existing accepted document shapes.

## Object checksum persistence

- PUT, CopyObject and multipart completion now persist the declared checksum
  algorithm, Base64 value and `FULL_OBJECT` or `COMPOSITE` type with the object
  and its historical versions. GET/HEAD checksum mode and GetObjectAttributes
  return the persisted algorithm and type. Records without these fields retain
  the existing full-object SHA-256 fallback.
- Offline checks, backups and restores validate and preserve the new fields.

## CRC64NVME and multipart checksum types

- CRC64NVME uses S3's 8-byte big-endian Base64 form. PUT and UploadPart verify
  it from headers, unsigned trailers and SigV4-signed trailers; CopyObject and
  UploadPartCopy compute it; checksum mode, checksum attributes, multipart
  listings and version history return or preserve it.
- Multipart initiation accepts `x-amz-checksum-type`: CRC64NVME permits only
  `FULL_OBJECT` (default), SHA256 only `COMPOSITE`, and CRC32/CRC32C both with a
  `COMPOSITE` default. Complete computes a missing completion checksum, rejects
  a type or value mismatch with `400 BadDigest`, and persists the checksum and
  type. ListParts, ListMultipartUploads, GetObjectAttributes and ObjectParts
  expose them.
- Offline checks, backups and restores validate and preserve CRC64NVME,
  checksum types and legacy manifests without an explicit type.

## P2 CRC32C and multipart clients

- CRC32C request checksums are verified from headers and unsigned or SigV4
  signed trailers, with the same S3 big-endian Base64 representation as CRC32.
- Multipart initiation, UploadPart, UploadPartCopy, ListParts, Complete and
  ObjectParts support CRC32C. Complete validates supplied part checksums and a
  composite completion checksum, then returns the composite checksum.
- Pinned MinIO `mc` now completes default multipart `cp`, `pipe` stdin uploads,
  and `cp --checksum CRC32C` over both TLS and plain HTTP. The compatibility
  harness covers a 20 MiB multipart file, stdin pipe, CRC32/CRC32C/SHA256
  single-part uploads and CRC32C multipart.
- Offline storage inspection accepts and preserves CRC32C multipart records.

## P1 client compatibility

- Presigned object DELETE joins GET/HEAD/PUT; CopyObject accepts CRC32/SHA256
  checksum algorithms and returns the matching checksum.
- Default SDK `when_supported` checksum behavior works without opt-out:
  CRC32/SHA256 checksum headers and unsigned trailers are verified,
  `Expect: 100-continue` is supported, and `aws-chunked` payload trailers are
  decoded with trailer-size and decoded-length checks.
- Checksum-mode responses include the stored full-object SHA-256 only on full
  GET/HEAD responses; partial responses omit it so SDK response validation does
  not compare a whole-object digest with range bytes.
- `STREAMING-UNSIGNED-PAYLOAD-TRAILER` is supported.

## Signed AWS streaming

- `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` signed chunks are verified through the
  seed-to-final signature chain, enabling MinIO `mc` uploads over plain HTTP.
- `STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER` verifies both the chunk chain
  and `x-amz-trailer-signature`. Pinned `mc cp --checksum CRC32|CRC32C|SHA256` over
  plain HTTP and a real `minio-go` round trip exercise signed trailers. TLS
  checksum uploads remain covered by the same `mc` suite. Other checksum
  algorithms remain outside the compatibility boundary.

## Multipart part checksums

- Multipart initiation accepts `x-amz-checksum-algorithm` for all four
  algorithms; UploadPart, UploadPartCopy, ListParts and ObjectParts report
  per-part values; Complete validates part checksums and a supplied completion
  checksum before persisting the selected checksum and type.
- Part metadata records remain compatible with older three-column rows and are
  bounded at 2 MiB.

# v0.1.4

## Object-key identity fix

- Escape carriage returns as XML character references so distinct CR, LF and
  CRLF keys remain distinct after standard XML parsing, including list markers.
- Small-fixture regressions cover V1/V2 and version pagination followed by GET
  of distinct payloads using Botocore 1.44.0, with URL encoding and plain XML.
- Earlier acceptance records describe their recorded revisions. This fix still
  requires renewed delivery acceptance; publication is not acceptance approval.

## Object tagging

- Get/Put/DeleteObjectTagging with version isolation and journal recovery.
- Signed tags on PUT/multipart initiation; independent COPY/REPLACE tag rules
  on CopyObject. Tags survive offline backup/restore and do not change payload
  quotas, ETag or version identity. See [limits and examples](tagging.md).
- The new small-fixture suite adds SDK and metadata-publication failure tests.
  Earlier release and P0 reports identify their original source commits.

## P0 improvements

- UploadPartCopy with bounded buffers, source conditions/version selection,
  destination quota and disk admission; ListObjects V1 marker pagination.
- Derived SQLite inventory, cursor-based V2 pagination and incremental bucket
  quota totals, rebuilt on startup/recovery. Runtime requires `libsqlite3.so.0`.
- Transactional content SHA-256, offline `admin.py scrub`, corruption reports
  and resource-limited scheduling examples. See [storage details](storage-index.md).
- External selection expands to 50 Ceph cases and eight SDK suites. Existing
  release records remain available; the new [P0 acceptance](p0-acceptance.md)
  verifies source `584cea4` and its matching deployment bundle.

## Delivery toolchain update

Version 0.1.3 pinned `moonc v1.0.0-rc1+3c0520448`, satisfying the
`moonc >= 1.0.0-rc1` delivery requirement. Run `bash scripts/smoke.sh` for
the self-contained runnable example. The package includes the updated README
and [delivery acceptance records](acceptance.md). The only runtime source
change since published 0.1.2 uses the current buffer-write API with unchanged
upload behavior.

## Included from 0.1.2

- Custom `x-amz-meta-*` metadata on PUT and multipart initiation, returned by
  GET/HEAD/Range and historical reads. CopyObject supports COPY/REPLACE.
  Metadata survives recovery and backup/restore; the limit is 2 KiB of ASCII
  key/value data. See [metadata](metadata.md).
- Optional per-bucket retained-payload quotas cover objects, historical
  versions and unfinished multipart parts. Concurrent writes check projected
  usage before publication; excess writes return `403 QuotaExceeded`.
  Metrics expose usage and remaining capacity. See [quotas](quotas.md).

## Upgrade and limits

Stop the server and verify an offline backup before upgrading. Retain matching
server and admin tools: older versions cannot safely handle every current
storage layout or metadata record. See [administration](administration.md).

Earlier [single-machine delivery acceptance records](acceptance.md) identify their source revisions. Compatibility is
the [documented S3 subset](compatibility.md), without general IAM/ACL,
encryption, distributed storage or online backup. Quotas count retained payload,
not physical allocation; startup rebuilds and deep per-key histories still incur scans.
Allow disk space for staging, transaction copies, history and backups.

## Previous version

`0.1.1` introduced multiple credentials and bucket permissions, streaming
uploads with bounded staging, and a configurable free-disk reserve. These
features remain available in subsequent releases.
