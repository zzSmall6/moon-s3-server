# moon-s3-server

A small S3-compatible object storage server written in MoonBit for local
development, CI and private deployments. Single machine, local disk,
path-style URLs.

**Version:** `0.1.5`; see [validation records](docs/acceptance.md) and [compatibility limits](docs/compatibility.md).

## Features

- Bucket/object CRUD, batch delete, indexed ListObjects V1/V2, Range and conditional requests.
- SigV4, SigV4 signed streaming chunks and trailers, presigned GET/HEAD/PUT/DELETE URLs, multiple access keys and per-key bucket permissions.
- Resumable multipart uploads with CRC32/CRC32C/CRC64NVME/SHA256 part checksums, selectable `FULL_OBJECT`/`COMPOSITE` completion types, UploadPartCopy, versioning, server-side copy, metadata, [tags](docs/tagging.md), ACLs, object attributes and HTTP metadata.
- Bucket tags, policy status, response header overrides and CRC32/CRC32C/CRC64NVME/SHA-256 request checksums in headers or trailers; checksum mode and attributes return persisted values.
- Bucket payload quotas, bounded disk staging and a configurable free-space reserve.
- Bucket CORS, restricted public-read policies and durable event webhooks.
- Transaction recovery, SHA-256 integrity patrol, offline backup/restore, CLI and Web console.
- JSON configuration, graceful shutdown, logs, metrics and Docker packaging.

`0.1.5` adds CRC64NVME, multipart `FULL_OBJECT`/`COMPOSITE` checksum types and
persisted checksum metadata across copies, versions and offline tools. See
[release notes](docs/release-notes.md).

## Quick start

Requires [MoonBit](https://www.moonbitlang.com/download/) with
**`moonc >= 1.0.0-rc1`**. CI pins `moonc v1.0.0-rc1+3c0520448`
and `moon 0.1.20261126`; see [toolchain setup](docs/releasing.md#toolchain).
Native runtime requires `libsqlite3.so.0` (`libsqlite3-0` on Debian/Ubuntu).

```bash
git clone https://github.com/zzSmall6/moon-s3-server.git
cd moon-s3-server
moon build cmd/main --target native
MOON_S3_ROOT=./data MOON_S3_LISTEN=127.0.0.1:9000 \
  _build/native/debug/build/cmd/main/main.exe
```

In another terminal:

```bash
curl --noproxy '*' -X PUT http://127.0.0.1:9000/demo
printf 'Hello MoonBit!\n' > hello.txt
curl --noproxy '*' -X PUT --data-binary @hello.txt http://127.0.0.1:9000/demo/hello.txt
curl --noproxy '*' http://127.0.0.1:9000/demo/hello.txt
```

Without credentials, access is anonymous. Set `MOON_S3_ACCESS_KEY` and
`MOON_S3_SECRET_KEY`, or configure [multiple keys](docs/credentials.md),
before sharing the service. Use a trusted network and TLS for remote access.
See [configuration and deployment](docs/deployment.md).

## Compatibility and limits

Tested with boto3/botocore `1.44.0`, AWS CLI `2.22.35`, TLS and HTTP MinIO `mc`
and selected Ceph cases. Use SigV4 and path-style addressing; SDK default
`when_supported` checksum behavior is accepted. See the
[exact API boundary](docs/compatibility.md).

- One process per data directory; no distributed storage or online backup.
- No general IAM, encryption or STS. ACLs cover the owner, `AllUsers` and `AuthenticatedUsers` with the standard five permissions.
- Object keys: 1–1024 UTF-8 bytes. Custom metadata: 2 KiB of ASCII key/value data.
- Request bodies default to 64 MiB (configurable up to 512 MiB); use multipart for larger objects.
- Process-crash recovery is tested on Linux; power-loss durability and sustained-load guarantees are outside the acceptance scope.

## Tools and development

For a self-contained runnable example (build, start, upload/download, list
and delete, then clean up temporary data):

```bash
bash scripts/smoke.sh
```

To check the compiler and run all local tests:

```bash
moonc -v
python3 scripts/moon_s3.py --help
moon test --target native
moon info && moon fmt
python3 scripts/run_regressions.py
```

The [CLI](docs/cli.md), [Web console](docs/console.md) and
[offline administration](docs/administration.md) guides cover daily operations.
See [inventory and integrity](docs/storage-index.md) for resource limits and patrol setup.
CI runs native checks and all local suites; external compatibility and release
packaging use manual workflows. See [releasing](docs/releasing.md) and the
[deployment recovery drill](docs/recovery-drill.md).

## License

[Apache-2.0](LICENSE).
