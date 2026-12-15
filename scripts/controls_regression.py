#!/usr/bin/env python3
import argparse
import base64
import hashlib
import os
import pathlib
import subprocess
import tempfile
import urllib.parse
import xml.etree.ElementTree as ET

from auth_regression import ACCESS_KEY, SECRET_KEY
from operations_regression import PROJECT, free_port, running
from s3_client import ClientError, S3Client, object_path


ACL_XML = (
    '<AccessControlPolicy xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
    '<Owner><DisplayName>moonbit</DisplayName><ID>moonbit</ID></Owner>'
    '<AccessControlList><Grant>'
    '<Grantee xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="Group">'
    '<URI>http://acs.amazonaws.com/groups/global/AllUsers</URI></Grantee>'
    '<Permission>READ</Permission></Grant></AccessControlList>'
    '</AccessControlPolicy>'
).encode()


def crc32c(data):
    checksum = 0xffffffff
    for byte in data:
        checksum ^= byte
        for _ in range(8):
            checksum = (checksum >> 1) ^ 0x82f63b78 if checksum & 1 else checksum >> 1
    return base64.b64encode((checksum ^ 0xffffffff).to_bytes(4, "big")).decode()


def crc64nvme(data):
    checksum = 0xffffffffffffffff
    for byte in data:
        checksum ^= byte
        for _ in range(8):
            checksum = (checksum >> 1) ^ 0x9a6c9329ac4bc9b5 if checksum & 1 else checksum >> 1
    return base64.b64encode((checksum ^ 0xffffffffffffffff).to_bytes(8, "big")).decode()


def rejected(call, status, code=None):
    try:
        call()
    except ClientError as error:
        assert error.status == status, (error.status, status, error.code)
        if code is not None:
            assert error.code == code, (error.code, code)
    else:
        raise AssertionError(f"Expected HTTP {status}")


