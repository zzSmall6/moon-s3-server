#!/usr/bin/env python3
import argparse
import base64
import concurrent.futures
import hashlib
import hmac
import http.client
import json
import pathlib
import socket
import subprocess
import tempfile
import time
import zlib

from auth_regression import ACCESS_KEY, SECRET_KEY
from operations_regression import PROJECT, free_port, running
from s3_client import ClientError, S3Client, object_path, signing_headers


def crc32c_value(body):
    checksum = 0xffffffff
    for byte in body:
        checksum ^= byte
        for _ in range(8):
            checksum = (checksum >> 1) ^ 0x82f63b78 if checksum & 1 else checksum >> 1
    return base64.b64encode((checksum ^ 0xffffffff).to_bytes(4, "big")).decode()


def crc64nvme_value(body):
    checksum = 0xffffffffffffffff
    for byte in body:
        checksum ^= byte
        for _ in range(8):
            checksum = (checksum >> 1) ^ 0x9a6c9329ac4bc9b5 if checksum & 1 else checksum >> 1
    return base64.b64encode((checksum ^ 0xffffffffffffffff).to_bytes(8, "big")).decode()


def digest_headers(method, path, port, body, extra=None):
    return signing_headers(method, path, f"127.0.0.1:{port}", hashlib.sha256(body).hexdigest(),
                           extra or {}, ACCESS_KEY, SECRET_KEY, "us-east-1")


def pending(port, path, length, prefix, headers=None, chunked=False):
    connection = socket.create_connection(("127.0.0.1", port), timeout=10)
    outgoing = dict(headers or {}, host=f"127.0.0.1:{port}")
    outgoing["Transfer-Encoding" if chunked else "Content-Length"] = "chunked" if chunked else str(length)
    head = f"PUT {path} HTTP/1.1\r\n" + "".join(f"{name}: {value}\r\n" for name, value in outgoing.items()) + "\r\n"
    connection.sendall(head.encode() + prefix)
    return connection


def expecting_continue(port, path, body, headers):
    connection = socket.create_connection(("127.0.0.1", port), timeout=10)
    outgoing = dict(headers or {}, host=f"127.0.0.1:{port}", **{
        "Expect": "100-continue",
        "Content-Length": str(len(body)),
    })
    head = f"PUT {path} HTTP/1.1\r\n" + "".join(f"{name}: {value}\r\n" for name, value in outgoing.items()) + "\r\n"
    connection.sendall(head.encode())
    received = b""
    while b"\r\n\r\n" not in received:
        received += connection.recv(4096)
    assert received.startswith(b"HTTP/1.1 100 Continue\r\n"), received
    connection.sendall(body)
    return connection


def aws_chunked_body(body, checksum):
    chunks = [body[index:index + 123] for index in range(0, len(body), 123)]
    encoded = b"".join(f"{len(chunk):x}\r\n".encode() + chunk + b"\r\n" for chunk in chunks)
    return encoded + b"0\r\nx-amz-checksum-crc32: " + checksum.encode() + b"\r\n\r\n"


def aws_chunked_headers(path, port, body, extra=None):
    return signing_headers("PUT", path, f"127.0.0.1:{port}", "STREAMING-UNSIGNED-PAYLOAD-TRAILER", {
        "Content-Encoding": "aws-chunked",
        "x-amz-decoded-content-length": str(len(body)),
        "x-amz-trailer": "x-amz-checksum-crc32",
        "x-amz-sdk-checksum-algorithm": "CRC32",
        **(extra or {}),
    }, ACCESS_KEY, SECRET_KEY, "us-east-1")


def signed_chunk_headers(path, port, body, extra=None):
    decoded_length = str(len(body))
    if extra and "x-amz-decoded-content-length" in extra:
        decoded_length = extra["x-amz-decoded-content-length"]
    return signing_headers("PUT", path, f"127.0.0.1:{port}", "STREAMING-AWS4-HMAC-SHA256-PAYLOAD", {
        "Content-Encoding": "aws-chunked",
        "x-amz-decoded-content-length": decoded_length,
        **(extra or {}),
    }, ACCESS_KEY, SECRET_KEY, "us-east-1")


