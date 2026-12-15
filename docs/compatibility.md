# Client compatibility acceptance

The delivery target is a single-process, single-machine, local-disk service
using path-style URLs and SigV4. Compatibility means the explicit API subset
below with the pinned clients and settings in this document. It does not mean
all of Amazon S3, all commands of each client, or the complete Ceph suite.
New client versions need a new acceptance run.

## Pinned tools

| Tool | Version / identity | Accepted workflow |
| --- | --- | --- |
| Python SDK | botocore 1.44.0, boto3 1.44.0 | Ten SDK suites; 100 MiB multipart SHA-256 round trip |
| AWS CLI | 2.22.35, official Linux x86-64 archive | Bucket CRUD, file upload/download, CRC32C multipart upload, ListObjectsV2, copy, presign, multipart completion, object attributes, batch delete |
| MinIO `mc` | RELEASE.2025-04-16T18-13-26Z, commit `b00526b153a31b36767991a4f5ce2cced435ee8e` | TLS and plain HTTP: `mb`, default multipart `cp`, `cp --disable-multipart`, `cp --checksum CRC32|CRC32C|SHA256`, `pipe` stdin, `cat`, `stat`, recursive `ls`, server-side copy, individual `rm`, `rb` |
| Ceph `s3-tests` | commit `5b3987116eca0b4b8fa57d6b10f3db57bab196b6` | 50 original selected cases in `s3tests/functional/test_s3.py` |
| Nginx | 1.28.0-alpine, immutable image digest in the lock file | TLS signing, raw URI preservation, presign, Range, header/URI/body rejection |

[compatibility-lock.json](../scripts/compatibility-lock.json) records archive
SHA-256 digests, the complete Nginx image digest, the upstream commit, and all
50 Ceph node names. [compatibility-requirements.txt](../scripts/compatibility-requirements.txt)
pins the Python environment used for acceptance (Python 3.12.3 on Linux x86-64).
These are tested versions, not a claim that they are the latest releases.

## Reproduce

Requires the project's MoonBit toolchain, Python 3.12+, `uv`, Git, `unzip`,
OpenSSL, and a working Docker daemon. The TLS test uses Linux host networking;
run it on Linux x86-64. The installer downloads external tools into `/tmp`,
verifies binary archive hashes, checks out the pinned upstream source, and
creates an isolated Python environment. Existing upstream checkouts must be
clean and at the pinned revision. No client installation, credentials, or
data directory from the user's account is used.

```bash
/usr/bin/python3 scripts/install_compatibility.py
/usr/bin/python3 scripts/compatibility_regression.py \
  --report /tmp/moon-s3-compat/acceptance.json

python3 scripts/run_regressions.py --sdk
python3 scripts/delete_regression.py
```

Both installer and runner accept `--tools` and `--s3-tests` to choose other
test directories. The runner also accepts `--suite aws|mc|ceph|proxy`.
It builds the native server and starts a new authenticated service on an
ephemeral loopback port with disposable storage for each suite. It verifies
the AWS CLI version, `mc` binary hash/version, the pristine upstream commit,
and SDK versions. Nonzero commands, failed assertions, skipped Ceph cases,
and missing/extra Ceph test results fail acceptance. The JSON report records
tool identities, case selection, suite outcomes, duration, source revision,
and whether the tested working tree had changes. Tests run on an uncommitted
tree must be interpreted together with that patch.

Ceph test bodies and fixtures are unmodified. Its required main, alternate,
tenant and IAM fixture credentials all refer to the service's single account.
The selected cases exercise no cross-account permissions or tenant isolation.
Upstream cleanup uses real version listing and batch deletion; its optional
IAM cleanup is rejected by this server and caught by the upstream fixture.
This configuration provides no evidence of IAM compatibility.

## API boundary

