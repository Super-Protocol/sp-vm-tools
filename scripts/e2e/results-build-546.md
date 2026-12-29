# Stage 8 hardware follow-up, 2026-12-29

[Build 545](https://github.com/Super-Protocol/sp-vm/actions/runs/52518176087)
succeeded in build-only mode. The hardware tests used the published
[build-546-debug](https://github.com/Super-Protocol/sp-vm/releases/tag/build-546-debug)
from [6bc5d359](https://github.com/Super-Protocol/sp-vm/actions/runs/52529190922).
The coordinator checked the release digests and the 23-service catalog.
The guest plugin started Authority v5.3.3-amd-air-gapped.6.

## Test boundaries

* Each round used two AMD SEV-SNP and two Intel TDX guests with fresh
  writable state. One guest of each type used online collateral, the other
  used site PCCS and offline Cached KDS. The isolated test networks exposed
  selected destinations through the coordinator. Site guests had no direct
  route to vendor services.
* The service catalog, container image and measurement inputs were staged
  separately. A first SNP join exposed a missing measurement cache inside
  the Authority container. The automatic sync retry succeeded after copying
  the verified asset and OVMF inputs. Recreating the container requires
  staging these inputs again. This test does not demonstrate unattended
  air-gapped distribution of release files.
* Debug guest identities were untrusted. Intel verification returned
  **OutOfDate** for the measured TCB. Successful integrity, binding and
  revocation checks do not imply acceptance under a production TCB policy.

## Enrollment and evidence

The [sanitized results](results-build-546.json) separate the two boot
clusters from the additional direct enrollment matrix. The latter used
the actual sync CLI with separate output paths and debug server identity
checks disabled. It temporarily switched the same-platform peer profile
for matching-profile cases. All 16 combinations of Authority CPU, client
CPU and collateral profiles passed enrollment and reconnection. These
are not 16 separate cold boots.

For each boot cluster the checks covered the three automatic worker joins,
certificate chains under the seed root, a shared swarm key and replication
of two independent probe writes to all four members. Native report
generation and independent WASM verification ran in both directions.
Checks covered nonce binding, revocation, tampered evidence, measurement
length and rejection of swapped site CAs. Site traffic logs were checked
separately from profile switching.

## Collateral and Chromium

* Offline Cached KDS served the imported Genoa chain, CRL and VCEK. Two
  submissions for the same report produced one pending request. The
  preloaded site PCCS ran in its own loopback-only network namespace.
* A disposable Chromium profile loaded the extension and visited a real
  loopback HTTPS fixture serving guest-signed deployment evidence. The
  VM keys stayed inside the guests. Both seed roots matched the expected
  certificates. Both CPU types passed report binding and revocation checks
  with debug trust false. Changing settings invalidated cached results.
* Pending AMD collateral produced a request ID and retry delay. A closed
  port and an untrusted HTTPS certificate both produced a network error.
  Browser TLS uses the disposable profile's trust store. This fixture did
  not exercise a deployed customer application.

## Recovery

A site guest rejected unreachable KDS and PCCS endpoints with empty
verification caches. After each seed Authority restart,
the opposite-platform site worker obtained a new certificate from sync.
The worker retained the swarm key and saw all four database members.
The two rounds used fresh guest disks. Persistence of a debug VM identity
across a full power cycle was not tested.

## Host safety

After teardown the original three SNP and six TDX guests retained their
process IDs and start times. Host boot IDs were unchanged. The run-specific
units and remote directories were gone on both hosts.
