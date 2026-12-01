# P0 acceptance: 2026-12-01

Source `584cea4edc7939ff523e217fb943e2fe86e9b7d2` completes the three P0
work areas: core client compatibility, content integrity and indexed inventory.
Compiler: `moonc v1.0.0-rc1+3c0520448`.

| Gate | Result | Evidence |
| --- | --- | --- |
| Native CI | Passed | [Run](https://github.com/zzSmall6/moon-s3-server/actions/runs/46609834067): 42 unit tests, 24 local suites, release extraction validation |
| External compatibility | Passed | [Run](https://github.com/zzSmall6/moon-s3-server/actions/runs/46609888096): AWS CLI, TLS mc, 50 Ceph cases, proxy tests and eight SDK suites |
| Release bundle | Passed | [Run](https://github.com/zzSmall6/moon-s3-server/actions/runs/46609888177): native binary, CLI, Docker smoke and deployment recovery |
| Local deployment recovery | Passed | [Report](acceptance/deployment-584cea4.json): downloaded CI bundle, all 11 steps, equal source/restored inventories and no cleanup errors |

The downloaded archive SHA-256 is
`95560762c9247bb6cfcde90104a954fac103a281b4011bf432928481fe0fa2fd`.
Pinned client identities and outcomes are in the
[compatibility report](acceptance/compatibility-584cea4.json);
the [SDK log](acceptance/sdk-584cea4.log) includes part-copy interoperability.

## Delivered behavior

- UploadPartCopy supports full/ranged/versioned sources, signed copy headers,
  source conditions, scoped permissions, destination quotas and disk reserve.
  Rejected replacements preserve existing parts. ListObjects V1 includes marker
  pagination, owner and URL encoding; CopyObject distinguishes missing versions.
- New object/version metadata records content SHA-256, including multipart
  results. Offline checks, backups and restores validate it; `admin.py scrub`
  reports corrupt paths. Timer examples limit CPU/memory/I/O and require an
  offline maintenance window.
- SQLite indexes current keys and maintains bucket quota totals. Listing pages
  read at most 128 keys per query and emit at most 1000 entries. Cursor pagination
  avoids offset shifts after earlier-key mutations. Failed index updates refuse
  stale results and rebuild; startup discards/rebuilds the derived database.

## Resources and boundaries

The local 128 MiB streaming test observed peak server RSS of 8,327,168 bytes
and a 16,384-byte upload buffer; two concurrent uploads also passed. This is
a fixture observation, not an arbitrary-workload memory guarantee. SQLite uses
a 1 MiB page cache. New targeted fixtures use fewer than 200 mostly empty keys.

Startup still enumerates authoritative storage; writes may inspect the affected
key's version history or upload's parts. Version listing and upload listing keep
their directory-based implementations. Legacy multipart objects without a stored
checksum remain explicitly unverified. See [storage details](storage-index.md).

These additions are committed source, newer than the published Mooncakes
`0.1.3` package. Use the source revision or matching workflow bundle above to
review this P0 delivery; a new registry release is a separate publication step.
