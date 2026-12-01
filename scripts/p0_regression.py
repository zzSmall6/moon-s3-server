#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
import pathlib
import sqlite3
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from auth_regression import ACCESS_KEY, SECRET_KEY
from operations_regression import PROJECT, free_port, running
from s3_client import ClientError, S3Client, object_path


def rejected(client, method, path, code, body=b"", headers=None):
    try:
        client.request(method, path, body, headers)
    except ClientError as error:
        assert error.code == code, (error.status, error.code, code)
    else:
        raise AssertionError(f"Expected {code}: {path}")


def initiate(client, key):
    _, document = client.xml("POST", object_path("dest-bucket", key, [("uploads", "")]))
    identifier = document.findtext("{*}UploadId")
    return identifier, object_path("dest-bucket", key, [("uploadId", identifier)])


def complete(client, path, etag):
    document = ET.Element("CompleteMultipartUpload")
    part = ET.SubElement(document, "Part")
    ET.SubElement(part, "PartNumber").text = "1"
    ET.SubElement(part, "ETag").text = etag
    client.request("POST", path, ET.tostring(document))


def admin(root, command="scrub", passed=True):
    result = subprocess.run(["python3", "scripts/admin.py", command, "--root", str(root)],
                            cwd=PROJECT, capture_output=True, text=True, timeout=30)
    assert (result.returncode == 0) == passed, result.stdout + result.stderr
    return json.loads(result.stdout or result.stderr)


