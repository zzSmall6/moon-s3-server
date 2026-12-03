#!/usr/bin/env python3
import argparse
import http.client
import json
import os
import pathlib
import subprocess
import tempfile
import urllib.parse
import xml.etree.ElementTree as ET

from auth_regression import ACCESS_KEY, SECRET_KEY, sign
from operations_regression import BINARY, PROJECT, free_port, running
from s3_client import ClientError, S3Client, object_path


def tags_xml(values):
    document = ET.Element("Tagging", xmlns="http://s3.amazonaws.com/doc/2006-03-01/")
    tagset = ET.SubElement(document, "TagSet")
    for key, value in values.items():
        tag = ET.SubElement(tagset, "Tag")
        ET.SubElement(tag, "Key").text = key
        ET.SubElement(tag, "Value").text = value
    return ET.tostring(document)


def read_tags(client, key="key", version=None):
    parameters = [("tagging", "")]
    if version is not None:
        parameters.append(("versionId", version))
    _, document = client.xml("GET", object_path("tags-bucket", key, parameters))
    return {tag.findtext("{*}Key"): tag.findtext("{*}Value") or "" for tag in document.findall("{*}TagSet/{*}Tag")}


def rejected(client, method, path, code, body=b"", headers=None):
    try:
        client.request(method, path, body, headers)
    except ClientError as error:
        assert error.code == code, (error.status, error.code, code)
    else:
        raise AssertionError(f"Expected {code}")


