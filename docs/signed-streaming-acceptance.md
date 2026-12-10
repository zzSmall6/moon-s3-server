# Signed streaming acceptance: 2026-12-10

Source `7b2eb9758d13bceecf55e91e330cec3fa007c3fc` completes the post-P1
SigV4 signed AWS streaming work. All gates below ran from a clean detached
worktree at that revision with compiler
`moonc v0.10.19+bee578715 (2026-11-02)` on Linux x86-64.

| Gate | Result | Evidence |
| --- | --- | --- |
| Native checks | Passed | `moon check --target native`; 57/57 unit tests |
| Local regressions | Passed | Smoke plus 25 suites in the [local log](acceptance/local-7b2eb97.log) |
| External clients | Passed | [Compatibility report](acceptance/compatibility-7b2eb97.json): AWS CLI 2.22.35, TLS and HTTP MinIO `mc`, 50/50 Ceph cases and Nginx TLS proxy |
| Python SDK | Passed | Ten botocore/boto3 1.44.0 suites in the [SDK log](acceptance/sdk-7b2eb97.log) |
| Real client trailer | Passed | [minio-go report](acceptance/signed-streaming-minio-go-7b2eb97.json): commit `f79cdb3d`, Go 1.26.0, CRC32 and SHA-256, 160000-byte round trips |

The 128 MiB local streaming fixture completed in 34.935 s with peak server RSS
of 8,355,840 bytes, a 16,384-byte buffered window, 128 MiB bounded disk staging
and two concurrent uploads. This is a fixture observation, not a sustained-load
guarantee.

The real-client gate is reproducible with
`python3 scripts/minio_go_signed_trailer_regression.py --go /path/to/go`.
The harness pins `github.com/minio/minio-go/v7`
`v7.4.2-0.20261209035508-f79cdb3dde98` and records the module checksum.

## Delivered behavior

- `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` validates each payload digest and the
  final zero-length chunk against the seed-to-final signature chain.
- `STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER` validates
  `x-amz-trailer-signature` over the exact received trailer text. Multiple
  declared CRC32/SHA-256 trailers are accepted.
- Missing or duplicate declared trailers, undeclared trailer names, oversized
  trailers, malformed signature lines, extra bytes after the final trailer and
  a missing final CRLF are rejected.
- A bad final-chunk or trailer signature returns 403. Every rejected upload
  leaves the previous object unchanged.
- `x-amz-trailer-signature` is matched case-insensitively. AWS chunked encoding
  is removed from stored `Content-Encoding`; decoded length is checked in every
  streaming mode.

The P1 record remains scoped to `c01bb96`; signed streaming is a post-P1 change.