| Area | Supported subset | Boundary |
| --- | --- | --- |
| Authentication | SigV4 header, signed AWS streaming chunks and trailers, and presigned GET/HEAD/PUT/DELETE | Path-style; no SigV2 or STS |
| Buckets | Create, list, head, delete; `GET ?location` | One local region: location is empty (`us-east-1`); no region provisioning or redirects |
| Listing | ListObjects V1/V2, prefix, delimiter, pagination, URL encoding; V1 marker and V2 cursor/start-after | XML character references preserve carriage returns in keys and markers; use `encoding-type=url` for characters XML 1.0 cannot represent. V1 includes owner; V2 `fetch-owner=true` returns the service owner `moonbit`; tokens do not provide a snapshot |
| Objects | PUT/GET/HEAD/DELETE, ETag, Content-Type, custom metadata, standard HTTP metadata, object tags, object attributes, object ACLs, one Range, read/write conditions, response header overrides | Custom metadata limited to 2 KiB ASCII; tags limited to ten pairs with the [documented profile](tagging.md); HTTP metadata limited to 8 KiB total and control-character-free; ACLs limited to owner/`AllUsers`/`AuthenticatedUsers`; only `STANDARD` storage class; no encryption |
| Copy | CopyObject and UploadPartCopy, source conditions/version selection; CopyObject COPY/REPLACE metadata and tags independently | CopyObject and copied part limit 5 GiB; part range must be explicit `bytes=first-last` or omitted; UploadPartCopy does not alter destination tags |
| Multipart | Initiate, upload/list parts, list uploads, complete, abort, startup recovery, expiration; CRC32/CRC32C/CRC64NVME/SHA256 part checksums and selectable completion types | 1–10000 parts; 5 MiB minimum except last; parts must fit request and shared staging limits; completion checksum rules are in Integrity |
| Batch delete | `POST /bucket?delete`, 1–1000 keys, optional VersionId, Quiet, per-key errors | At most 1 MiB XML; no conditional object fields, MFA, object-lock retention or batch-wide conditions |
| Integrity | Content-MD5; CRC32/CRC32C/CRC64NVME/SHA-256 headers or trailers; unsigned and SigV4-signed streaming chunks/trailers; multipart part and completion checksums; persisted checksums and SHA-256 fallback | Other algorithms rejected; CRC64NVME permits only `FULL_OBJECT` (default), SHA256 only `COMPOSITE`, CRC32/CRC32C both (default `COMPOSITE`); PUT/CopyObject persist `FULL_OBJECT`; Complete persists the initiated type and rejects a type or value mismatch with `400 BadDigest`; records without a declared checksum report the stored full-object SHA-256 |
| Settings | Bucket CORS, enable/suspend versioning, bucket tags, restricted public-read policies, policy status, restricted bucket ACLs | General IAM, lifecycle, replication and encryption configuration outside the contract |

`GetObjectAttributes` supports ETag, checksum, storage class, object size and
multipart parts. New completions store bounded part sidecars; `ObjectParts`
honors the max-parts and marker headers and reports total, next marker and
truncation. When an upload declares a checksum algorithm, UploadPart,
UploadPartCopy, ListParts, ListMultipartUploads and ObjectParts expose the
algorithm, type and per-part values; Complete validates supplied part checksums
and a supplied completion checksum. Older multipart objects retain only their
ETag count. Offline checks, backups and restores preserve checksum fields and
part sidecars.

Batch deletion validates the entire document before deleting any object.
After validation, entries execute sequentially under the mutation lock using
the same durable per-object transactions and webhook events as individual
deletes. It is not one atomic transaction: a process crash may leave a prefix
of the batch committed, and per-object storage failures appear as `Error`
entries in a 200 response. Quiet suppresses successes, not errors. Retry
with explicit VersionId when exact historical deletion matters; an unversioned
request to an enabled bucket creates a new delete marker on each retry.
XML support accepts the documented SDK structure, default S3 namespace,
optional declaration and XML text entities. DTDs, prefixed namespaces,
extensions and unknown elements are rejected.

