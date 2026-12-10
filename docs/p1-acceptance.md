# P1 acceptance: 2026-12-10

Source `c01bb9690eac31ffd19c7584ad0c0f4150948761` completes the P1 client
compatibility work. All gates below ran from a clean detached worktree at that
revision with compiler `moonc v0.10.19+bee578715 (2026-11-02)` on Linux x86-64.

| Gate | Result | Evidence |
| --- | --- | --- |
| Native checks | Passed | `moon check --target native`; 55/55 unit tests |
| Local regressions | Passed | Smoke plus 25 suites in the [local log](acceptance/local-c01bb96.log), including the 128 MiB streaming run |
| External clients | Passed | [Compatibility report](acceptance/compatibility-c01bb96.json): AWS CLI 2.22.35, TLS MinIO `mc`, 50/50 Ceph cases and Nginx TLS proxy |
| Python SDK | Passed | Ten botocore/boto3 1.44.0 suites in the [SDK log](acceptance/sdk-c01bb96.log) |

The 128 MiB local streaming fixture completed in 21.036 s with peak server RSS
of 9,031,680 bytes, a 16,384-byte buffered window, 128 MiB bounded disk staging
and two concurrent uploads. This is a fixture observation, not a sustained-load
guarantee.

## Delivered behavior

- Presigned object `DELETE` joins `GET`, `HEAD` and `PUT`; CopyObject accepts
  CRC32/SHA-256 and returns the matching checksum.
- Default SDK `when_supported` checksums work through CRC32/SHA-256 headers or
  unsigned trailers, `Expect: 100-continue` and unsigned `aws-chunked` frames.
- Trailer declaration, uniqueness, presence, size and decoded-length checks are
  enforced. `aws-chunked` is removed from stored `Content-Encoding`.
- Checksum mode returns the stored whole-object SHA-256 only for full GET/HEAD
  responses, never for partial content.

Signed streaming chunks and signed trailers remain distinct: P1 accepts only
unsigned payload trailers. Signed streaming is implemented and validated as a
post-P1 change rather than part of this acceptance record.