def main():
    os.environ.update(NO_PROXY="*", no_proxy="*")
    parser = argparse.ArgumentParser(description="Bounded P0 regression: copied parts, indexed listing/quotas, integrity and recovery.")
    parser.add_argument("--sdk", action="store_true")
    args = parser.parse_args()
    subprocess.run(["moon", "build", "cmd/main", "--target", "native"], cwd=PROJECT, check=True)
    with tempfile.TemporaryDirectory(prefix="moon-s3-p0-") as temporary:
        directory = pathlib.Path(temporary)
        root = directory / "data"
        settings = dict(root=str(root), listen=f"127.0.0.1:{free_port()}",
                        access_key=ACCESS_KEY, secret_key=SECRET_KEY,
                        bucket_quotas={"dest-bucket": 32})
        with running(directory, settings) as (server, port, _):
            client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
            for bucket in ["source-bucket", "dest-bucket", "list-bucket"]:
                client.request("PUT", "/" + bucket)
            client.request("PUT", "/source-bucket?versioning", b"<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>")
            key = "目录/space +%.bin"
            source = object_path("source-bucket", key)
            headers, _ = client.request("PUT", source, b"0123456789")
            version = headers["x-amz-version-id"]
            historical = object_path("source-bucket", key, [("versionId", version)])
            client.request("PUT", source, b"changed")
            identifier, upload = initiate(client, "copied")
            part = upload + "&partNumber=1"
            options = {"x-amz-copy-source": historical, "x-amz-copy-source-range": "bytes=2-5"}
            headers, body = client.request("PUT", part, headers=options)
            assert headers["x-amz-copy-source-version-id"] == version
            etag = ET.fromstring(body).findtext("{*}ETag")
            assert etag == '"' + hashlib.md5(b"2345").hexdigest() + '"'
            for value, code in [("bytes=0-999", "InvalidRange"), ("bytes=-1", "InvalidArgument"),
                                ("bytes=3-2", "InvalidArgument"), ("bytes=0-1,3-4", "InvalidArgument")]:
                rejected(client, "PUT", part, code, headers=dict(options, **{"x-amz-copy-source-range": value}))
            rejected(client, "PUT", part, "PreconditionFailed", headers=dict(options, **{"x-amz-copy-source-if-match": '"bad"'}))
            rejected(client, "PUT", part, "InvalidRequest", body=b"body", headers=options)
            rejected(client, "PUT", part, "NoSuchVersion", headers={"x-amz-copy-source": source + "?versionId=" + "f" * 64})
            _, parts = client.xml("GET", upload)
            assert parts.findtext("{*}Part/{*}Size") == "4"
            complete(client, upload, etag)
            assert client.request("GET", "/dest-bucket/copied")[1] == b"2345"
            _, upload = initiate(client, "whole")
            _, body = client.request("PUT", upload + "&partNumber=1", headers={"x-amz-copy-source": source})
            complete(client, upload, ET.fromstring(body).findtext("{*}ETag"))
            assert client.request("GET", "/dest-bucket/whole")[1] == b"changed"
            client.request("PUT", "/source-bucket/large", b"x" * 33)
            _, upload = initiate(client, "too-large")
            rejected(client, "PUT", upload + "&partNumber=1", "QuotaExceeded", headers={"x-amz-copy-source": "/source-bucket/large"})
            client.request("DELETE", upload)
            for number in range(160):
                client.request("PUT", f"/list-bucket/key-{number:04d}", b"")
            for key in ["group/a", "group/b", "z", "组/a"]:
                client.request("PUT", object_path("list-bucket", key), b"")
            found = []
            marker = ""
            while True:
                _, page = client.xml("GET", object_path("list-bucket", parameters=[("max-keys", "17"), ("marker", marker)]))
                assert page.find("{*}KeyCount") is None
                found.extend(item.findtext("{*}Key") for item in page.findall("{*}Contents"))
                assert all(item.findtext("{*}Owner/{*}ID") == "moonbit" for item in page.findall("{*}Contents"))
                if page.findtext("{*}IsTruncated") == "false":
                    break
                marker = page.findtext("{*}NextMarker")
            assert len(found) == 164 and found == sorted(set(found), key=lambda key: key.encode())
            _, first = client.xml("GET", "/list-bucket?list-type=2&max-keys=2")
            token = first.findtext("{*}NextContinuationToken")
            client.request("PUT", "/list-bucket/a-earlier", b"")
            _, second = client.xml("GET", object_path("list-bucket", parameters=[("list-type", "2"), ("max-keys", "2"), ("continuation-token", token)]))
            assert second.findtext("{*}Contents/{*}Key") == "key-0000"
            with sqlite3.connect(f"file:{root / '.inventory/index.sqlite'}?mode=ro", uri=True) as database:
                assert database.execute("SELECT used FROM totals WHERE bucket='dest-bucket'").fetchone()[0] == 11
                assert database.execute("SELECT COUNT(*) FROM objects WHERE bucket='list-bucket' AND live=1").fetchone()[0] == 165
                plans = database.execute("EXPLAIN QUERY PLAN SELECT key FROM objects WHERE bucket='list-bucket' AND live=1 AND key>'61' ORDER BY key LIMIT 128").fetchall()
                assert any("live_keys" in row[-1] for row in plans), plans
            broken_journal = root / ".inventory/index.sqlite-journal"
            broken_journal.mkdir()
            try:
                rejected(client, "PUT", "/list-bucket/index-failure", "InternalError", b"preserved")
                rejected(client, "GET", "/list-bucket?list-type=2", "InternalError")
            finally:
                broken_journal.rmdir()
            assert client.request("GET", "/list-bucket/index-failure")[1] == b"preserved"
            assert len(list(client.list_objects("list-bucket"))) == 166
            if args.sdk:
                import boto3
                from botocore.config import Config
                sdk = boto3.client("s3", endpoint_url=f"http://127.0.0.1:{port}", region_name="us-east-1",
                                   aws_access_key_id=ACCESS_KEY, aws_secret_access_key=SECRET_KEY,
                                   config=Config(signature_version="s3v4", s3={"addressing_style": "path"},
                                                 request_checksum_calculation="when_required", response_checksum_validation="when_required"))
                upload = sdk.create_multipart_upload(Bucket="dest-bucket", Key="sdk")["UploadId"]
                copied = sdk.upload_part_copy(Bucket="dest-bucket", Key="sdk", UploadId=upload, PartNumber=1,
                                             CopySource={"Bucket": "source-bucket", "Key": "large"}, CopySourceRange="bytes=0-1")
                sdk.complete_multipart_upload(Bucket="dest-bucket", Key="sdk", UploadId=upload,
                                             MultipartUpload={"Parts": [{"PartNumber": 1, "ETag": copied["CopyPartResult"]["ETag"]}]})
                assert sdk.get_object(Bucket="dest-bucket", Key="sdk")["Body"].read() == b"xx"
                assert len(list(sdk.get_paginator("list_objects").paginate(Bucket="list-bucket", PaginationConfig={"PageSize": 19}))) == 9
            server.kill()
            server.wait(timeout=5)
        assert admin(root)["ok"]
        backup = directory / "backup.tar"
        subprocess.run(["python3", "scripts/admin.py", "backup", "--root", str(root), "--output", str(backup)], check=True, capture_output=True)
        (root / ".inventory/index.sqlite").write_bytes(b"corrupt derived index")
        with running(directory, settings) as (_, port, _):
            client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
            assert client.request("GET", "/dest-bucket/copied")[1] == b"2345"
            assert len(list(client.list_objects("list-bucket"))) == 166
            client.request("DELETE", "/dest-bucket/copied")
            client.request("PUT", "/dest-bucket/reclaimed", b"r" * 20)
        settings["credentials"] = [
            dict(access_key=ACCESS_KEY, secret_key=SECRET_KEY),
            dict(access_key="copy-granted", secret_key=SECRET_KEY,
                 permissions={"source-bucket": "read", "dest-bucket": "read-write"}),
            dict(access_key="copy-denied", secret_key=SECRET_KEY, permissions={"dest-bucket": "read-write"}),
        ]
        settings.pop("access_key")
        settings.pop("secret_key")
        with running(directory, settings) as (_, port, _):
            endpoint = f"http://127.0.0.1:{port}"
            client = S3Client(endpoint, ACCESS_KEY, SECRET_KEY)
            _, upload = initiate(client, "permissions")
            part = upload + "&partNumber=1"
            options = {"x-amz-copy-source": source, "x-amz-copy-source-range": "bytes=0-0"}
            rejected(S3Client(endpoint, "copy-denied", SECRET_KEY), "PUT", part, "AccessDenied", headers=options)
            S3Client(endpoint, "copy-granted", SECRET_KEY).request("PUT", part, headers=options)
        with running(directory, settings, {"MOON_S3_MIN_FREE_DISK_BYTES": str(1024 ** 4)}) as (_, port, _):
            client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
            rejected(client, "PUT", part, "InsufficientStorage", headers=options)
            _, parts = client.xml("GET", upload)
            assert parts.findtext("{*}Part/{*}Size") == "1"
            client.request("DELETE", upload)
        payload = root / "dest-bucket/objects" / (b"whole".hex() + ".object")
        payload.write_bytes(b"CORRUPT")
        history = next((root / "source-bucket/.versions").glob("*/*/content"))
        history.write_bytes(b"!" * history.stat().st_size)
        report = admin(root, passed=False)
        assert len(report["errors"]) >= 2 and any("whole".encode().hex() in item["path"] for item in report["errors"]), report
        admin(root, "check", passed=False)
        print("P0 passed: ranged/versioned part copy, preserved rejected parts, quota admission, V1/cursor listing, SQLite plans/totals, kill/rebuild and multipart/history corruption detection.")


if __name__ == "__main__":
    main()
