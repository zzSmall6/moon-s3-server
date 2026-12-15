# Checksum acceptance: 2026-12-15

Source `194a1789079cb4bfad334a1fd6dea363e0eb230a` completes persisted object
checksums and CRC32C multipart client support. All gates below ran from a clean
detached worktree at that revision with compiler
`moonc v0.10.19+bee578715 (2026-11-02)` on Linux x86-64.

| Gate | Result | Evidence |
| --- | --- | --- |
| Native checks | Passed | `moon check --target native`; 60/60 unit tests |
| Local regressions | Passed | Smoke plus 26 suites in the [local log](acceptance/local-194a178.log), including the 128 MiB streaming run |
| External clients | Passed | [Compatibility report](acceptance/compatibility-194a178.json): AWS CLI 2.22.35, TLS and HTTP MinIO `mc`, 50/50 Ceph cases and Nginx TLS proxy |
| Python SDK | Passed | Ten botocore/boto3 1.44.0 suites in the [SDK log](acceptance/sdk-194a178.log) |

The 128 MiB local streaming fixture completed in 60.621 s with peak server RSS
of 9,277,440 bytes, a 16,384-byte buffered window, 128 MiB bounded disk staging
and two concurrent uploads. This is a fixture observation, not a sustained-load
guarantee.

## Delivered behavior

- PUT, CopyObject and completed multipart objects persist the declared checksum
  algorithm, Base64 value and `FULL_OBJECT` or `COMPOSITE` type with the current
  object and historical versions. Checksum mode and `GetObjectAttributes` return
  the persisted algorithm and type; legacy records retain the full-object
  SHA-256 fallback.
- CRC32C request checksums are verified from headers and unsigned or SigV4
  signed trailers, with S3 big-endian Base64 encoding. Multipart initiation,
  UploadPart, UploadPartCopy, ListParts, Complete and ObjectParts support
  CRC32C, and Complete validates part and composite checksums before persisting
  the completed checksum.
- Offline checks, backups and restores validate and preserve object checksum
  fields, CRC32C multipart records and bounded part sidecars.

CRC64NVME and selectable multipart checksum types (`FULL_OBJECT`/`COMPOSITE`)
were added after `194a178` and are not covered by this record; they require a
new clean-revision acceptance after they are committed.