def main():
    parser = argparse.ArgumentParser(description="ACL, tagging, attributes, HTTP metadata and checksum regression.")
    parser.add_argument("--sdk", action="store_true")
    parser.parse_args()
    os.environ.update(NO_PROXY="*", no_proxy="*")
    subprocess.run(["moon", "build", "cmd/main", "--target", "native"], cwd=PROJECT, check=True)
    with tempfile.TemporaryDirectory(prefix="moon-s3-controls-") as temporary:
        directory = pathlib.Path(temporary)
        root = directory / "data"
        settings = dict(root=str(root), listen=f"127.0.0.1:{free_port()}",
                        access_key=ACCESS_KEY, secret_key=SECRET_KEY)
        with running(directory, settings) as (_, port, _):
            endpoint = f"http://127.0.0.1:{port}"
            client = S3Client(endpoint, ACCESS_KEY, SECRET_KEY)
            anonymous = S3Client(endpoint)

            # Bucket and object ACLs, including anonymous public reads.
            client.request("PUT", "/controls-bucket", headers={"x-amz-acl": "private"})
            assert b"FULL_CONTROL" in client.request("GET", "/controls-bucket?acl")[1]
            rejected(lambda: anonymous.request("GET", "/controls-bucket?acl"), 403)
            rejected(lambda: client.request("GET", "/controls-bucket?acl&acl"), 400, "InvalidRequest")
            rejected(lambda: client.request("GET", "/controls-bucket/report?acl&acl"), 400, "InvalidRequest")
            rejected(lambda: client.request("GET", "/controls-bucket/report?acl&versionId=null&versionId=null"), 400, "InvalidRequest")
            rejected(lambda: client.request("GET", "/controls-bucket/report?acl&versionId=invalid"), 400, "InvalidRequest")
            client.request("PUT", "/controls-bucket?acl", headers={"x-amz-acl": "public-read"})
            _, listing = anonymous.xml("GET", "/controls-bucket?list-type=2")
            assert listing.tag.endswith("ListBucketResult")
            rejected(lambda: anonymous.request("GET", "/controls-bucket?attributes"), 403)
            client.request("PUT", "/controls-bucket?acl", headers={"x-amz-acl": "private"})
            rejected(lambda: anonymous.request("GET", "/controls-bucket?list-type=2"), 403)
            client.request("PUT", "/controls-bucket?acl", ACL_XML)
            assert b"AllUsers" in client.request("GET", "/controls-bucket?acl")[1]
            client.request("PUT", "/controls-bucket/public.txt", b"public object", {"x-amz-acl": "public-read"})
            assert anonymous.request("GET", "/controls-bucket/public.txt")[1] == b"public object"
            assert anonymous.request("HEAD", "/controls-bucket/public.txt")[0]["content-length"] == "13"
            client.request("PUT", "/controls-bucket/private.txt", b"private object")
            rejected(lambda: anonymous.request("GET", "/controls-bucket/private.txt"), 403)
            client.request("PUT", "/controls-bucket/private.txt?acl", ACL_XML)
            assert anonymous.request("GET", "/controls-bucket/private.txt")[1] == b"private object"
            client.request("PUT", "/controls-bucket/private.txt?acl", headers={"x-amz-acl": "private"})
            rejected(lambda: anonymous.request("GET", "/controls-bucket/private.txt"), 403)
            _, listing = anonymous.xml("GET", "/controls-bucket?list-type=2")
            assert listing.tag.endswith("ListBucketResult")
            client.request("PUT", "/controls-bucket?acl", headers={"x-amz-acl": "private"})
            rejected(lambda: anonymous.request("GET", "/controls-bucket?list-type=2"), 403)
            public_grant = 'uri="http://acs.amazonaws.com/groups/global/AllUsers"'
            client.request("PUT", "/controls-bucket/granted.txt", b"granted object",
                           {"x-amz-grant-read": public_grant})
            assert anonymous.request("GET", "/controls-bucket/granted.txt")[1] == b"granted object"
            client.request("PUT", "/controls-bucket/granted-copy.txt", headers={
                "x-amz-copy-source": "/controls-bucket/granted.txt",
                "x-amz-grant-read": public_grant,
            })
            assert anonymous.request("GET", "/controls-bucket/granted-copy.txt")[1] == b"granted object"
            rejected(lambda: client.request("PUT", "/controls-bucket/private.txt?acl", headers={
                "x-amz-acl": "private", "x-amz-meta-ignored": "value"}), 400, "InvalidRequest")
            rejected(lambda: client.request("PUT", "/controls-bucket/private.txt?acl", headers={
                "x-amz-acl": "private", "x-amz-tagging": "ignored=value"}), 400, "InvalidTag")
            # Bucket tagging.
            rejected(lambda: client.request("GET", "/controls-bucket?tagging"), 404, "NoSuchTagSet")
            tags = (b'<Tagging xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><TagSet>'
                    b'<Tag><Key>team</Key><Value>storage</Value></Tag>'
                    b'<Tag><Key>empty</Key><Value></Value></Tag></TagSet></Tagging>')
            rejected(lambda: client.request("PUT", "/controls-bucket/tagged?tagging", tags,
                                           {"x-amz-acl": "private"}), 400, "InvalidRequest")
            client.request("PUT", "/controls-bucket?tagging", tags)
            _, tagged = client.xml("GET", "/controls-bucket?tagging")
            assert {item.findtext("{*}Key"): item.findtext("{*}Value") or "" for item in tagged.findall("{*}TagSet/{*}Tag")} == {"team": "storage", "empty": ""}
            client.request("PUT", "/controls-bucket?tagging",
                           b"<Tagging><TagSet/></Tagging>")
            _, tagged = client.xml("GET", "/controls-bucket?tagging")
            assert tagged.findall("{*}TagSet/{*}Tag") == []

            # Standard HTTP metadata is stored, copied and returned with response overrides.
            outgoing = {
                "Content-Type": "application/report",
                "Cache-Control": "max-age=120",
                "Content-Disposition": 'attachment; filename="report final.txt"',
                "Content-Encoding": "gzip",
                "Content-Language": "zh-CN",
                "Expires": "Wed, 21 Oct 2026 07:28:00 GMT",
            }
            client.request("PUT", "/controls-bucket/report", b"report body", outgoing)
            head = client.request("HEAD", "/controls-bucket/report")[0]
            assert head["cache-control"] == outgoing["Cache-Control"]
            assert head["content-disposition"] == outgoing["Content-Disposition"]
            assert head["content-encoding"] == outgoing["Content-Encoding"]
            assert head["content-language"] == outgoing["Content-Language"]
            assert head["expires"] == outgoing["Expires"]
            override = object_path("controls-bucket", "report", [
                ("response-content-type", "text/plain"),
                ("response-cache-control", "no-store"),
                ("response-content-disposition", "inline"),
                ("response-content-language", "en-US"),
                ("response-content-encoding", "identity"),
                ("response-expires", "Thu, 22 Oct 2026 07:28:00 GMT"),
            ])
            headers, body = client.request("GET", override)
            assert body == b"report body"
            assert headers["content-type"] == "text/plain"
            assert headers["cache-control"] == "no-store"
            assert headers["content-disposition"] == "inline"
            assert headers["content-language"] == "en-US"
            assert headers["content-encoding"] == "identity"
            assert headers["expires"] == "Thu, 22 Oct 2026 07:28:00 GMT"

            client.request("PUT", "/controls-bucket/report-copy", headers={"x-amz-copy-source": "/controls-bucket/report"})
            copied = client.request("HEAD", "/controls-bucket/report-copy")[0]
            for name in ["cache-control", "content-disposition", "content-encoding", "content-language", "expires"]:
                assert copied[name] == head[name]
            client.request("PUT", "/controls-bucket/report-replaced", headers={
                "x-amz-copy-source": "/controls-bucket/report",
                "x-amz-metadata-directive": "REPLACE",
                "cache-control": "private",
            })
            replaced = client.request("HEAD", "/controls-bucket/report-replaced")[0]
            assert replaced["cache-control"] == "private"
            assert "content-disposition" not in replaced
            assert "content-encoding" not in replaced

            # Multipart initiation carries the metadata to completion.
            _, initiated = client.xml("POST", "/controls-bucket/multipart?uploads",
                                      headers={"cache-control": "multipart", "content-language": "ja",
                                               "x-amz-acl": "public-read"})
            upload_id = initiated.findtext("{*}UploadId")
            upload_path = object_path("controls-bucket", "multipart", [("uploadId", upload_id)])
            etag = client.request("PUT", upload_path + "&partNumber=1", b"multipart body")[0]["etag"]
            completion = f"<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>{etag}</ETag></Part></CompleteMultipartUpload>".encode()
            client.request("POST", upload_path, completion)
            multipart = client.request("HEAD", "/controls-bucket/multipart")[0]
            assert multipart["cache-control"] == "multipart"
            assert multipart["content-language"] == "ja"
            assert anonymous.request("GET", "/controls-bucket/multipart")[1] == b"multipart body"

            # Checksum verification and retrieval.
            payload = b"checksum body"
            digest = base64.b64encode(hashlib.sha256(payload).digest()).decode()
            client.request("PUT", "/controls-bucket/checksum", payload, {"x-amz-checksum-sha256": digest})
            client.request("PUT", "/controls-bucket/checksum-algorithm", payload,
                           {"x-amz-sdk-checksum-algorithm": "SHA256", "x-amz-checksum-sha256": digest})
            rejected(lambda: client.request("PUT", "/controls-bucket/missing-sha", payload,
                                           {"x-amz-sdk-checksum-algorithm": "SHA256"}), 400, "BadDigest")
            head = client.request("HEAD", "/controls-bucket/checksum", headers={"x-amz-checksum-mode": "ENABLED"})[0]
            assert head["x-amz-checksum-sha256"] == digest
            assert head["x-amz-checksum-type"] == "FULL_OBJECT"
            metadata, body = client.request("GET", "/controls-bucket/checksum", headers={"x-amz-checksum-mode": "ENABLED"})
            assert body == payload and metadata["x-amz-checksum-sha256"] == digest
            assert metadata["x-amz-checksum-type"] == "FULL_OBJECT"
            rejected(lambda: client.request("PUT", "/controls-bucket/bad-checksum", payload,
                                           {"x-amz-checksum-sha256": base64.b64encode(b"0" * 32).decode()}),
                     400, "BadDigest")
            crc32c_digest = crc32c(payload)
            client.request("PUT", "/controls-bucket/crc32c", payload,
                           {"x-amz-sdk-checksum-algorithm": "CRC32C", "x-amz-checksum-crc32c": crc32c_digest})
            crc_head = client.request("HEAD", "/controls-bucket/crc32c", headers={"x-amz-checksum-mode": "ENABLED"})[0]
            assert crc_head["x-amz-checksum-crc32c"] == crc32c_digest
            assert crc_head["x-amz-checksum-type"] == "FULL_OBJECT"
            crc_metadata, crc_body = client.request("GET", "/controls-bucket/crc32c", headers={"x-amz-checksum-mode": "ENABLED"})
            assert crc_body == payload and crc_metadata["x-amz-checksum-crc32c"] == crc32c_digest
            rejected(lambda: client.request("PUT", "/controls-bucket/bad-crc32c", payload,
                                           {"x-amz-checksum-crc32c": crc32c(b"different")}),
                     400, "BadDigest")
            crc64_digest = crc64nvme(payload)
            client.request("PUT", "/controls-bucket/crc64nvme", payload,
                           {"x-amz-checksum-crc64nvme": crc64_digest})
            client.request("PUT", "/controls-bucket/crc64-algorithm", payload,
                           {"x-amz-sdk-checksum-algorithm": "CRC64NVME",
                            "x-amz-checksum-crc64nvme": crc64_digest})
            rejected(lambda: client.request("PUT", "/controls-bucket/bad-crc64", payload,
                                           {"x-amz-checksum-crc64nvme": crc64nvme(b"different")}),
                     400, "BadDigest")
            rejected(lambda: client.request("PUT", "/controls-bucket/missing-crc64", payload,
                                           {"x-amz-sdk-checksum-algorithm": "CRC64NVME"}),
                     400, "BadDigest")
            rejected(lambda: client.request("PUT", "/controls-bucket/checksum-type", payload,
                                           {"x-amz-checksum-type": "FULL_OBJECT"}),
                     501, "NotImplemented")
            crc64_head = client.request("HEAD", "/controls-bucket/crc64nvme",
                                        headers={"x-amz-checksum-mode": "ENABLED"})[0]
            assert crc64_head["x-amz-checksum-crc64nvme"] == crc64_digest
            assert crc64_head["x-amz-checksum-type"] == "FULL_OBJECT"
            crc64_metadata, crc64_body = client.request(
                "GET", "/controls-bucket/crc64nvme",
                headers={"x-amz-checksum-mode": "ENABLED"})
            assert crc64_body == payload
            assert crc64_metadata["x-amz-checksum-crc64nvme"] == crc64_digest
            assert crc64_metadata["x-amz-checksum-type"] == "FULL_OBJECT"
            sdk_crc64_head = client.request(
                "HEAD", "/controls-bucket/crc64-algorithm",
                headers={"x-amz-checksum-mode": "ENABLED"})[0]
            assert sdk_crc64_head["x-amz-checksum-crc64nvme"] == crc64_digest
            assert sdk_crc64_head["x-amz-checksum-type"] == "FULL_OBJECT"
            client.request("PUT", "/controls-bucket/standard-class", b"x", {"x-amz-storage-class": "STANDARD"})
            rejected(lambda: client.request("PUT", "/controls-bucket/glacier", b"x", {"x-amz-storage-class": "GLACIER"}),
                     501, "NotImplemented")

            # Object attributes.
            attributes = object_path("controls-bucket", "checksum", [("attributes", "")])
            metadata, document = client.xml("GET", attributes, headers={
                "x-amz-object-attributes": "ETag,Checksum,ObjectParts,StorageClass,ObjectSize"})
            assert document.findtext("{*}ETag").strip('"') == hashlib.md5(payload).hexdigest()
            assert document.findtext("{*}Checksum/{*}ChecksumSHA256") == digest
            assert document.findtext("{*}Checksum/{*}ChecksumType") == "FULL_OBJECT"
            assert document.findtext("{*}StorageClass") == "STANDARD"
            assert document.findtext("{*}ObjectSize") == str(len(payload))
            assert document.findtext("{*}ObjectParts/{*}PartsCount") == "1"
            assert document.find("{*}ObjectParts/{*}Part") is None
            crc_attributes = object_path("controls-bucket", "crc32c", [("attributes", "")])
            metadata, document = client.xml("GET", crc_attributes, headers={
                "x-amz-object-attributes": "Checksum"})
            assert document.findtext("{*}Checksum/{*}ChecksumCRC32C") == crc32c_digest
            assert document.findtext("{*}Checksum/{*}ChecksumType") == "FULL_OBJECT"
            crc64_attributes = object_path("controls-bucket", "crc64nvme", [("attributes", "")])
            metadata, document = client.xml("GET", crc64_attributes, headers={
                "x-amz-object-attributes": "Checksum"})
            assert document.findtext("{*}Checksum/{*}ChecksumCRC64NVME") == crc64_digest
            assert document.findtext("{*}Checksum/{*}ChecksumType") == "FULL_OBJECT"

            # Policy status tracks the restricted public-read policy.
            rejected(lambda: client.request("GET", "/controls-bucket?policyStatus"), 404, "NoSuchBucketPolicy")
            policy = (b'{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*",'
                      b'"Action":"s3:GetObject","Resource":"arn:aws:s3:::controls-bucket/*"}]}')
            client.request("PUT", "/controls-bucket?policy", policy)
            assert b"<IsPublic>true</IsPublic>" in client.request("GET", "/controls-bucket?policyStatus")[1]
            client.request("DELETE", "/controls-bucket?policy")
            rejected(lambda: client.request("GET", "/controls-bucket?policyStatus"), 404, "NoSuchBucketPolicy")

            # Versioning keeps historical HTTP metadata and ACLs.
            client.request("PUT", "/controls-bucket?versioning",
                           b"<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>")
            client.request("PUT", "/controls-bucket/private-marker", b"marker payload")
            marker_id = client.request("DELETE", "/controls-bucket/private-marker")[0]["x-amz-version-id"]
            rejected(lambda: anonymous.request("GET", "/controls-bucket/private-marker"), 403)
            marker_path = object_path("controls-bucket", "private-marker", [("versionId", marker_id)])
            rejected(lambda: anonymous.request("GET", marker_path), 403)
            client.request("PUT", "/controls-bucket/versioned", b"first", {"cache-control": "first"})
            first_version = client.request("HEAD", "/controls-bucket/versioned")[0]["x-amz-version-id"]
            client.request("PUT", "/controls-bucket/versioned", b"second", {"cache-control": "second"})
            assert client.request("HEAD", "/controls-bucket/versioned")[0]["cache-control"] == "second"
            historical = object_path("controls-bucket", "versioned", [("versionId", first_version)])
            assert client.request("HEAD", historical)[0]["cache-control"] == "first"
            client.request("PUT", "/controls-bucket/acl-history", b"old", {"x-amz-acl": "public-read"})
            old_id = client.request("HEAD", "/controls-bucket/acl-history")[0]["x-amz-version-id"]
            client.request("PUT", "/controls-bucket/acl-history", b"new", {"x-amz-acl": "private"})
            rejected(lambda: anonymous.request("GET", "/controls-bucket/acl-history"), 403)
            historical = object_path("controls-bucket", "acl-history", [("versionId", old_id)])
            assert anonymous.request("GET", historical)[1] == b"old"
            acl_path = object_path("controls-bucket", "acl-history", [("acl", ""), ("versionId", old_id)])
            client.request("PUT", acl_path, headers={"x-amz-acl": "private"})
            rejected(lambda: anonymous.request("GET", historical), 403)

        result = subprocess.run(["python3", "scripts/admin.py", "check", "--root", str(root)],
                                cwd=PROJECT, capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stdout + result.stderr

        # Restart and offline inspection preserve the new records.
        with running(directory, settings) as (_, port, _):
            client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
            assert client.request("HEAD", "/controls-bucket/report")[0]["cache-control"] == "max-age=120"
            assert client.request("HEAD", "/controls-bucket/multipart")[0]["content-language"] == "ja"
            assert client.request("HEAD", "/controls-bucket/checksum", headers={"x-amz-checksum-mode": "ENABLED"})[0]["x-amz-checksum-sha256"] == base64.b64encode(hashlib.sha256(b"checksum body").digest()).decode()
            crc_head = client.request("HEAD", "/controls-bucket/crc32c", headers={"x-amz-checksum-mode": "ENABLED"})[0]
            assert crc_head["x-amz-checksum-crc32c"] == crc32c_digest
            assert crc_head["x-amz-checksum-type"] == "FULL_OBJECT"
            crc64_head = client.request("HEAD", "/controls-bucket/crc64nvme",
                                        headers={"x-amz-checksum-mode": "ENABLED"})[0]
            assert crc64_head["x-amz-checksum-crc64nvme"] == crc64_digest
            assert crc64_head["x-amz-checksum-type"] == "FULL_OBJECT"
            _, tagged = client.xml("GET", "/controls-bucket?tagging")
            assert tagged.findall("{*}TagSet/{*}Tag") == []
            client.request("DELETE", "/controls-bucket?tagging")
            rejected(lambda: client.request("GET", "/controls-bucket?tagging"), 404, "NoSuchTagSet")
        result = subprocess.run(["python3", "scripts/admin.py", "check", "--root", str(root)],
                                cwd=PROJECT, capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stdout + result.stderr
    print("Controls passed: ACLs, public reads, tags, HTTP metadata, response overrides, checksums, attributes and policy status.")


if __name__ == "__main__":
    main()
