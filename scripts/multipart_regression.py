#!/usr/bin/env python3
import argparse
import base64
import concurrent.futures
import hashlib
import http.client
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse
import xml.etree.ElementTree as ET
import zlib

from auth_regression import ACCESS_KEY, SECRET_KEY, sign


PROJECT = pathlib.Path(__file__).resolve().parents[1]
NS = {"s3": "http://s3.amazonaws.com/doc/2006-03-01/"}
CRC64NVME_POLY = 0x9A6C9329AC4BC9B5
CRC64NVME_TABLE = []
for index in range(256):
    value = index
    for _ in range(8):
        value = (value >> 1) ^ CRC64NVME_POLY if value & 1 else value >> 1
    CRC64NVME_TABLE.append(value)


def crc64nvme(payload):
    checksum = 0xFFFFFFFFFFFFFFFF
    for byte in payload:
        checksum = CRC64NVME_TABLE[(checksum ^ byte) & 0xFF] ^ (checksum >> 8)
    return base64.b64encode((checksum ^ 0xFFFFFFFFFFFFFFFF).to_bytes(8, "big")).decode()


def main():
    parser = argparse.ArgumentParser(description="Exercise multipart uploads, recovery and expiration.")
    parser.add_argument("--sdk", action="store_true", help="also verify botocore interoperability")
    arguments = parser.parse_args()
    subprocess.run(["moon", "build", "cmd/main", "--target", "native"], cwd=PROJECT, check=True)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    host = f"127.0.0.1:{port}"
    bucket = "multipart-bucket"
    key = "文件/large +%&.bin"
    path = "/" + bucket + "/" + urllib.parse.quote(key, safe="/")

    def request(method, target, body=b"", headers=None, authenticated=True):
        outgoing = sign(method, target, host, body, extra_headers=headers) if authenticated else headers or {}
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
        try:
            connection.request(method, target, body=body, headers=outgoing)
            response = connection.getresponse()
            return response.status, dict(response.getheaders()), response.read()
        finally:
            connection.close()

    def initiate_response(target=path, algorithm=None, checksum_type=None):
        headers = {"Content-Type": "application/x-multipart-test"}
        if algorithm:
            headers["x-amz-checksum-algorithm"] = algorithm
        if checksum_type:
            headers["x-amz-checksum-type"] = checksum_type
        status, response_headers, body = request("POST", target + "?uploads", headers=headers)
        assert status == 200, (status, body)
        upload = ET.fromstring(body).findtext("s3:UploadId", namespaces=NS)
        assert upload and len(upload) == 64
        return upload, response_headers, body

    def initiate(target=path, algorithm=None, checksum_type=None):
        return initiate_response(target, algorithm, checksum_type)[0]

    def part(upload, number, payload, target=path):
        status, headers, body = request("PUT", target + f"?uploadId={upload}&partNumber={number}", payload)
        assert status == 200, (status, body)
        etag = headers["ETag"]
        assert etag == '"' + hashlib.md5(payload).hexdigest() + '"'
        return etag

    def complete(upload, parts, target=path):
        document = ET.Element("CompleteMultipartUpload")
        for number, etag in parts:
            entry = ET.SubElement(document, "Part")
            ET.SubElement(entry, "PartNumber").text = str(number)
            ET.SubElement(entry, "ETag").text = etag
        return request("POST", target + "?uploadId=" + upload, ET.tostring(document))

    def checksum_value(algorithm, payload):
        if algorithm == "SHA256":
            return base64.b64encode(hashlib.sha256(payload).digest()).decode()
        if algorithm == "CRC32C":
            checksum = 0xffffffff
            for byte in payload:
                checksum ^= byte
                for _ in range(8):
                    checksum = (checksum >> 1) ^ 0x82f63b78 if checksum & 1 else checksum >> 1
            checksum ^= 0xffffffff
            return base64.b64encode(checksum.to_bytes(4, "big")).decode()
        if algorithm == "CRC64NVME":
            return crc64nvme(payload)
        return base64.b64encode(zlib.crc32(payload).to_bytes(4, "big")).decode()

    def part_with_checksum(upload, number, payload, algorithm, target):
        checksum = checksum_value(algorithm, payload)
        status, headers, body = request(
            "PUT", target + f"?uploadId={upload}&partNumber={number}", payload,
            {f"x-amz-checksum-{algorithm.lower()}": checksum})
        assert status == 200, (status, body)
        assert headers[f"x-amz-checksum-{algorithm.lower()}"] == checksum
        return headers["ETag"], checksum

    def complete_with_checksums(upload, parts, algorithm, target, headers=None):
        document = ET.Element("CompleteMultipartUpload")
        for number, etag, checksum in parts:
            entry = ET.SubElement(document, "Part")
            ET.SubElement(entry, "PartNumber").text = str(number)
            ET.SubElement(entry, "ETag").text = etag
            ET.SubElement(entry, "Checksum" + algorithm).text = checksum
        return request("POST", target + "?uploadId=" + upload, ET.tostring(document), headers=headers)

    def error(response, status, code):
        actual, _, body = response
        assert actual == status, (actual, body)
        assert ET.fromstring(body).findtext("Code") == code, body

    def list_parts(upload, query="", target=path):
        status, _, body = request("GET", target + "?uploadId=" + upload + query)
        assert status == 200, (status, body)
        return ET.fromstring(body)

    def list_uploads(query=""):
        status, _, body = request("GET", "/" + bucket + "?uploads" + query)
        assert status == 200, (status, body)
        return ET.fromstring(body)

    with tempfile.TemporaryDirectory(prefix="moon-s3-multipart-") as directory:
        environment = dict(os.environ, MOON_S3_ROOT=directory, MOON_S3_LISTEN=host,
                           MOON_S3_ACCESS_KEY=ACCESS_KEY, MOON_S3_SECRET_KEY=SECRET_KEY,
                           MOON_S3_MULTIPART_TTL_SECONDS="604800")
        with tempfile.TemporaryFile() as server_log:
            server = None

            def start():
                process = subprocess.Popen([str(PROJECT / "_build/native/debug/build/cmd/main/main.exe")],
                                           env=environment, stdout=server_log, stderr=server_log)
                try:
                    for attempt in range(200):
                        if process.poll() is not None:
                            raise RuntimeError("server exited before becoming healthy")
                        try:
                            if request("GET", "/healthz", authenticated=False)[0] == 200:
                                return process
                        except OSError:
                            pass
                        time.sleep(0.05)
                    raise RuntimeError("server did not become healthy")
                except BaseException:
                    process.kill()
                    process.wait()
                    raise

            try:
                server = start()
                assert request("PUT", "/" + bucket)[0] == 200
                assert request("PUT", "/pending-only")[0] == 200
                pending_only = initiate("/pending-only/object")
                error(request("DELETE", "/pending-only"), 409, "BucketNotEmpty")
                assert request("DELETE", "/pending-only/object?uploadId=" + pending_only)[0] == 204
                assert request("DELETE", "/pending-only")[0] == 204
                error(request("POST", path + "?uploads", authenticated=False), 403, "AccessDenied")
                error(request("POST", "/absent-bucket/object?uploads"), 404, "NoSuchBucket")
                assert request("PUT", path, b"original")[0] == 200
                upload = initiate()
                error(request("DELETE", "/" + bucket), 409, "BucketNotEmpty")
                assert request("GET", path)[2] == b"original"
                error(request("GET", path + "?uploadId=" + "0" * 64), 404, "NoSuchUpload")
                error(request("GET", path + "?uploadId=..%2F..%2Fobjects"), 404, "NoSuchUpload")
                for number in ["0", "10001", "-1", "2147483648", "abc"]:
                    error(request("PUT", path + f"?uploadId={upload}&partNumber={number}", b"bad"), 400, "InvalidArgument")
                error(request("PUT", path + f"?uploadId={upload}&partNumber=1&partNumber=2", b"bad"), 400, "InvalidArgument")
                small_etag = part(upload, 1, b"small")
                last_etag = part(upload, 2, b"last")
                error(complete(upload, [(1, small_etag), (2, last_etag)]), 400, "EntityTooSmall")
                error(complete(upload, [(2, last_etag), (1, small_etag)]), 400, "InvalidPartOrder")
                error(complete(upload, [(1, small_etag), (1, small_etag)]), 400, "InvalidPartOrder")
                error(complete(upload, [(3, last_etag)]), 400, "InvalidPart")
                error(complete(upload, [(1, '"' + "0" * 32 + '"')]), 400, "InvalidPart")
                for document in [b"", b"<CompleteMultipartUpload/>", b"<other/>", b"<!DOCTYPE x><CompleteMultipartUpload/>"]:
                    error(request("POST", path + "?uploadId=" + upload, document), 400, "MalformedXML")
                assert request("GET", path)[2] == b"original"
                error(request("GET", "/" + bucket + "/other?uploadId=" + upload), 404, "NoSuchUpload")
                error(request("DELETE", "/" + bucket + "/other?uploadId=" + upload), 404, "NoSuchUpload")
                error(request("GET", path + f"?uploadId={upload}&max-parts=-1"), 400, "InvalidArgument")

                first = bytes(range(256)) * (5 * 1024 * 1024 // 256)
                first_etag = part(upload, 1, first)
                page = list_parts(upload, "&max-parts=1")
                assert page.findtext("s3:IsTruncated", namespaces=NS) == "true"
                assert page.findtext("s3:NextPartNumberMarker", namespaces=NS) == "1"
                assert page.findtext("s3:Part/s3:Size", namespaces=NS) == str(len(first))
                page = list_parts(upload, "&max-parts=1&part-number-marker=1")
                assert page.findtext("s3:Part/s3:PartNumber", namespaces=NS) == "2"
                assert page.findtext("s3:IsTruncated", namespaces=NS) == "false"
                assert list_parts(upload, "&max-parts=0").find("s3:Part", NS) is None
                assert upload in [item.text for item in list_uploads().findall("s3:Upload/s3:UploadId", NS)]
                upload_directory = pathlib.Path(directory) / bucket / ".uploads" / upload
                (upload_directory / "part.2.tmp").write_bytes(b"interrupted write")
                (upload_directory / "assembled").write_bytes(b"interrupted merge")
                server.kill()
                server.wait(timeout=5)
                server = start()
                assert len(list_parts(upload).findall("s3:Part", NS)) == 2
                assert request("GET", path)[2] == b"original"
                last = b"resumed final part"
                last_etag = part(upload, 2, last)
                status, _, body = complete(upload, [(1, first_etag), (2, last_etag)])
                assert status == 200, (status, body)
                completed_etag = ET.fromstring(body).findtext("s3:ETag", namespaces=NS)
                expected_etag = '"' + hashlib.md5(hashlib.md5(first).digest() + hashlib.md5(last).digest()).hexdigest() + '-2"'
                assert completed_etag == expected_etag
                status, metadata, body = request("GET", path)
                assert status == 200 and body == first + last
                assert metadata["ETag"] == expected_etag
                assert metadata["Content-Type"] == "application/x-multipart-test"
                assert request("GET", path, headers={"Range": f"bytes={len(first)-3}-{len(first)+4}"})[2] == first[-3:] + last[:5]
                attributes = {"x-amz-object-attributes": "ObjectParts"}
                status, _, body = request("GET", path + "?attributes", headers={**attributes, "x-amz-max-parts": "1"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:ObjectParts/s3:PartsCount", namespaces=NS) == "2"
                assert document.findtext("s3:ObjectParts/s3:NextPartNumberMarker", namespaces=NS) == "1"
                assert document.findtext("s3:ObjectParts/s3:IsTruncated", namespaces=NS) == "true"
                listed = document.findall("s3:ObjectParts/s3:Part", NS)
                assert len(listed) == 1
                assert listed[0].findtext("s3:PartNumber", namespaces=NS) == "1"
                assert listed[0].findtext("s3:Size", namespaces=NS) == str(len(first))
                status, _, body = request("GET", path + "?attributes", headers={
                    **attributes, "x-amz-max-parts": "1", "x-amz-part-number-marker": "1"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:ObjectParts/s3:NextPartNumberMarker", namespaces=NS) == "2"
                assert document.findtext("s3:ObjectParts/s3:IsTruncated", namespaces=NS) == "false"
                listed = document.findall("s3:ObjectParts/s3:Part", NS)
                assert len(listed) == 1
                assert listed[0].findtext("s3:PartNumber", namespaces=NS) == "2"
                assert listed[0].findtext("s3:Size", namespaces=NS) == str(len(last))
                assert not upload_directory.exists()
                error(request("GET", path + "?uploadId=" + upload), 404, "NoSuchUpload")
                server.kill()
                server.wait(timeout=5)
                server = start()
                assert request("HEAD", path)[1]["ETag"] == expected_etag
                assert request("GET", path)[2] == first + last
                status, _, body = request("GET", path + "?attributes", headers=attributes)
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                listed = document.findall("s3:ObjectParts/s3:Part", NS)
                assert [(part.findtext("s3:PartNumber", namespaces=NS), part.findtext("s3:Size", namespaces=NS))
                        for part in listed] == [("1", str(len(first))), ("2", str(len(last)))]

                checksum_path = "/" + bucket + "/checksum-multipart"
                sha_upload, sha_init_headers, _ = initiate_response(checksum_path, "SHA256")
                assert sha_init_headers["x-amz-checksum-algorithm"] == "SHA256"
                assert sha_init_headers["x-amz-checksum-type"] == "COMPOSITE"
                sha_first, sha_first_digest = part_with_checksum(
                    sha_upload, 1, first, "SHA256", checksum_path)
                sha_last, sha_last_digest = part_with_checksum(
                    sha_upload, 2, last, "SHA256", checksum_path)
                wrong = complete_with_checksums(
                    sha_upload,
                    [(1, sha_first, sha_first_digest),
                     (2, sha_last, base64.b64encode(b"0" * 32).decode())],
                    "SHA256", checksum_path)
                error(wrong, 400, "InvalidPart")
                page = list_parts(sha_upload, "", checksum_path)
                assert page.findtext("s3:ChecksumAlgorithm", namespaces=NS) == "SHA256"
                assert [item.findtext("s3:ChecksumSHA256", namespaces=NS)
                        for item in page.findall("s3:Part", NS)] == [sha_first_digest, sha_last_digest]
                status, _, body = complete_with_checksums(
                    sha_upload,
                    [(1, sha_first, sha_first_digest), (2, sha_last, sha_last_digest)],
                    "SHA256", checksum_path)
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:ChecksumSHA256", namespaces=NS) == base64.b64encode(
                    hashlib.sha256(base64.b64decode(sha_first_digest) + base64.b64decode(sha_last_digest)).digest()).decode()
                assert document.findtext("s3:ChecksumType", namespaces=NS) == "COMPOSITE"
                assert request("GET", checksum_path)[2] == first + last
                status, _, body = request("GET", checksum_path + "?attributes",
                                          headers={"x-amz-object-attributes": "ObjectParts,Checksum"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                composite_sha = base64.b64encode(hashlib.sha256(
                    base64.b64decode(sha_first_digest) + base64.b64decode(sha_last_digest)).digest()).decode()
                assert document.findtext("s3:Checksum/s3:ChecksumType", namespaces=NS) == "COMPOSITE"
                assert document.findtext("s3:Checksum/s3:ChecksumSHA256", namespaces=NS) == composite_sha
                assert [(item.findtext("s3:PartNumber", namespaces=NS),
                         item.findtext("s3:ChecksumSHA256", namespaces=NS))
                        for item in document.findall("s3:ObjectParts/s3:Part", NS)] == \
                    [("1", sha_first_digest), ("2", sha_last_digest)]
                status, headers, _ = request("GET", checksum_path,
                                             headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-sha256"] == composite_sha
                assert headers["x-amz-checksum-type"] == "COMPOSITE"

                crc_path = "/" + bucket + "/crc32-multipart"
                crc_upload, crc_init_headers, _ = initiate_response(crc_path, "CRC32")
                assert crc_init_headers["x-amz-checksum-algorithm"] == "CRC32"
                assert crc_init_headers["x-amz-checksum-type"] == "COMPOSITE"
                crc_payload = b"crc32 multipart payload"
                crc_etag, crc_digest = part_with_checksum(
                    crc_upload, 1, crc_payload, "CRC32", crc_path)
                page = list_parts(crc_upload, "", crc_path)
                assert page.findtext("s3:Part/s3:ChecksumCRC32", namespaces=NS) == crc_digest
                status, _, body = complete_with_checksums(
                    crc_upload, [(1, crc_etag, crc_digest)], "CRC32", crc_path)
                assert status == 200, (status, body)
                status, _, body = request("GET", crc_path + "?attributes",
                                          headers={"x-amz-object-attributes": "ObjectParts,Checksum"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext(
                    "s3:ObjectParts/s3:Part/s3:ChecksumCRC32", namespaces=NS) == crc_digest
                composite_crc32 = base64.b64encode(zlib.crc32(
                    base64.b64decode(crc_digest)).to_bytes(4, "big")).decode()
                assert document.findtext("s3:Checksum/s3:ChecksumCRC32", namespaces=NS) == composite_crc32
                assert document.findtext("s3:Checksum/s3:ChecksumType", namespaces=NS) == "COMPOSITE"

                crc32c_path = "/" + bucket + "/crc32c-multipart"
                crc32c_upload = initiate(crc32c_path, "CRC32C")
                crc32c_payload = b"crc32c multipart payload"
                crc32c_etag, crc32c_digest = part_with_checksum(
                    crc32c_upload, 1, crc32c_payload, "CRC32C", crc32c_path)
                page = list_parts(crc32c_upload, "", crc32c_path)
                assert page.findtext("s3:ChecksumAlgorithm", namespaces=NS) == "CRC32C"
                assert page.findtext("s3:Part/s3:ChecksumCRC32C", namespaces=NS) == crc32c_digest
                wrong_algorithm = complete_with_checksums(
                    crc32c_upload, [(1, crc32c_etag, crc32c_digest)], "CRC32C",
                    crc32c_path, headers={"x-amz-checksum-crc32": "AAAAAA=="})
                error(wrong_algorithm, 400, "InvalidRequest")
                status, _, body = complete_with_checksums(
                    crc32c_upload, [(1, crc32c_etag, crc32c_digest)], "CRC32C", crc32c_path)
                assert status == 200, (status, body)
                assert request("GET", crc32c_path)[2] == crc32c_payload
                composite_crc32c = checksum_value(
                    "CRC32C", base64.b64decode(crc32c_digest))
                status, headers, _ = request(
                    "HEAD", crc32c_path, headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-crc32c"] == composite_crc32c
                assert headers["x-amz-checksum-type"] == "COMPOSITE"
                status, _, body = request("GET", crc32c_path + "?attributes",
                                          headers={"x-amz-object-attributes": "ObjectParts,Checksum"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext(
                    "s3:ObjectParts/s3:Part/s3:ChecksumCRC32C", namespaces=NS) == crc32c_digest
                assert document.findtext("s3:Checksum/s3:ChecksumCRC32C", namespaces=NS) == composite_crc32c
                assert document.findtext("s3:Checksum/s3:ChecksumType", namespaces=NS) == "COMPOSITE"

                for algorithm, checksum_type in [("CRC64NVME", "COMPOSITE"), ("SHA256", "FULL_OBJECT")]:
                    error(request("POST", "/" + bucket + "/invalid-checksum-type?uploads",
                                  headers={"x-amz-checksum-algorithm": algorithm,
                                           "x-amz-checksum-type": checksum_type}),
                          400, "InvalidRequest")
                error(request("POST", "/" + bucket + "/invalid-checksum-type?uploads",
                              headers={"x-amz-checksum-type": "FULL_OBJECT"}),
                      400, "InvalidRequest")
                error(request("POST", "/" + bucket + "/invalid-checksum-type?uploads",
                              headers={"x-amz-checksum-algorithm": "CRC64NVME",
                                       "x-amz-checksum-type": "PART"}),
                      400, "InvalidArgument")

                crc32_full_path = "/" + bucket + "/crc32-full-object"
                crc32_full_upload, crc32_full_init_headers, _ = initiate_response(
                    crc32_full_path, "CRC32", "FULL_OBJECT")
                assert crc32_full_init_headers["x-amz-checksum-algorithm"] == "CRC32"
                assert crc32_full_init_headers["x-amz-checksum-type"] == "FULL_OBJECT"
                crc32_full_payload = b"crc32 full object multipart payload"
                crc32_full_etag, crc32_full_part = part_with_checksum(
                    crc32_full_upload, 1, crc32_full_payload, "CRC32", crc32_full_path)
                page = list_parts(crc32_full_upload, "", crc32_full_path)
                assert page.findtext("s3:ChecksumAlgorithm", namespaces=NS) == "CRC32"
                assert page.findtext("s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                assert page.findtext("s3:Part/s3:ChecksumCRC32", namespaces=NS) == crc32_full_part
                upload_record = next(item for item in list_uploads().findall("s3:Upload", NS)
                                     if item.findtext("s3:UploadId", namespaces=NS) == crc32_full_upload)
                assert upload_record.findtext("s3:ChecksumAlgorithm", namespaces=NS) == "CRC32"
                assert upload_record.findtext("s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                error(complete_with_checksums(
                    crc32_full_upload, [(1, crc32_full_etag, crc32_full_part)], "CRC32",
                    crc32_full_path, headers={"x-amz-checksum-type": "COMPOSITE"}),
                    400, "BadDigest")
                error(complete_with_checksums(
                    crc32_full_upload, [(1, crc32_full_etag, crc32_full_part)], "CRC32",
                    crc32_full_path, headers={"x-amz-checksum-type": "FULL_OBJECT",
                                              "x-amz-checksum-crc32": "AAAAAA=="}),
                    400, "BadDigest")
                status, _, body = complete_with_checksums(
                    crc32_full_upload, [(1, crc32_full_etag, crc32_full_part)], "CRC32",
                    crc32_full_path, headers={"x-amz-checksum-type": "FULL_OBJECT"})
                assert status == 200, (status, body)
                crc32_full_value = checksum_value("CRC32", crc32_full_payload)
                document = ET.fromstring(body)
                assert document.findtext("s3:ChecksumCRC32", namespaces=NS) == crc32_full_value
                assert document.findtext("s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                status, headers, _ = request(
                    "HEAD", crc32_full_path, headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-crc32"] == crc32_full_value
                assert headers["x-amz-checksum-type"] == "FULL_OBJECT"

                crc32c_full_path = "/" + bucket + "/crc32c-full-object"
                crc32c_full_upload = initiate(crc32c_full_path, "CRC32C", "FULL_OBJECT")
                crc32c_full_payload = b"crc32c full object multipart payload"
                crc32c_full_etag, crc32c_full_part = part_with_checksum(
                    crc32c_full_upload, 1, crc32c_full_payload, "CRC32C", crc32c_full_path)
                crc32c_full_value = checksum_value("CRC32C", crc32c_full_payload)
                status, _, body = complete_with_checksums(
                    crc32c_full_upload, [(1, crc32c_full_etag, crc32c_full_part)], "CRC32C",
                    crc32c_full_path, headers={"x-amz-checksum-type": "FULL_OBJECT",
                                               "x-amz-checksum-crc32c": crc32c_full_value})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:ChecksumCRC32C", namespaces=NS) == crc32c_full_value
                assert document.findtext("s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                status, headers, _ = request(
                    "HEAD", crc32c_full_path, headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-crc32c"] == crc32c_full_value
                assert headers["x-amz-checksum-type"] == "FULL_OBJECT"

                crc64_path = "/" + bucket + "/crc64-multipart"
                crc64_upload, crc64_init_headers, _ = initiate_response(crc64_path, "CRC64NVME")
                assert crc64_init_headers["x-amz-checksum-algorithm"] == "CRC64NVME"
                assert crc64_init_headers["x-amz-checksum-type"] == "FULL_OBJECT"
                crc64_first, crc64_first_part = part_with_checksum(
                    crc64_upload, 1, first, "CRC64NVME", crc64_path)
                crc64_last, crc64_last_part = part_with_checksum(
                    crc64_upload, 2, last, "CRC64NVME", crc64_path)
                crc64_value = checksum_value("CRC64NVME", first + last)
                page = list_parts(crc64_upload, "", crc64_path)
                assert page.findtext("s3:ChecksumAlgorithm", namespaces=NS) == "CRC64NVME"
                assert page.findtext("s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                assert [item.findtext("s3:ChecksumCRC64NVME", namespaces=NS)
                        for item in page.findall("s3:Part", NS)] == [crc64_first_part, crc64_last_part]
                upload_record = next(item for item in list_uploads().findall("s3:Upload", NS)
                                     if item.findtext("s3:UploadId", namespaces=NS) == crc64_upload)
                assert upload_record.findtext("s3:ChecksumAlgorithm", namespaces=NS) == "CRC64NVME"
                assert upload_record.findtext("s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                error(complete_with_checksums(
                    crc64_upload,
                    [(1, crc64_first, crc64_first_part), (2, crc64_last, crc64_last_part)],
                    "CRC64NVME", crc64_path,
                    headers={"x-amz-checksum-type": "COMPOSITE"}), 400, "BadDigest")
                error(complete_with_checksums(
                    crc64_upload,
                    [(1, crc64_first, crc64_first_part), (2, crc64_last, crc64_last_part)],
                    "CRC64NVME", crc64_path,
                    headers={"x-amz-checksum-type": "FULL_OBJECT",
                             "x-amz-checksum-crc64nvme": crc64nvme(b"wrong")}),
                    400, "BadDigest")
                status, _, body = complete_with_checksums(
                    crc64_upload,
                    [(1, crc64_first, crc64_first_part), (2, crc64_last, crc64_last_part)],
                    "CRC64NVME", crc64_path,
                    headers={"x-amz-checksum-type": "FULL_OBJECT",
                             "x-amz-checksum-crc64nvme": crc64_value})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:ChecksumCRC64NVME", namespaces=NS) == crc64_value
                assert document.findtext("s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                assert request("GET", crc64_path)[2] == first + last
                status, headers, _ = request(
                    "GET", crc64_path, headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-crc64nvme"] == crc64_value
                assert headers["x-amz-checksum-type"] == "FULL_OBJECT"
                status, _, body = request(
                    "GET", crc64_path + "?attributes",
                    headers={"x-amz-object-attributes": "ObjectParts,Checksum"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:Checksum/s3:ChecksumCRC64NVME", namespaces=NS) == crc64_value
                assert document.findtext("s3:Checksum/s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                assert [(item.findtext("s3:PartNumber", namespaces=NS),
                         item.findtext("s3:ChecksumCRC64NVME", namespaces=NS))
                        for item in document.findall("s3:ObjectParts/s3:Part", NS)] == \
                    [("1", crc64_first_part), ("2", crc64_last_part)]

                copy_source_path = "/" + bucket + "/crc32c-copy-source"
                copy_source_payload = b"crc32c upload part copy source"
                assert request("PUT", copy_source_path, copy_source_payload)[0] == 200
                copy_path = "/" + bucket + "/crc32c-copy-part"
                copy_upload = initiate(copy_path, "CRC32C")
                status, _, body = request(
                    "PUT", copy_path + f"?uploadId={copy_upload}&partNumber=1",
                    headers={"x-amz-copy-source": copy_source_path,
                             "x-amz-checksum-algorithm": "CRC32C"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                copied_etag = document.findtext("s3:ETag", namespaces=NS)
                copied_checksum = document.findtext("s3:ChecksumCRC32C", namespaces=NS)
                assert copied_checksum == checksum_value("CRC32C", copy_source_payload)
                status, _, body = complete_with_checksums(
                    copy_upload, [(1, copied_etag, copied_checksum)], "CRC32C", copy_path)
                assert status == 200, (status, body)
                assert request("GET", copy_path)[2] == copy_source_payload

                crc64_copy_path = "/" + bucket + "/crc64-copy-part"
                crc64_copy_upload = initiate(crc64_copy_path, "CRC64NVME")
                status, _, body = request(
                    "PUT", crc64_copy_path + f"?uploadId={crc64_copy_upload}&partNumber=1",
                    headers={"x-amz-copy-source": copy_source_path,
                             "x-amz-checksum-algorithm": "CRC64NVME"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                copied_etag = document.findtext("s3:ETag", namespaces=NS)
                copied_checksum = document.findtext("s3:ChecksumCRC64NVME", namespaces=NS)
                assert copied_checksum == checksum_value("CRC64NVME", copy_source_payload)
                status, _, body = complete_with_checksums(
                    crc64_copy_upload, [(1, copied_etag, copied_checksum)],
                    "CRC64NVME", crc64_copy_path,
                    headers={"x-amz-checksum-crc64nvme": copied_checksum})
                assert status == 200, (status, body)
                assert request("GET", crc64_copy_path)[2] == copy_source_payload

                aborted = initiate()
                part(aborted, 1, b"discarded")
                assert request("DELETE", path + "?uploadId=" + aborted)[0] == 204
                assert not (pathlib.Path(directory) / bucket / ".uploads" / aborted).exists()
                error(request("GET", path + "?uploadId=" + aborted), 404, "NoSuchUpload")
                assert request("GET", path)[2] == first + last
                empty = initiate("/" + bucket + "/empty")
                empty_etag = part(empty, 1, b"", "/" + bucket + "/empty")
                assert complete(empty, [(1, empty_etag)], "/" + bucket + "/empty")[0] == 200
                assert request("GET", "/" + bucket + "/empty")[2] == b""

                versioned_bucket = "/multipart-versioned"
                versioned_path = versioned_bucket + "/object"
                assert request("PUT", versioned_bucket)[0] == 200
                assert request("PUT", versioned_bucket + "?versioning",
                               b"<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>")[0] == 200
                versioned_upload = initiate(versioned_path)
                versioned_first = part(versioned_upload, 1, first, versioned_path)
                versioned_last = part(versioned_upload, 2, last, versioned_path)
                status, completed_headers, body = complete(
                    versioned_upload, [(1, versioned_first), (2, versioned_last)], versioned_path)
                assert status == 200, (status, body)
                version_id = next(value for name, value in completed_headers.items() if name.lower() == "x-amz-version-id")
                status, _, body = request("GET", versioned_path + "?attributes&versionId=" + version_id,
                                          headers=attributes)
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:ObjectParts/s3:PartsCount", namespaces=NS) == "2"
                assert [(item.findtext("s3:PartNumber", namespaces=NS), item.findtext("s3:Size", namespaces=NS))
                        for item in document.findall("s3:ObjectParts/s3:Part", NS)] == [
                            ("1", str(len(first))), ("2", str(len(last)))]
                assert request("PUT", versioned_path, b"replacement")[0] == 200
                assert request("GET", versioned_path)[2] == b"replacement"
                status, _, body = request("GET", versioned_path + "?attributes&versionId=" + version_id,
                                          headers={"x-amz-object-attributes": "ObjectParts"})
                assert status == 200, (status, body)
                assert len(ET.fromstring(body).findall("s3:ObjectParts/s3:Part", NS)) == 2

                versioned_checksum_path = versioned_bucket + "/checksum"
                versioned_checksum = initiate(versioned_checksum_path, "SHA256")
                checksum_payload = b"versioned checksum payload"
                checksum_etag, checksum_digest = part_with_checksum(
                    versioned_checksum, 1, checksum_payload, "SHA256",
                    versioned_checksum_path)
                status, completed_headers, body = complete_with_checksums(
                    versioned_checksum, [(1, checksum_etag, checksum_digest)],
                    "SHA256", versioned_checksum_path)
                assert status == 200, (status, body)
                checksum_version = next(value for name, value in completed_headers.items()
                                        if name.lower() == "x-amz-version-id")
                version_composite = base64.b64encode(hashlib.sha256(
                    base64.b64decode(checksum_digest)).digest()).decode()
                status, _, body = request(
                    "GET", versioned_checksum_path + "?attributes&versionId=" + checksum_version,
                    headers={"x-amz-object-attributes": "ObjectParts,Checksum"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext(
                    "s3:ObjectParts/s3:Part/s3:ChecksumSHA256",
                    namespaces=NS) == checksum_digest
                assert document.findtext("s3:Checksum/s3:ChecksumSHA256", namespaces=NS) == version_composite
                assert document.findtext("s3:Checksum/s3:ChecksumType", namespaces=NS) == "COMPOSITE"
                status, headers, _ = request(
                    "GET", versioned_checksum_path + "?versionId=" + checksum_version,
                    headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-sha256"] == version_composite
                assert headers["x-amz-checksum-type"] == "COMPOSITE"

                versioned_crc64_path = versioned_bucket + "/crc64-checksum"
                versioned_crc64 = initiate(versioned_crc64_path, "CRC64NVME")
                versioned_crc64_payload = b"versioned crc64 checksum payload"
                versioned_crc64_etag, versioned_crc64_part = part_with_checksum(
                    versioned_crc64, 1, versioned_crc64_payload, "CRC64NVME",
                    versioned_crc64_path)
                versioned_crc64_value = checksum_value("CRC64NVME", versioned_crc64_payload)
                status, completed_headers, body = complete_with_checksums(
                    versioned_crc64, [(1, versioned_crc64_etag, versioned_crc64_part)],
                    "CRC64NVME", versioned_crc64_path,
                    headers={"x-amz-checksum-crc64nvme": versioned_crc64_value})
                assert status == 200, (status, body)
                versioned_crc64_version = next(value for name, value in completed_headers.items()
                                               if name.lower() == "x-amz-version-id")
                assert request("PUT", versioned_crc64_path, b"replacement")[0] == 200
                status, headers, _ = request(
                    "GET", versioned_crc64_path + "?versionId=" + versioned_crc64_version,
                    headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-crc64nvme"] == versioned_crc64_value
                assert headers["x-amz-checksum-type"] == "FULL_OBJECT"
                status, _, body = request(
                    "GET", versioned_crc64_path + "?attributes&versionId=" + versioned_crc64_version,
                    headers={"x-amz-object-attributes": "ObjectParts,Checksum"})
                assert status == 200, (status, body)
                document = ET.fromstring(body)
                assert document.findtext("s3:Checksum/s3:ChecksumCRC64NVME", namespaces=NS) == versioned_crc64_value
                assert document.findtext("s3:Checksum/s3:ChecksumType", namespaces=NS) == "FULL_OBJECT"
                assert document.findtext("s3:ObjectParts/s3:Part/s3:ChecksumCRC64NVME", namespaces=NS) == versioned_crc64_part

                pending = [initiate(), initiate(), initiate("/" + bucket + "/z")]
                found = []
                markers = "&max-uploads=1"
                for attempt in range(10):
                    page = list_uploads(markers)
                    found += [item.text for item in page.findall("s3:Upload/s3:UploadId", NS)]
                    if page.findtext("s3:IsTruncated", namespaces=NS) == "false":
                        break
                    markers = "&max-uploads=1&key-marker=" + urllib.parse.quote(page.findtext("s3:NextKeyMarker", namespaces=NS), safe="")
                    markers += "&upload-id-marker=" + page.findtext("s3:NextUploadIdMarker", namespaces=NS)
                assert sorted(found) == sorted(pending)
                assert len(list_uploads("&prefix=z").findall("s3:Upload", NS)) == 1
                for target, pending_id in [(path, pending[0]), (path, pending[1]), ("/" + bucket + "/z", pending[2])]:
                    assert request("DELETE", target + "?uploadId=" + pending_id)[0] == 204

                concurrent_upload = initiate()
                def concurrent_part(number):
                    return part(concurrent_upload, number, str(number).encode())
                with concurrent.futures.ThreadPoolExecutor(max_workers=4) as executor:
                    assert len(list(executor.map(concurrent_part, [1, 2, 3, 4]))) == 4
                assert len(list_parts(concurrent_upload).findall("s3:Part", NS)) == 4
                assert request("DELETE", path + "?uploadId=" + concurrent_upload)[0] == 204

                expired = initiate()
                part(expired, 1, b"expired")
                expired_directory = pathlib.Path(directory) / bucket / ".uploads" / expired
                manifest = expired_directory / "manifest"
                manifest.write_text("\n".join("initiated=1" if line.startswith("initiated=") else line for line in manifest.read_text().split("\n")))
                error(request("GET", path + "?uploadId=" + expired), 404, "NoSuchUpload")
                assert not expired_directory.exists()
                expired = initiate()
                expired_directory = pathlib.Path(directory) / bucket / ".uploads" / expired
                manifest = expired_directory / "manifest"
                manifest.write_text("\n".join("initiated=1" if line.startswith("initiated=") else line for line in manifest.read_text().split("\n")))
                orphan_directory = pathlib.Path(directory) / bucket / ".uploads" / ("f" * 64)
                orphan_directory.mkdir()
                (orphan_directory / "manifest").write_bytes(b"interrupted manifest")
                os.utime(orphan_directory, (1, 1))
                server.kill()
                server.wait(timeout=5)
                server = start()
                assert not expired_directory.exists()
                assert not orphan_directory.exists()
                assert not list_uploads().findall("s3:Upload", NS)
                assert request("GET", path)[2] == first + last
                status, headers, _ = request(
                    "HEAD", crc64_path, headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-crc64nvme"] == crc64_value
                assert headers["x-amz-checksum-type"] == "FULL_OBJECT"
                status, headers, _ = request(
                    "GET", versioned_crc64_path + "?versionId=" + versioned_crc64_version,
                    headers={"x-amz-checksum-mode": "ENABLED"})
                assert status == 200
                assert headers["x-amz-checksum-crc64nvme"] == versioned_crc64_value
                assert headers["x-amz-checksum-type"] == "FULL_OBJECT"
                status, _, body = request("GET", versioned_path + "?attributes&versionId=" + version_id,
                                          headers={"x-amz-object-attributes": "ObjectParts"})
                assert status == 200, (status, body)
                assert len(ET.fromstring(body).findall("s3:ObjectParts/s3:Part", NS)) == 2
                print("Multipart HTTP regression passed: lifecycle, recovery, ETags, paging, concurrency, abort and expiry.")

                if arguments.sdk:
                    import botocore.config
                    import botocore.session
                    client = botocore.session.get_session().create_client(
                        "s3", endpoint_url="http://" + host, region_name="us-east-1",
                        aws_access_key_id=ACCESS_KEY, aws_secret_access_key=SECRET_KEY,
                        config=botocore.config.Config(signature_version="s3v4", s3={"addressing_style": "path"}, proxies={}),
                    )
                    try:
                        sdk_key = "sdk/100MiB.bin"
                        parameters = {"Bucket": bucket, "Key": sdk_key}
                        sdk_upload = client.create_multipart_upload(**parameters, ContentType="application/octet-stream")["UploadId"]
                        chunk = bytes(range(256)) * (10 * 1024 * 1024 // 256)
                        parts = []
                        expected_hash = hashlib.sha256()
                        for number in range(1, 11):
                            etag = client.upload_part(**parameters, UploadId=sdk_upload, PartNumber=number, Body=chunk)["ETag"]
                            parts.append({"PartNumber": number, "ETag": etag})
                            expected_hash.update(chunk)
                        assert len(client.list_parts(**parameters, UploadId=sdk_upload)["Parts"]) == 10
                        assert sdk_upload in [item["UploadId"] for item in client.list_multipart_uploads(Bucket=bucket).get("Uploads", [])]
                        result = client.complete_multipart_upload(**parameters, UploadId=sdk_upload, MultipartUpload={"Parts": parts})
                        assert result["ETag"].endswith('-10"')
                        assert client.head_object(**parameters)["ContentLength"] == 100 * 1024 * 1024
                        attributes = client.get_object_attributes(
                            **parameters, ObjectAttributes=["ObjectParts"], MaxParts=3)
                        assert attributes["ObjectParts"]["TotalPartsCount"] == 10
                        assert attributes["ObjectParts"]["IsTruncated"] is True
                        assert attributes["ObjectParts"]["NextPartNumberMarker"] == 3
                        assert [item["PartNumber"] for item in attributes["ObjectParts"]["Parts"]] == [1, 2, 3]
                        assert all(item["Size"] == len(chunk) for item in attributes["ObjectParts"]["Parts"])
                        downloaded = hashlib.sha256()
                        with client.get_object(**parameters)["Body"] as body:
                            while block := body.read(65536):
                                downloaded.update(block)
                        assert downloaded.digest() == expected_hash.digest()
                        with client.get_object(**parameters, Range="bytes=10485750-10485780")["Body"] as body:
                            assert body.read() == chunk[-10:] + chunk[:21]
                        checksum_key = "sdk/checksum.bin"
                        checksum_parameters = {"Bucket": bucket, "Key": checksum_key}
                        created = client.create_multipart_upload(
                            **checksum_parameters, ChecksumAlgorithm="SHA256")
                        assert created["ChecksumAlgorithm"] == "SHA256"
                        assert created["ChecksumType"] == "COMPOSITE"
                        checksum_upload = created["UploadId"]
                        checksum_parts = []
                        checksum_chunk = bytes(range(256)) * (5 * 1024 * 1024 // 256)
                        for number in (1, 2):
                            digest = base64.b64encode(
                                hashlib.sha256(checksum_chunk).digest()).decode()
                            uploaded = client.upload_part(
                                **checksum_parameters, UploadId=checksum_upload,
                                PartNumber=number, Body=checksum_chunk,
                                ChecksumAlgorithm="SHA256", ChecksumSHA256=digest)
                            assert uploaded["ChecksumSHA256"] == digest
                            checksum_parts.append({
                                "PartNumber": number,
                                "ETag": uploaded["ETag"],
                                "ChecksumSHA256": digest,
                            })
                        listed = client.list_parts(
                            **checksum_parameters, UploadId=checksum_upload)
                        assert listed["ChecksumAlgorithm"] == "SHA256"
                        assert listed["ChecksumType"] == "COMPOSITE"
                        assert [item["ChecksumSHA256"] for item in listed["Parts"]] == \
                            [item["ChecksumSHA256"] for item in checksum_parts]
                        client.complete_multipart_upload(
                            **checksum_parameters, UploadId=checksum_upload,
                            MultipartUpload={"Parts": checksum_parts})
                        composite_sha = base64.b64encode(hashlib.sha256(b"".join(
                            base64.b64decode(item["ChecksumSHA256"])
                            for item in checksum_parts)).digest()).decode()
                        downloaded = client.get_object(**checksum_parameters, ChecksumMode="ENABLED")
                        with downloaded["Body"] as body:
                            assert body.read() == checksum_chunk * 2
                        assert downloaded["ChecksumSHA256"] == composite_sha
                        assert downloaded["ChecksumType"] == "COMPOSITE"
                        attributes = client.get_object_attributes(
                            **checksum_parameters, ObjectAttributes=["ObjectParts", "Checksum"])
                        assert attributes["Checksum"]["ChecksumSHA256"] == composite_sha
                        assert attributes["Checksum"]["ChecksumType"] == "COMPOSITE"
                        assert [item["ChecksumSHA256"]
                                for item in attributes["ObjectParts"]["Parts"]] == \
                            [item["ChecksumSHA256"] for item in checksum_parts]
                        client.delete_object(**checksum_parameters)

                        crc64_key = "sdk/crc64-multipart.bin"
                        crc64_parameters = {"Bucket": bucket, "Key": crc64_key}
                        created = client.create_multipart_upload(
                            **crc64_parameters, ChecksumAlgorithm="CRC64NVME",
                            ChecksumType="FULL_OBJECT")
                        assert created["ChecksumAlgorithm"] == "CRC64NVME"
                        assert created["ChecksumType"] == "FULL_OBJECT"
                        crc64_upload = created["UploadId"]
                        crc64_chunk = b"crc64 multipart sdk payload" * 1000
                        crc64_digest = crc64nvme(crc64_chunk)
                        uploaded = client.upload_part(
                            **crc64_parameters, UploadId=crc64_upload, PartNumber=1,
                            Body=crc64_chunk, ChecksumAlgorithm="CRC64NVME",
                            ChecksumCRC64NVME=crc64_digest)
                        assert uploaded["ChecksumCRC64NVME"] == crc64_digest
                        listed = client.list_parts(
                            **crc64_parameters, UploadId=crc64_upload)
                        assert listed["ChecksumAlgorithm"] == "CRC64NVME"
                        assert listed["ChecksumType"] == "FULL_OBJECT"
                        assert listed["Parts"][0]["ChecksumCRC64NVME"] == crc64_digest
                        uploads = client.list_multipart_uploads(Bucket=bucket)["Uploads"]
                        matched = next(item for item in uploads if item["UploadId"] == crc64_upload)
                        assert matched["ChecksumAlgorithm"] == "CRC64NVME"
                        assert matched["ChecksumType"] == "FULL_OBJECT"
                        completed = client.complete_multipart_upload(
                            **crc64_parameters, UploadId=crc64_upload,
                            ChecksumType="FULL_OBJECT", ChecksumCRC64NVME=crc64_digest,
                            MultipartUpload={"Parts": [{
                                "PartNumber": 1,
                                "ETag": uploaded["ETag"],
                                "ChecksumCRC64NVME": crc64_digest,
                            }]})
                        assert completed["ChecksumCRC64NVME"] == crc64_digest
                        assert completed["ChecksumType"] == "FULL_OBJECT"
                        downloaded = client.get_object(
                            **crc64_parameters, ChecksumMode="ENABLED")
                        with downloaded["Body"] as body:
                            assert body.read() == crc64_chunk
                        assert downloaded["ChecksumCRC64NVME"] == crc64_digest
                        assert downloaded["ChecksumType"] == "FULL_OBJECT"
                        attributes = client.get_object_attributes(
                            **crc64_parameters, ObjectAttributes=["ObjectParts", "Checksum"])
                        assert attributes["Checksum"]["ChecksumCRC64NVME"] == crc64_digest
                        assert attributes["Checksum"]["ChecksumType"] == "FULL_OBJECT"
                        assert attributes["ObjectParts"]["Parts"][0]["ChecksumCRC64NVME"] == crc64_digest
                        client.delete_object(**crc64_parameters)

                        copy_source_key = "sdk/copy-source.bin"
                        copy_payload = b"multipart copy checksum payload"
                        client.put_object(Bucket=bucket, Key=copy_source_key, Body=copy_payload)
                        copied_key = "sdk/copied.bin"
                        copied_upload = client.create_multipart_upload(
                            Bucket=bucket, Key=copied_key, ChecksumAlgorithm="SHA256")["UploadId"]
                        copied = client.upload_part_copy(
                            Bucket=bucket, Key=copied_key, UploadId=copied_upload,
                            PartNumber=1,
                            CopySource={"Bucket": bucket, "Key": copy_source_key})
                        copied_checksum = copied["CopyPartResult"]["ChecksumSHA256"]
                        assert copied_checksum == base64.b64encode(
                            hashlib.sha256(copy_payload).digest()).decode()
                        client.complete_multipart_upload(
                            Bucket=bucket, Key=copied_key, UploadId=copied_upload,
                            MultipartUpload={"Parts": [{
                                "PartNumber": 1,
                                "ETag": copied["CopyPartResult"]["ETag"],
                                "ChecksumSHA256": copied_checksum,
                            }]})
                        with client.get_object(Bucket=bucket, Key=copied_key)["Body"] as body:
                            assert body.read() == copy_payload
                        client.delete_object(Bucket=bucket, Key=copied_key)
                        crc64_copy_key = "sdk/copied-crc64.bin"
                        crc64_copy_upload = client.create_multipart_upload(
                            Bucket=bucket, Key=crc64_copy_key,
                            ChecksumAlgorithm="CRC64NVME", ChecksumType="FULL_OBJECT")["UploadId"]
                        copied = client.upload_part_copy(
                            Bucket=bucket, Key=crc64_copy_key, UploadId=crc64_copy_upload,
                            PartNumber=1,
                            CopySource={"Bucket": bucket, "Key": copy_source_key})
                        copied_crc64 = copied["CopyPartResult"]["ChecksumCRC64NVME"]
                        assert copied_crc64 == crc64nvme(copy_payload)
                        listed = client.list_parts(
                            Bucket=bucket, Key=crc64_copy_key, UploadId=crc64_copy_upload)
                        assert listed["ChecksumType"] == "FULL_OBJECT"
                        assert listed["Parts"][0]["ChecksumCRC64NVME"] == copied_crc64
                        completed = client.complete_multipart_upload(
                            Bucket=bucket, Key=crc64_copy_key, UploadId=crc64_copy_upload,
                            ChecksumType="FULL_OBJECT", ChecksumCRC64NVME=copied_crc64,
                            MultipartUpload={"Parts": [{
                                "PartNumber": 1,
                                "ETag": copied["CopyPartResult"]["ETag"],
                                "ChecksumCRC64NVME": copied_crc64,
                            }]})
                        assert completed["ChecksumCRC64NVME"] == copied_crc64
                        assert completed["ChecksumType"] == "FULL_OBJECT"
                        downloaded = client.get_object(
                            Bucket=bucket, Key=crc64_copy_key, ChecksumMode="ENABLED")
                        with downloaded["Body"] as body:
                            assert body.read() == copy_payload
                        assert downloaded["ChecksumCRC64NVME"] == copied_crc64
                        assert downloaded["ChecksumType"] == "FULL_OBJECT"
                        client.delete_object(Bucket=bucket, Key=crc64_copy_key)
                        client.delete_object(Bucket=bucket, Key=copy_source_key)
                        sdk_abort = client.create_multipart_upload(**parameters)["UploadId"]
                        client.abort_multipart_upload(**parameters, UploadId=sdk_abort)
                        assert not client.list_multipart_uploads(Bucket=bucket).get("Uploads")
                        client.delete_object(**parameters)
                        print("Botocore multipart passed: lifecycle, SHA-256/CRC64NVME checksums and 100 MiB round trip with cross-part Range.")
                    finally:
                        client.close()
            except BaseException:
                server_log.seek(0)
                print(server_log.read().decode(errors="replace"))
                raise
            finally:
                if server is not None:
                    server.terminate()
                    try:
                        server.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        server.kill()
                        server.wait()
            result = subprocess.run([sys.executable, "scripts/admin.py", "check", "--root", directory],
                                    cwd=PROJECT, capture_output=True, text=True, timeout=60)
            assert result.returncode == 0, result.stdout + result.stderr


if __name__ == "__main__":
    main()