def signed_trailer_headers(path, port, body, trailer, algorithm, extra=None,
                           include_content_encoding=True):
    decoded_length = str(len(body))
    if extra and "x-amz-decoded-content-length" in extra:
        decoded_length = extra["x-amz-decoded-content-length"]
    outgoing = {
        "x-amz-decoded-content-length": decoded_length,
        "x-amz-trailer": trailer,
        "x-amz-sdk-checksum-algorithm": algorithm,
        **(extra or {}),
    }
    if include_content_encoding:
        outgoing["Content-Encoding"] = "aws-chunked"
    return signing_headers("PUT", path, f"127.0.0.1:{port}", "STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER", outgoing,
                           ACCESS_KEY, SECRET_KEY, "us-east-1")


def streaming_signing(headers):
    authorization = headers["authorization"]
    previous = authorization.split("Signature=", 1)[1]
    date = headers["x-amz-date"]
    scope = date[:8] + "/us-east-1/s3/aws4_request"
    key = ("AWS4" + SECRET_KEY).encode()
    for value in [date[:8], "us-east-1", "s3", "aws4_request"]:
        key = hmac.new(key, value.encode(), hashlib.sha256).digest()
    return key, date, scope, previous


def payload_chunk_signature(key, date, scope, previous, data):
    empty_hash = hashlib.sha256(b"").hexdigest()
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256-PAYLOAD", date, scope, previous,
        empty_hash, hashlib.sha256(data).hexdigest()])
    return hmac.new(key, string_to_sign.encode(), hashlib.sha256).hexdigest()


def trailer_chunk_signature(key, date, scope, previous, trailer_text):
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256-TRAILER", date, scope, previous,
        hashlib.sha256(trailer_text).hexdigest()])
    return hmac.new(key, string_to_sign.encode(), hashlib.sha256).hexdigest()


def signed_aws_chunked_body(body, headers, chunk_size=123):
    key, date, scope, previous = streaming_signing(headers)

    encoded = bytearray()
    for index in range(0, len(body), chunk_size):
        chunk = body[index:index + chunk_size]
        chunk_signature = payload_chunk_signature(key, date, scope, previous, chunk)
        encoded += f"{len(chunk):x};chunk-signature={chunk_signature}\r\n".encode() + chunk + b"\r\n"
        previous = chunk_signature
    final_signature = payload_chunk_signature(key, date, scope, previous, b"")
    encoded += f"0;chunk-signature={final_signature}\r\n\r\n".encode()
    return bytes(encoded)


def signed_aws_chunked_trailer_body(body, headers, trailer_text, chunk_size=123):
    key, date, scope, previous = streaming_signing(headers)
    encoded = bytearray()
    for index in range(0, len(body), chunk_size):
        chunk = body[index:index + chunk_size]
        chunk_signature = payload_chunk_signature(key, date, scope, previous, chunk)
        encoded += f"{len(chunk):x};chunk-signature={chunk_signature}\r\n".encode() + chunk + b"\r\n"
        previous = chunk_signature
    final_signature = payload_chunk_signature(key, date, scope, previous, b"")
    trailer_signature = trailer_chunk_signature(key, date, scope, final_signature, trailer_text)
    encoded += f"0;chunk-signature={final_signature}\r\n".encode()
    encoded += trailer_text
    encoded += b"\r\nx-amz-trailer-signature:" + trailer_signature.encode() + b"\r\n\r\n"
    return bytes(encoded)


def response(connection, close=True):
    reply = http.client.HTTPResponse(connection)
    reply.begin()
    result = reply.status, reply.read()
    if close:
        connection.close()
    return result


def metrics(client):
    text = client.request("GET", "/metrics")[1].decode()
    return {name: int(value) for line in text.splitlines() if line.startswith(("moon_s3_buffered_request_bytes ", "moon_s3_staged_request_bytes "))
            for name, value in [line.split()]}


def eventually(check):
    for attempt in range(200):
        if check():
            return
        time.sleep(0.01)
    raise AssertionError("Timed out waiting for staging state")


