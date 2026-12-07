# Object and bucket tags

Objects support `GET`, `PUT` and `DELETE /bucket/key?tagging`, optionally with
`versionId`. Requests require the same bucket read/write permission as object
operations. Public-read bucket policies do not grant anonymous tag access.
With no credentials configured, the existing anonymous development mode applies.

## Usage

```python
s3.put_object_tagging(
    Bucket="demo", Key="hello.txt",
    Tagging={"TagSet": [{"Key": "project", "Value": "moon-s3"}]},
)
print(s3.get_object_tagging(Bucket="demo", Key="hello.txt")["TagSet"])
s3.delete_object_tagging(Bucket="demo", Key="hello.txt")
```

Configure `s3` using the [pinned SDK settings](compatibility.md). PUT replaces
the entire tag set; an empty set or DELETE clears it. Tag changes retain the
payload, ETag, Last-Modified and version identity, and do not create a data
version. Metadata and tags are separate. Tags do not count toward payload quotas.
GET/HEAD object responses include `x-amz-tagging-count` when the set is nonempty.

PUT object and multipart initiation accept `x-amz-tagging` as a URL-encoded
query string, for example `project=moon-s3&owner=team+one`. Literal plus signs
must be `%2B`; `+` decodes to a space. All tagging headers must be signed when
authentication is enabled. Omitted tags on a new PUT clear the new object's
tags; historical versions retain their own sets. Multipart tags are fixed at
initiation and survive restart until completion. UploadPart/UploadPartCopy
do not accept tagging headers.

CopyObject defaults to `x-amz-tagging-directive: COPY`, independently of the
metadata directive. `REPLACE` uses `x-amz-tagging`, or clears tags when the
header is omitted. Source version selection applies to both data and tags.
Copying onto the same current key requires REPLACE metadata or tags.

## Limits

- At most ten unique, case-sensitive keys; keys are nonempty and at most
  128 UTF-16 code units, values at most 256 (empty values are allowed).
- Keys beginning with `aws:` in any case are rejected. Unicode XML text is
  accepted except controls, DEL, U+FFFE and U+FFFF. This is the server's explicit
  tag-text profile; it is not a claim to implement all AWS Unicode categories.
- Tagging XML is limited to 64 KiB and supports `Tagging/TagSet/Tag/Key/Value`,
  the default S3 namespace, optional XML declaration and text entities.
  DTDs, prefixed namespaces, extra elements/attributes and duplicate keys are
  rejected. Empty `TagSet` and `Value` elements may be self-closing.
- Invalid upload tag headers return `400 InvalidTag`; invalid XML/tag sets
  return `400 MalformedXML`. Missing objects/versions and delete markers use
  the corresponding S3 error. Conflicting queries, copy headers and conditional
  tagging updates are rejected. Tag-based policies, lifecycle rules and
  tag-change webhooks are not implemented.

## Bucket tags

`GET`, `PUT` and `DELETE /bucket?tagging` manage a bucket tag set with the same
ten-pair limit and XML profile. An absent set returns `404 NoSuchTagSet`; DELETE
is idempotent. Bucket tags are stored in `<bucket>/.bucket-tags`, are included
in offline checks and backups, and do not affect object tags or payload quotas.
Bucket tagging requires owner access and is not granted by an object
public-read policy.

## Persistence and recovery

Tags are stored in object metadata, historical records and multipart manifests.
Existing records without tags read as empty. Tag updates use a synced journal
and atomic metadata replacements under the mutation lock. Recovery replays the
selected version update and current metadata cache after interruption. As with
object writes, an error can occur after a journal is durable; inspect the tag
set before retrying. The payload is never rewritten by a tagging update.

Use matching server and admin tools: older versions reject the optional `tags`
record field. Offline check, backup and restore validate and preserve tags.
Take a verified backup before upgrading. Do not downgrade tools against tagged
storage. No checksum or inventory format changes are required.

Run `python3 scripts/tags_regression.py` or add `--sdk` with the pinned SDK.
The fixture uses a few objects with payloads under ten bytes, including failed
metadata publication, journal replay, suspended versions and verified restore.