def admin(*arguments):
    result = subprocess.run(["python3", "scripts/admin.py", *map(str, arguments)], cwd=PROJECT,
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stdout + result.stderr
    return json.loads(result.stdout)


def main():
    parser = argparse.ArgumentParser(description="Small-fixture object tagging, version, copy, recovery and SDK regression.")
    parser.add_argument("--sdk", action="store_true")
    args = parser.parse_args()
    os.environ.update(NO_PROXY="*", no_proxy="*")
    subprocess.run(["moon", "build", "cmd/main", "--target", "native"], cwd=PROJECT, check=True)
    with tempfile.TemporaryDirectory(prefix="moon-s3-tags-") as temporary:
        directory = pathlib.Path(temporary)
        root = directory / "data"
        settings = dict(root=str(root), listen=f"127.0.0.1:{free_port()}", access_key=ACCESS_KEY,
                        secret_key=SECRET_KEY, bucket_quotas={"tags-bucket": 128})
        target = "/tags-bucket/key?tagging"
        first = {"project": "moon s3", "owner": "中文 +&/", "empty": ""}
        with running(directory, settings) as (_, port, _):
            endpoint = f"http://127.0.0.1:{port}"
            client = S3Client(endpoint, ACCESS_KEY, SECRET_KEY)
            client.request("PUT", "/tags-bucket")
            client.request("PUT", "/tags-bucket/key", b"data", {"x-amz-tagging": urllib.parse.urlencode(first)})
            assert read_tags(client) == first
            before = client.request("HEAD", "/tags-bucket/key")[0]
            assert before["x-amz-tagging-count"] == "3"
            client.request("PUT", target, tags_xml({"updated": "yes"}))
            assert read_tags(client) == {"updated": "yes"}
            after = client.request("HEAD", "/tags-bucket/key")[0]
            for name in ["etag", "last-modified", "content-length"]:
                assert after[name] == before[name]
            assert 'moon_s3_bucket_used_bytes{bucket="tags-bucket"} 4\n' in client.request("GET", "/metrics")[1].decode()
            boundary = {"k" * 128: "v" * 256, **{str(number): "" for number in range(9)}}
            client.request("PUT", target, tags_xml(boundary))
            assert read_tags(client) == boundary
            client.request("PUT", target, tags_xml({"updated": "yes"}))
            for values in [{"aws:reserved": "x"}, {"": "x"}, {"k" * 129: "x"}, {"a": "x" * 257}, {str(number): "x" for number in range(11)}]:
                rejected(client, "PUT", target, "MalformedXML", tags_xml(values))
            for xml in [b"<Tagging/>", b"<Tagging><TagSet><Tag><Key>a</Key><Value>x</Value></Tag><Tag><Key>a</Key><Value>y</Value></Tag></TagSet></Tagging>",
                        b"<!DOCTYPE x><Tagging><TagSet/></Tagging>", b"<Tagging><TagSet/><Extra/></Tagging>", b"\xff"]:
                rejected(client, "PUT", target, "MalformedXML", xml)
            for value in ["a=x&a=y", "bad", "a=%ff", "aws%3Areserved=x", "a=%00"]:
                rejected(client, "PUT", "/tags-bucket/key", "InvalidTag", b"bad", {"x-amz-tagging": value})
            assert read_tags(client) == {"updated": "yes"}
            assert client.request("GET", "/tags-bucket/key")[1] == b"data"
            rejected(client, "GET", target + "&tagging", "InvalidRequest")
            rejected(client, "GET", target + "&versionId=invalid", "InvalidRequest")
            rejected(client, "GET", "/tags-bucket?tagging", "InvalidRequest")
            rejected(client, "GET", "/?tagging", "InvalidRequest")
            rejected(client, "DELETE", target, "InvalidRequest", b"body")
            rejected(client, "PUT", target, "InvalidRequest", tags_xml({}), {"if-match": before["etag"]})
            unsigned = sign("PUT", "/tags-bucket/key", f"127.0.0.1:{port}", b"data")
            unsigned["x-amz-tagging"] = "tampered=true"
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            connection.request("PUT", "/tags-bucket/key", b"data", unsigned)
            response = connection.getresponse()
            assert response.status == 403, response.read()
            response.read()
            connection.close()
            client.request("PUT", "/tags-bucket/copy", headers={"x-amz-copy-source": "/tags-bucket/key"})
            assert read_tags(client, "copy") == {"updated": "yes"}
            client.request("PUT", "/tags-bucket/copy", headers={"x-amz-copy-source": "/tags-bucket/key", "x-amz-tagging-directive": "REPLACE", "x-amz-tagging": "copy=new"})
            assert read_tags(client, "copy") == {"copy": "new"}
            client.request("PUT", "/tags-bucket/copy", headers={"x-amz-copy-source": "/tags-bucket/key", "x-amz-tagging-directive": "REPLACE"})
            assert read_tags(client, "copy") == {}
            client.request("DELETE", target)
            assert read_tags(client) == {}
            client.request("PUT", target, tags_xml(first))
            client.request("PUT", "/tags-bucket?versioning", b"<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>")
            headers, _ = client.request("PUT", "/tags-bucket/key", b"second", {"x-amz-tagging": "version=new"})
            version = headers["x-amz-version-id"]
            assert read_tags(client, version="null") == first
            client.request("PUT", target + "&versionId=null", tags_xml({"history": "changed"}))
            assert read_tags(client, version="null") == {"history": "changed"}
            assert read_tags(client) == {"version": "new"}
            marker = client.request("DELETE", "/tags-bucket/key")[0]["x-amz-version-id"]
            rejected(client, "GET", target, "NoSuchKey")
            rejected(client, "GET", target + "&versionId=" + marker, "MethodNotAllowed")
            rejected(client, "GET", target + "&versionId=" + "f" * 64, "NoSuchVersion")
            client.request("DELETE", "/tags-bucket/key?versionId=" + marker)
            client.request("PUT", "/tags-bucket/from-history", headers={"x-amz-copy-source": "/tags-bucket/key?versionId=null"})
            assert read_tags(client, "from-history") == {"history": "changed"}
            _, upload = client.xml("POST", "/tags-bucket/multipart?uploads", headers={"x-amz-tagging": "upload=tagged"})
            upload_id = upload.findtext("{*}UploadId")
            upload_path = "/tags-bucket/multipart?uploadId=" + upload_id
            etag = client.request("PUT", upload_path + "&partNumber=1", b"part")[0]["etag"]
            if args.sdk:
                import boto3
                from botocore.config import Config
                sdk = boto3.client("s3", endpoint_url=endpoint, aws_access_key_id=ACCESS_KEY, aws_secret_access_key=SECRET_KEY,
                                   region_name="us-east-1", config=Config(signature_version="s3v4", s3={"addressing_style": "path"},
                                   request_checksum_calculation="when_required", response_checksum_validation="when_required"))
                sdk.put_object_tagging(Bucket="tags-bucket", Key="key", Tagging={"TagSet": [{"Key": "sdk", "Value": "works"}]})
                assert sdk.get_object_tagging(Bucket="tags-bucket", Key="key")["TagSet"] == [{"Key": "sdk", "Value": "works"}]
                assert sdk.get_object_tagging(Bucket="tags-bucket", Key="key", VersionId="null")["TagSet"] == [{"Key": "history", "Value": "changed"}]
                sdk.delete_object_tagging(Bucket="tags-bucket", Key="key")
                assert not sdk.get_object_tagging(Bucket="tags-bucket", Key="key")["TagSet"]
                link = urllib.parse.urlsplit(sdk.generate_presigned_url("get_object_tagging", Params={"Bucket": "tags-bucket", "Key": "key"}))
                _, linked = S3Client(endpoint, None, None).xml("GET", link.path + "?" + link.query)
                assert linked.find("{*}TagSet") is not None
            client.request("PUT", target, tags_xml(first))
            blocked = root / ("tags-bucket/objects/" + b"key".hex() + ".meta.tags.tmp")
            blocked.mkdir()
            try:
                rejected(client, "PUT", target, "InternalError", tags_xml({"partial": "recovered"}))
            finally:
                blocked.rmdir()
            assert read_tags(client) == {"partial": "recovered"}
            assert client.request("GET", "/tags-bucket/key")[1] == b"second"
            client.request("PUT", target, tags_xml(first))
        with running(directory, settings) as (_, port, _):
            client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
            assert read_tags(client) == first
            completion = f"<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>{etag}</ETag></Part></CompleteMultipartUpload>".encode()
            client.request("POST", upload_path, completion)
            assert read_tags(client, "multipart") == {"upload": "tagged"}
        encoded = b"key".hex()
        journal = root / f"tags-bucket/objects/{encoded}.object.txn"
        journal.write_text("tags\n" + version + '\n{"replayed":"yes"}\n')
        with running(directory, settings) as (_, port, _):
            client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
            assert read_tags(client) == {"replayed": "yes"}
            assert read_tags(client, version="null") == {"history": "changed"}
        assert not journal.exists()
        report = admin("check", "--root", root)
        assert report["objects"] == 4
        backup = directory / "backup.tar"
        restored = directory / "restored"
        admin("backup", "--root", root, "--output", backup)
        admin("restore", "--archive", backup, "--root", restored)
        settings["root"] = str(restored)
        settings.pop("access_key")
        settings.pop("secret_key")
        settings["credentials"] = [dict(access_key=ACCESS_KEY, secret_key=SECRET_KEY),
            dict(access_key="tag-reader", secret_key=SECRET_KEY, permissions={"tags-bucket": "read"}),
            dict(access_key="tag-writer", secret_key=SECRET_KEY, permissions={"tags-bucket": "read-write"}),
            dict(access_key="tag-denied", secret_key=SECRET_KEY, permissions={"other-bucket": "read-write"})]
        with running(directory, settings) as (_, port, _):
            endpoint = f"http://127.0.0.1:{port}"
            client = S3Client(endpoint, ACCESS_KEY, SECRET_KEY)
            assert read_tags(client) == {"replayed": "yes"}
            assert read_tags(client, "multipart") == {"upload": "tagged"}
            assert read_tags(S3Client(endpoint, "tag-reader", SECRET_KEY)) == {"replayed": "yes"}
            rejected(S3Client(endpoint, "tag-reader", SECRET_KEY), "PUT", target, "AccessDenied", tags_xml({}))
            rejected(S3Client(endpoint, "tag-denied", SECRET_KEY), "GET", target, "AccessDenied")
            policy = {"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Principal": "*", "Action": "s3:GetObject", "Resource": "arn:aws:s3:::tags-bucket/*"}]}
            client.request("PUT", "/tags-bucket?policy", json.dumps(policy).encode())
            assert S3Client(endpoint, None, None).request("GET", "/tags-bucket/key")[1] == b"second"
            rejected(S3Client(endpoint, None, None), "GET", target, "AccessDenied")
            S3Client(endpoint, "tag-writer", SECRET_KEY).request("DELETE", target)
            assert read_tags(client) == {}
            client.request("PUT", "/tags-bucket?versioning", b"<VersioningConfiguration><Status>Suspended</Status></VersioningConfiguration>")
            client.request("PUT", "/tags-bucket/key", b"null", {"x-amz-tagging": "suspended=yes"})
            assert read_tags(client) == {"suspended": "yes"}
            assert read_tags(client, version=version) == {}
            client.request("PUT", "/tags-bucket/key", b"replacement")
            assert read_tags(client) == {}
            client.request("DELETE", "/tags-bucket/key?versionId=null")
            assert read_tags(client) == {}
        damaged = restored / ("tags-bucket/objects/" + b"copy".hex() + ".meta")
        damaged.write_text(damaged.read_text() + 'tags={"duplicate":"one","duplicate":"two"}\n')
        failure = subprocess.run(["python3", "scripts/admin.py", "check", "--root", str(restored)], cwd=PROJECT,
                                 capture_output=True, text=True, timeout=30)
        assert failure.returncode != 0
        environment = {name: value for name, value in os.environ.items() if not name.startswith("MOON_S3_")}
        environment.update(MOON_S3_ROOT=str(restored), MOON_S3_LISTEN=f"127.0.0.1:{free_port()}")
        failure = subprocess.run([str(BINARY)], env=environment, capture_output=True, timeout=10)
        assert failure.returncode != 0 and b"recovery_failed" in failure.stdout
        print("Tags passed: header/XML limits, version isolation, copy/replace, multipart restart, journal replay, unchanged payload/quota, scoped permissions and backup/restore.")


if __name__ == "__main__":
    main()