def safety(directory):
    settings = dict(root=str(directory / "data"), listen=f"127.0.0.1:{free_port()}",
                    access_key=ACCESS_KEY, secret_key=SECRET_KEY, max_request_bytes=8 * 1024 * 1024,
                    max_buffered_bytes=32768, max_staged_bytes=131072, request_timeout_ms=1000)
    with running(directory, settings) as (server, port, _):
        client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
        client.request("PUT", "/stream-bucket")
        path = "/stream-bucket/key"
        client.request("PUT", path, b"original")
        candidate = b"changed" * 2000
        invalid = [
            {"Content-MD5": base64.b64encode(b"0" * 16).decode()},
            {"x-amz-checksum-crc32": "AAAAAA=="},
            {"x-amz-checksum-crc32": ""},
            {"x-amz-content-sha256": "0" * 64},
            {"x-amz-content-sha256": "STREAMING-UNSIGNED-PAYLOAD-TRAILER"},
        ]
        for index, headers in enumerate(invalid):
            outgoing = digest_headers("PUT", path, port, candidate, headers)
            if "x-amz-content-sha256" in headers:
                outgoing = signing_headers("PUT", path, f"127.0.0.1:{port}", headers["x-amz-content-sha256"], {}, ACCESS_KEY, SECRET_KEY, "us-east-1")
            connection = pending(port, path, len(candidate), candidate, outgoing)
            status = response(connection)[0]
            assert status == (403 if "x-amz-content-sha256" in headers else 400), (headers, status)
            assert client.request("GET", path)[1] == b"original"
        stalled = pending(port, path, 100000, b"x" * 50000)
        eventually(lambda: metrics(client)["moon_s3_staged_request_bytes"] >= 50000)
        assert metrics(client)["moon_s3_buffered_request_bytes"] == 16384
        assert client.request("GET", path)[1] == b"original"
        stalled.close()
        eventually(lambda: metrics(client)["moon_s3_staged_request_bytes"] == 0)
        assert not list((directory / "data").glob(".request-*.tmp"))
        stalled = pending(port, path, 100000, b"x")
        assert stalled.recv(1) == b""
        stalled.close()
        eventually(lambda: metrics(client)["moon_s3_staged_request_bytes"] == 0)
        assert client.request("GET", path)[1] == b"original"
        first = pending(port, path, 120000, b"a" * 100000)
        eventually(lambda: metrics(client)["moon_s3_staged_request_bytes"] == 100000)
        second = pending(port, "/stream-bucket/second", 60000, b"b" * 60000)
        assert response(second)[0] == 503
        first.close()
        eventually(lambda: metrics(client)["moon_s3_staged_request_bytes"] == 0)
        first = pending(port, path, 100, b"a")
        second = pending(port, path, 100, b"b")
        eventually(lambda: metrics(client)["moon_s3_buffered_request_bytes"] == 32768)
        third = pending(port, path, 0, b"")
        assert response(third)[0] == 503
        first.close()
        second.close()
        eventually(lambda: metrics(client)["moon_s3_buffered_request_bytes"] == 0)
        body = b"chunked-upload" * 1000
        headers = digest_headers("PUT", path, port, body)
        chunks = b"".join(f"{len(part):x}\r\n".encode() + part + b"\r\n" for part in [body[:123], body[123:]]) + b"0\r\n\r\n"
        assert response(pending(port, path, len(body), chunks, headers, chunked=True))[0] == 200
        assert client.request("GET", path)[1] == body
        trailer_body = b"checksum trailer payload"
        crc32 = base64.b64encode(zlib.crc32(trailer_body).to_bytes(4, "big")).decode()
        sha256 = base64.b64encode(hashlib.sha256(trailer_body).digest()).decode()

        def trailer_chunks(name, value, present=True):
            tail = b"0\r\n" + (f"{name}: {value}\r\n".encode() if present else b"") + b"\r\n"
            return f"{len(trailer_body):x}\r\n".encode() + trailer_body + b"\r\n" + tail

        trailer_headers = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-trailer": "x-amz-checksum-crc32",
            "x-amz-sdk-checksum-algorithm": "CRC32"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc32", crc32),
                                trailer_headers, chunked=True))[0] == 200
        metadata, body = client.request("GET", path, headers={"x-amz-checksum-mode": "ENABLED"})
        assert body == trailer_body
        assert metadata["x-amz-checksum-crc32"] == crc32
        assert metadata["x-amz-checksum-type"] == "FULL_OBJECT"
        trailer_headers = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-trailer": "x-amz-checksum-sha256",
            "x-amz-sdk-checksum-algorithm": "SHA256"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-sha256", sha256),
                                trailer_headers, chunked=True))[0] == 200
        metadata, body = client.request("GET", path, headers={"x-amz-checksum-mode": "ENABLED"})
        assert body == trailer_body
        assert metadata["x-amz-checksum-sha256"] == sha256
        assert metadata["x-amz-checksum-type"] == "FULL_OBJECT"
        trailer_headers = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-trailer": "x-amz-checksum-crc32",
            "x-amz-sdk-checksum-algorithm": "CRC32"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc32", "AAAAAA=="),
                                trailer_headers, chunked=True))[0] == 400
        assert client.request("GET", path)[1] == trailer_body
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc32", crc32, present=False),
                                trailer_headers, chunked=True))[0] == 400
        assert client.request("GET", path)[1] == trailer_body
        crc32c = crc32c_value(trailer_body)
        crc32c_headers = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-trailer": "x-amz-checksum-crc32c",
            "x-amz-sdk-checksum-algorithm": "CRC32C"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc32c", crc32c),
                                crc32c_headers, chunked=True))[0] == 200
        assert client.request("GET", path)[1] == trailer_body
        crc64 = crc64nvme_value(trailer_body)
        crc64_headers = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-trailer": "x-amz-checksum-crc64nvme",
            "x-amz-sdk-checksum-algorithm": "CRC64NVME"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc64nvme", crc64),
                                crc64_headers, chunked=True))[0] == 200
        metadata, body = client.request("GET", path, headers={"x-amz-checksum-mode": "ENABLED"})
        assert body == trailer_body
        assert metadata["x-amz-checksum-crc64nvme"] == crc64
        assert metadata["x-amz-checksum-type"] == "FULL_OBJECT"
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc64nvme", crc64nvme_value(b"bad")),
                                crc64_headers, chunked=True))[0] == 400
        assert client.request("GET", path)[1] == trailer_body
        malformed = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-trailer": ",x-amz-checksum-crc32",
            "x-amz-sdk-checksum-algorithm": "CRC32"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc32", crc32),
                                malformed, chunked=True))[0] == 400
        duplicate = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-trailer": "x-amz-checksum-crc32,x-amz-checksum-crc32",
            "x-amz-sdk-checksum-algorithm": "CRC32"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc32", crc32),
                                duplicate, chunked=True))[0] == 400
        undeclared = digest_headers("PUT", path, port, trailer_body, {
            "x-amz-sdk-checksum-algorithm": "CRC32"})
        assert response(pending(port, path, len(trailer_body),
                                trailer_chunks("x-amz-checksum-crc32", crc32),
                                undeclared, chunked=True))[0] == 400
        assert client.request("GET", path)[1] == trailer_body
        continued_body = b"continue upload payload"
        continued_headers = digest_headers("PUT", path, port, continued_body)
        assert response(expecting_continue(port, path, continued_body, continued_headers))[0] == 200
        assert client.request("GET", path)[1] == continued_body
        aws_body = b"aws-chunked payload" * 100
        aws_crc32 = base64.b64encode(zlib.crc32(aws_body).to_bytes(4, "big")).decode()
        encoded = aws_chunked_body(aws_body, aws_crc32)
        headers = aws_chunked_headers(path, port, aws_body)
        status, reply = response(pending(port, path, len(encoded), encoded, headers))
        assert status == 200, (status, reply)
        assert client.request("GET", path)[1] == aws_body
        metadata, _ = client.request("HEAD", path)
        assert metadata.get("content-encoding", "") == ""
        bad_encoded = aws_chunked_body(aws_body, "AAAAAA==")
        headers = aws_chunked_headers(path, port, aws_body)
        assert response(pending(port, path, len(bad_encoded), bad_encoded, headers))[0] == 400
        assert client.request("GET", path)[1] == aws_body
        headers = aws_chunked_headers(path, port, aws_body, {"x-amz-decoded-content-length": str(len(aws_body) + 1)})
        connection = pending(port, path, len(encoded), encoded, headers)
        assert response(connection, close=False)[0] == 400
        assert connection.recv(1) == b""
        connection.close()
        assert client.request("GET", path)[1] == aws_body
        missing = signing_headers("PUT", path, f"127.0.0.1:{port}", "STREAMING-UNSIGNED-PAYLOAD-TRAILER", {
            "Content-Encoding": "aws-chunked",
            "x-amz-decoded-content-length": str(len(aws_body)),
        }, ACCESS_KEY, SECRET_KEY, "us-east-1")
        assert response(pending(port, path, len(encoded), encoded, missing))[0] == 501
        assert client.request("GET", path)[1] == aws_body
        signed_body = b"signed aws-chunked payload" * 100
        signed_headers = signed_chunk_headers(path, port, signed_body)
        signed_encoded = signed_aws_chunked_body(signed_body, signed_headers)
        status, reply = response(pending(port, path, len(signed_encoded), signed_encoded, signed_headers))
        assert status == 200, (status, reply)
        assert client.request("GET", path)[1] == signed_body
        metadata, _ = client.request("HEAD", path)
        assert metadata.get("content-encoding", "") == ""
        prefix, rest = signed_encoded.split(b";chunk-signature=", 1)
        signature, rest = rest.split(b"\r\n", 1)
        replacement = b"0" * 64 if signature != b"0" * 64 else b"1" * 64
        bad_signature = prefix + b";chunk-signature=" + replacement + b"\r\n" + rest
        assert response(pending(port, path, len(bad_signature), bad_signature, signed_headers))[0] == 403
        assert client.request("GET", path)[1] == signed_body
        missing_signature = prefix + b"\r\n" + rest
        assert response(pending(port, path, len(missing_signature), missing_signature, signed_headers))[0] == 400
        assert client.request("GET", path)[1] == signed_body
        data_start = signed_encoded.index(b"\r\n") + 2
        tampered = bytearray(signed_encoded)
        tampered[data_start] ^= 1
        assert response(pending(port, path, len(tampered), bytes(tampered), signed_headers))[0] == 403
        assert client.request("GET", path)[1] == signed_body
        prefix, rest = signed_encoded.rsplit(b";chunk-signature=", 1)
        signature, rest = rest.split(b"\r\n", 1)
        replacement = b"0" * 64 if signature != b"0" * 64 else b"1" * 64
        bad_final = prefix + b";chunk-signature=" + replacement + b"\r\n" + rest
        assert response(pending(port, path, len(bad_final), bad_final, signed_headers))[0] == 403
        assert client.request("GET", path)[1] == signed_body
        wrong_length = signed_chunk_headers(path, port, signed_body, {
            "x-amz-decoded-content-length": str(len(signed_body) + 1)})
        wrong_length_data = signed_aws_chunked_body(signed_body, wrong_length)
        assert response(pending(port, path, len(wrong_length_data), wrong_length_data, wrong_length))[0] == 400
        assert client.request("GET", path)[1] == signed_body
        with_trailer = signed_encoded[:-2] + b"x-amz-checksum-crc32: AAAAAA==\r\n\r\n"
        assert response(pending(port, path, len(with_trailer), with_trailer, signed_headers))[0] == 400
        assert client.request("GET", path)[1] == signed_body
        trailer_signed_body = b"signed aws-chunked trailer payload" * 100
        trailer_crc32 = base64.b64encode(zlib.crc32(trailer_signed_body).to_bytes(4, "big")).decode()
        trailer_crc32c = crc32c_value(trailer_signed_body)
        trailer_crc64 = crc64nvme_value(trailer_signed_body)
        trailer_sha256 = base64.b64encode(hashlib.sha256(trailer_signed_body).digest()).decode()
        trailer_headers = signed_trailer_headers(
            path, port, trailer_signed_body, "x-amz-checksum-crc32", "CRC32")
        trailer_text = f"x-amz-checksum-crc32:{trailer_crc32}\n".encode()
        trailer_encoded = signed_aws_chunked_trailer_body(
            trailer_signed_body, trailer_headers, trailer_text)
        status, reply = response(pending(
            port, path, len(trailer_encoded), trailer_encoded, trailer_headers))
        assert status == 200, (status, reply)
        assert client.request("GET", path)[1] == trailer_signed_body
        metadata, _ = client.request("HEAD", path)
        assert metadata.get("content-encoding", "") == ""
        sha_headers = signed_trailer_headers(
            path, port, trailer_signed_body, "x-amz-checksum-sha256", "SHA256")
        sha_text = f"x-amz-checksum-sha256:{trailer_sha256}\n".encode()
        sha_encoded = signed_aws_chunked_trailer_body(trailer_signed_body, sha_headers, sha_text)
        assert response(pending(port, path, len(sha_encoded), sha_encoded, sha_headers))[0] == 200
        assert client.request("GET", path)[1] == trailer_signed_body
        crc32c_headers = signed_trailer_headers(
            path, port, trailer_signed_body, "x-amz-checksum-crc32c", "CRC32C")
        crc32c_text = f"x-amz-checksum-crc32c:{trailer_crc32c}\n".encode()
        crc32c_encoded = signed_aws_chunked_trailer_body(
            trailer_signed_body, crc32c_headers, crc32c_text)
        assert response(pending(
            port, path, len(crc32c_encoded), crc32c_encoded, crc32c_headers))[0] == 200
        metadata, body = client.request("GET", path, headers={"x-amz-checksum-mode": "ENABLED"})
        assert body == trailer_signed_body
        assert metadata["x-amz-checksum-crc32c"] == trailer_crc32c
        assert metadata["x-amz-checksum-type"] == "FULL_OBJECT"
        crc64_signed_headers = signed_trailer_headers(
            path, port, trailer_signed_body, "x-amz-checksum-crc64nvme", "CRC64NVME")
        crc64_signed_text = f"x-amz-checksum-crc64nvme:{trailer_crc64}\n".encode()
        crc64_signed_encoded = signed_aws_chunked_trailer_body(
            trailer_signed_body, crc64_signed_headers, crc64_signed_text)
        assert response(pending(
            port, path, len(crc64_signed_encoded), crc64_signed_encoded,
            crc64_signed_headers))[0] == 200
        metadata, body = client.request(
            "GET", path, headers={"x-amz-checksum-mode": "ENABLED"})
        assert body == trailer_signed_body
        assert metadata["x-amz-checksum-crc64nvme"] == trailer_crc64
        assert metadata["x-amz-checksum-type"] == "FULL_OBJECT"
        bad_crc64_signed_text = b"x-amz-checksum-crc64nvme:AAAAAAAAAAA=\n"
        bad_crc64_signed = signed_aws_chunked_trailer_body(
            trailer_signed_body, crc64_signed_headers, bad_crc64_signed_text)
        assert response(pending(
            port, path, len(bad_crc64_signed), bad_crc64_signed,
            crc64_signed_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        bad_checksum_text = b"x-amz-checksum-crc32:AAAAAA==\n"
        bad_checksum = signed_aws_chunked_trailer_body(
            trailer_signed_body, trailer_headers, bad_checksum_text)
        assert response(pending(
            port, path, len(bad_checksum), bad_checksum, trailer_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        prefix, signature = trailer_encoded.rsplit(b"x-amz-trailer-signature:", 1)
        replacement = b"0" * 64 if signature[:64] != b"0" * 64 else b"1" * 64
        bad_trailer_signature = prefix + b"x-amz-trailer-signature:" + replacement + b"\r\n\r\n"
        assert response(pending(
            port, path, len(bad_trailer_signature), bad_trailer_signature, trailer_headers))[0] == 403
        assert client.request("GET", path)[1] == trailer_signed_body
        missing_trailer_signature = prefix + b"\r\n"
        assert response(pending(
            port, path, len(missing_trailer_signature), missing_trailer_signature, trailer_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        undeclared_text = f"x-amz-checksum-sha256:{trailer_sha256}\n".encode()
        undeclared = signed_aws_chunked_trailer_body(
            trailer_signed_body, trailer_headers, undeclared_text)
        assert response(pending(port, path, len(undeclared), undeclared, trailer_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        wrong_trailer_length = signed_trailer_headers(
            path, port, trailer_signed_body, "x-amz-checksum-crc32", "CRC32", {
                "x-amz-decoded-content-length": str(len(trailer_signed_body) + 1)})
        wrong_trailer_data = signed_aws_chunked_trailer_body(
            trailer_signed_body, wrong_trailer_length, trailer_text)
        assert response(pending(
            port, path, len(wrong_trailer_data), wrong_trailer_data, wrong_trailer_length))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        multi_name = "x-amz-checksum-crc32,x-amz-checksum-sha256"
        multi_headers = signed_trailer_headers(
            path, port, trailer_signed_body, multi_name, "CRC32")
        multi_text = (f"x-amz-checksum-crc32:{trailer_crc32}\n"
                      f"x-amz-checksum-sha256:{trailer_sha256}\n").encode()
        multi_encoded = signed_aws_chunked_trailer_body(
            trailer_signed_body, multi_headers, multi_text)
        assert response(pending(
            port, path, len(multi_encoded), multi_encoded, multi_headers))[0] == 200
        assert client.request("GET", path)[1] == trailer_signed_body
        missing_declared_headers = signed_trailer_headers(
            path, port, trailer_signed_body, multi_name, "CRC32")
        missing_declared = signed_aws_chunked_trailer_body(
            trailer_signed_body, missing_declared_headers, trailer_text)
        assert response(pending(
            port, path, len(missing_declared), missing_declared, missing_declared_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        duplicate_text = trailer_text + trailer_text
        duplicate = signed_aws_chunked_trailer_body(
            trailer_signed_body, trailer_headers, duplicate_text)
        assert response(pending(
            port, path, len(duplicate), duplicate, trailer_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        plain_headers = signed_trailer_headers(
            path, port, trailer_signed_body, "x-amz-checksum-crc32", "CRC32",
            include_content_encoding=False)
        plain_encoded = signed_aws_chunked_trailer_body(
            trailer_signed_body, plain_headers, trailer_text)
        assert response(pending(
            port, path, len(plain_encoded), plain_encoded, plain_headers))[0] == 200
        assert client.request("GET", path)[1] == trailer_signed_body
        upper_signature = trailer_encoded.replace(
            b"x-amz-trailer-signature:", b"X-Amz-Trailer-Signature:", 1)
        assert response(pending(
            port, path, len(upper_signature), upper_signature, trailer_headers))[0] == 200
        assert client.request("GET", path)[1] == trailer_signed_body
        extra_byte = trailer_encoded + b"x"
        assert response(pending(
            port, path, len(extra_byte), extra_byte, trailer_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        missing_end = trailer_encoded[:-2]
        assert response(pending(
            port, path, len(missing_end), missing_end, trailer_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        oversized_text = b"x-amz-checksum-crc32:" + b"A" * 9000 + b"\n"
        oversized = signed_aws_chunked_trailer_body(
            trailer_signed_body, trailer_headers, oversized_text)
        assert response(pending(
            port, path, len(oversized), oversized, trailer_headers))[0] == 400
        assert client.request("GET", path)[1] == trailer_signed_body
        zero_start = trailer_encoded.index(b"0;chunk-signature=")
        zero_signature = trailer_encoded[zero_start + len(b"0;chunk-signature="):zero_start + len(b"0;chunk-signature=") + 64]
        zero_replacement = b"0" * 64 if zero_signature != b"0" * 64 else b"1" * 64
        bad_zero = trailer_encoded[:zero_start + len(b"0;chunk-signature=")] + zero_replacement + trailer_encoded[zero_start + len(b"0;chunk-signature=") + 64:]
        assert response(pending(
            port, path, len(bad_zero), bad_zero, trailer_headers))[0] == 403
        assert client.request("GET", path)[1] == trailer_signed_body
        body = trailer_signed_body
        client.request("PUT", "/stream-bucket?versioning", b"<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>")
        _, upload = client.xml("POST", "/stream-bucket/part?uploads")
        upload_id = upload.findtext("{*}UploadId")
        target = object_path("stream-bucket", "part", [("uploadId", upload_id), ("partNumber", "1")])
        client.request("PUT", target, b"old-part")
        bad_headers = digest_headers("PUT", target, port, body, {"Content-MD5": "AAAA"})
        assert response(pending(port, target, len(body), body, bad_headers))[0] == 400
        _, parts = client.xml("GET", object_path("stream-bucket", "part", [("uploadId", upload_id)]))
        assert parts.findtext("{*}Part/{*}ETag") == '"' + hashlib.md5(b"old-part").hexdigest() + '"'
        headers = digest_headers("PUT", path, port, body, {"If-None-Match": "*"})
        assert response(pending(port, path, len(body), body, headers))[0] == 412
        stalled = pending(port, path, 100000, b"x" * 10000)
        eventually(lambda: bool(list((directory / "data").glob(".request-*.tmp"))))
        server.kill()
        server.wait()
        stalled.close()
    assert list((directory / "data").glob(".request-*.tmp"))
    with running(directory, settings) as (_, port, _):
        client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY)
        assert not list((directory / "data").glob(".request-*.tmp"))
        assert client.request("GET", path)[1] == body
    print("Streaming safety passed: checksums, disconnect/timeout cleanup, quotas, chunked transfer, part preservation, conditions and crash recovery.")


def memory(directory):
    size = 128 * 1024 * 1024
    settings = dict(root=str(directory / "large-data"), listen=f"127.0.0.1:{free_port()}",
                    access_key=ACCESS_KEY, secret_key=SECRET_KEY, max_request_bytes=size,
                    max_buffered_bytes=32768, request_timeout_ms=120000)
    source = directory / "large.bin"
    block = bytes(range(256)) * 4096
    digest = hashlib.sha256()
    md5 = hashlib.md5()
    crc32 = 0
    with source.open("wb") as stream:
        for index in range(size // len(block)):
            stream.write(block)
            digest.update(block)
            md5.update(block)
            crc32 = zlib.crc32(block, crc32)
    with running(directory, settings) as (server, port, _):
        client = S3Client(f"http://127.0.0.1:{port}", ACCESS_KEY, SECRET_KEY, timeout=120)
        client.request("PUT", "/stream-bucket")
        def rss():
            entries = pathlib.Path(f"/proc/{server.pid}/status").read_text().splitlines()
            return int(next(line.split()[1] for line in entries if line.startswith("VmRSS:"))) * 1024
        baseline, peak, peak_buffer, peak_staged = rss(), rss(), 0, 0
        def upload():
            with source.open("rb") as stream:
                return client.request("PUT", "/stream-bucket/large", stream, {
                    "Content-MD5": base64.b64encode(md5.digest()).decode(),
                    "x-amz-checksum-crc32": base64.b64encode(crc32.to_bytes(4, "big")).decode()})
        started = time.monotonic()
        with concurrent.futures.ThreadPoolExecutor() as pool:
            task = pool.submit(upload)
            while not task.done():
                peak = max(peak, rss())
                gauges = metrics(client)
                peak_buffer = max(peak_buffer, gauges["moon_s3_buffered_request_bytes"])
                peak_staged = max(peak_staged, gauges["moon_s3_staged_request_bytes"])
                time.sleep(0.01)
            metadata, _ = task.result()
        elapsed = time.monotonic() - started
        assert metadata["etag"] == '"' + md5.hexdigest() + '"'
        assert peak_buffer <= 32768 and peak_staged > 1024 * 1024
        assert peak - baseline < 32 * 1024 * 1024, (baseline, peak)
        with (directory / "download.bin").open("wb") as stream:
            client.request("GET", "/stream-bucket/large", output=stream)
        downloaded_hash = hashlib.sha256()
        with (directory / "download.bin").open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                downloaded_hash.update(chunk)
        downloaded = downloaded_hash.hexdigest()
        assert downloaded == digest.hexdigest()
        assert metrics(client)["moon_s3_staged_request_bytes"] == 0
        def concurrent_upload(number):
            with source.open("rb") as stream:
                return client.request("PUT", f"/stream-bucket/concurrent-{number}", stream)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            tasks = [pool.submit(concurrent_upload, number) for number in range(2)]
            while not all(task.done() for task in tasks):
                gauges = metrics(client)
                assert gauges["moon_s3_buffered_request_bytes"] <= 32768
                time.sleep(0.01)
            for task in tasks:
                assert task.result()[0]["etag"] == '"' + md5.hexdigest() + '"'
    return dict(bytes=size, seconds=round(elapsed, 3), baseline_rss_bytes=baseline, peak_rss_bytes=peak,
                peak_buffered_bytes=peak_buffer, peak_staged_bytes=peak_staged, concurrent_uploads=2, sha256=downloaded)


def main():
    parser = argparse.ArgumentParser(description="Verify streaming upload safety and Linux server memory on a 128 MiB round trip.")
    parser.add_argument("--report", type=pathlib.Path)
    args = parser.parse_args()
    subprocess.run(["moon", "build", "cmd/main", "--target", "native"], cwd=PROJECT, check=True)
    with tempfile.TemporaryDirectory(prefix="moon-s3-streaming-") as temporary:
        directory = pathlib.Path(temporary)
        safety(directory)
        result = memory(directory)
    print(json.dumps(result), flush=True)
    if args.report:
        args.report.write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