For SDKs set `signature_version="s3v4"` and
`s3={"addressing_style": "path"}`. Default `when_supported` request/response
checksum behavior is accepted by boto3/botocore and AWS CLI; the CLI uses a
private path-style config. Do not supply encryption flags.
`x-amz-storage-class: STANDARD` is accepted; other storage classes return 501.
Custom and HTTP metadata follow the [documented limits](metadata.md). CRC32,
CRC32C, CRC64NVME and SHA-256 request checksums are verified from headers or
trailers, including `STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER` signatures.
`x-amz-checksum-mode: ENABLED` returns the persisted checksum and
`x-amz-checksum-type` on full GET/HEAD responses and omits checksums for partial
content. CopyObject calculates and returns the matching `FULL_OBJECT` checksum.

ACLs are a restricted compatibility subset rather than general AWS IAM:
only the canonical owner, `AllUsers` and `AuthenticatedUsers` grantees and the
five standard permissions are parsed. Public object reads and public bucket
listing use the matching `READ` grants. Canned ACLs and `x-amz-grant-*` headers
must be signed. See [access control](access-control.md).

`mc` uses `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` when uploading over plain HTTP;
those signed chunks are verified against the seed signature. HTTPS remains the
recommended transport and is covered by [the Nginx example](deployment.md#tls-reverse-proxy).
Default file-size-based multipart `cp`, `pipe` stdin uploads, and
`cp --checksum CRC32|CRC32C|SHA256` are covered over TLS and plain HTTP; the
HTTP path exercises signed streaming chunks and trailers. Mirror/sync and
advanced management commands remain outside this acceptance. `mc` may probe
`?object-lock`; the server explicitly rejects it with 501 and this pinned
client continues ordinary file operations. The local TLS regression uses a
temporary self-signed certificate and `--insecure`; use a trusted certificate
with verification in deployments.

## Acceptance results

The [checksum acceptance record](checksum-acceptance.md) verifies source
`194a178` against native checks, 26 local suites, ten SDK suites and the pinned
external clients. It covers object checksum persistence and CRC32C. CRC64NVME
and multipart `FULL_OBJECT`/`COMPOSITE` selection were added after that revision
and are covered by local and pinned SDK regression suites; a clean-revision
record is required when they are committed.

The [P1 acceptance record](p1-acceptance.md) verifies source `c01bb96` against
the pinned clients, ten SDK suites and the local regression set. It also records
the exact compatibility report and SDK log.

The post-P1 [signed streaming acceptance record](signed-streaming-acceptance.md)
verifies source `7b2eb97` against the local, SDK and external-client gates,
including a pinned real `minio-go` trailer round trip.

The [P0 acceptance record](p0-acceptance.md) verifies the expanded 50-case Ceph
selection and eight SDK suites on source `584cea4`, including V1 listing and
UploadPartCopy. The following checkpoint describes the earlier release.

Verified for v0.1.2 source `7e90110` with `moonc v1.0.0-rc1` on Linux x86-64; see the
[delivery acceptance record](acceptance.md) for reports:

- AWS CLI: upload/download bytes match, Unicode/space/plus keys round trip,
  copy, presigned GET, multipart completion, `GetObjectAttributes` part rows
  and batch cleanup succeed.
- `mc`: TLS file round trip and server-side copy match bytes, listing/stat,
  individual deletion and bucket removal succeed.
- Ceph: 33 selected cases pass, with zero failures, errors or skips. They
  cover ListObjectsV2 options, ETags, empty objects, CRUD, copy, multipart
  abort and successful/unsatisfiable Range requests.
- Nginx: Host and encoded/repeated-slash paths preserve signatures, Range
  and presigned URLs work; excessive individual/aggregate headers return
  400, excessive request lines 414, and oversized body declarations 413.
- Local regression additionally covers malformed batch XML without partial
  deletion, authentication, MD5 mismatch, Quiet, long keys, version deletion,
  marker restoration and persistence after restart.

Source `63a1d93`, including persisted multipart object attributes, passed the
same pinned clients and SDK suites on 2026-12-09:
[compatibility report](acceptance/compatibility-63a1d93.json) and
[SDK log](acceptance/sdk-63a1d93.log).

The single-machine delivery acceptance is complete, including deployment and
backup/restore on the current Linux host. Long-duration load, machine power-loss
durability and complete AWS compatibility are outside this acceptance scope.
