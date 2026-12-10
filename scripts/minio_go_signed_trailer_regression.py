#!/usr/bin/env python3
import argparse
import datetime
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

from auth_regression import ACCESS_KEY, SECRET_KEY
from operations_regression import PROJECT, free_port, running


HARNESS = PROJECT / "scripts/minio_go_signed_trailer_check"
EXPECTED_COMMIT = "f79cdb3dde9847af34009f1847d6453cc45c02ad"
EXPECTED_VERSION = "v7.4.2-0.20261209035508-f79cdb3dde98"


def main():
    parser = argparse.ArgumentParser(description="Verify real minio-go signed AWS streaming trailers.")
    parser.add_argument("--go", default=shutil.which("go"), help="Go 1.26 toolchain")
    parser.add_argument("--report", type=pathlib.Path)
    args = parser.parse_args()
    if not args.go:
        raise SystemExit("Go 1.26 toolchain not found")
    subprocess.run(["moon", "build", "cmd/main", "--target", "native"], cwd=PROJECT, check=True)
    revision = subprocess.run(["git", "rev-parse", "HEAD"], cwd=PROJECT, capture_output=True, text=True, check=True).stdout.strip()
    tracked_changes = bool(subprocess.run(
        ["git", "status", "--porcelain"], cwd=PROJECT, capture_output=True, text=True, check=True).stdout.strip())
    environment = {name: value for name, value in os.environ.items() if not name.startswith("MOON_S3_")}
    environment.update({"NO_PROXY": "*", "no_proxy": "*", "GOTOOLCHAIN": "local"})
    with tempfile.TemporaryDirectory(prefix="moon-s3-minio-go-trailer-") as temporary:
        directory = pathlib.Path(temporary)
        settings = dict(root=str(directory / "data"), listen=f"127.0.0.1:{free_port()}",
                        access_key=ACCESS_KEY, secret_key=SECRET_KEY)
        with running(directory, settings) as (_, port, _):
            result = subprocess.run(
                [args.go, "run", ".", f"127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY],
                cwd=HARNESS, env=environment, capture_output=True, text=True, timeout=300)
    if result.returncode:
        sys.stderr.write(result.stdout)
        sys.stderr.write(result.stderr)
        raise SystemExit(result.returncode)
    passed = json.loads(result.stdout)
    assert passed["status"] == "passed"
    assert passed["minio_version"] == EXPECTED_VERSION
    assert EXPECTED_COMMIT[:12] in EXPECTED_VERSION
    assert passed["bytes"] == 160000
    assert [item["algorithm"] for item in passed["round_trips"]] == ["CRC32", "SHA256"]
    assert all(item["passed"] for item in passed["round_trips"])
    assert [item["trailer"] for item in passed["wire"]] == ["x-amz-checksum-crc32", "x-amz-checksum-sha256"]
    assert all(item["payload_mode"] == "STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER" for item in passed["wire"])
    report = {
        "timestamp": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "status": "passed",
        "revision": revision,
        "tracked_changes": tracked_changes,
        "client": {
            "library": "github.com/minio/minio-go/v7",
            "version": passed["minio_version"],
            "module_checksum": passed["minio_module_checksum"],
            "commit": EXPECTED_COMMIT,
            "go": subprocess.run([args.go, "version"], capture_output=True, text=True, check=True).stdout.strip(),
            "harness_sha256": {
                path.name: hashlib.sha256(path.read_bytes()).hexdigest()
                for path in [HARNESS / "main.go", HARNESS / "go.mod", HARNESS / "go.sum"]
            },
        },
        "wire": passed["wire"],
        "round_trips": passed["round_trips"],
    }
    if args.report:
        args.report.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
