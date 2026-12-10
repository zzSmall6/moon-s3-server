# Signed streaming acceptance candidate: 2026-12-10

This record covers SigV4 signed AWS streaming chunks and trailers on top of
source `c01bb9690eac31ffd19c7584ad0c0f4150948761`. It is a **candidate**, not a
clean-revision acceptance: the tests ran from that base revision plus tracked
working-tree changes. The tested runtime and regression diff SHA-256 is
`fbbc4e0d50b080a7c9c34918ae4dee6eddb7fe482f2ee9ea58deeafb2a555b46`.

| Gate | Result | Evidence |
| --- | --- | --- |
| Native checks | Passed | `moon check --target native`; 57/57 unit tests |
| Local regressions | Passed | Smoke plus 25 suites in the [local log](acceptance/local-signed-streaming-candidate.log) |
| External clients | Passed | [Compatibility report](acceptance/compatibility-signed-streaming-candidate.json): AWS CLI 2.22.35, TLS and HTTP MinIO `mc`, 50/50 Ceph cases and Nginx TLS proxy |
| Python SDK | Passed | Ten botocore/boto3 1.44.0 suites in the [SDK log](acceptance/sdk-signed-streaming-candidate.log) |
| Real client trailer | Passed | [minio-go report](acceptance/signed-streaming-minio-go-candidate.json): commit `f79cdb3d`, Go 1.26.0, CRC32 and SHA-256, 160000-byte round trips |

The 128 MiB local streaming fixture completed in 20.958 s with peak server RSS
of 8,052,736 bytes, a 16,384-byte buffered window, 128 MiB bounded disk staging
and two concurrent uploads. This is a fixture observation, not a sustained-load
guarantee.

The real-client gate is reproducible with
`python3 scripts/minio_go_signed_trailer_regression.py --go /path/to/go`.
The harness pins `github.com/minio/minio-go/v7`
`v7.4.2-0.20261209035508-f79cdb3dde98` and records the module checksum.

## Protocol checks

- Signed chunks validate each payload digest and the final zero-length chunk
  against the seed-to-final signature chain.
- Signed trailers validate `x-amz-trailer-signature` over the exact received
  trailer text. Multiple declared CRC32/SHA-256 trailers are accepted.
- Missing or duplicate declared trailers, undeclared trailer names, oversized
  trailers, malformed signature lines, extra bytes after the final trailer and
  a missing final CRLF are rejected.
- A bad final-chunk or trailer signature returns 403. Every rejected upload
  leaves the previous object unchanged.
- `x-amz-trailer-signature` is matched case-insensitively. AWS chunked encoding
  is removed from stored `Content-Encoding`; decoded length is checked in every
  streaming mode.

## Promotion

Commit the candidate, rerun this gate set from a clean detached worktree at the
new revision, and archive revision-named reports. The P1 record remains scoped to
`c01bb96`; signed streaming is a post-P1 change. Do not publish this candidate as
a delivery acceptance record.
