# Stage 8 attestation checks, 2026-12-29

See the [build 546 hardware follow-up](results-build-546.md) for subsequent
boot, enrollment, recovery and browser tests.

**Partial hardware coverage.** The two shared hosts were inspected only.
Before and after the checks, three SNP and six TDX guests retained the same
host boot IDs, process IDs and start times. No host configuration, network,
VM or service was changed. The results below are from tests on the
coordinator using previously captured signed evidence, not fresh hardware
reports. Stage 7 enrollment results are not counted here.

## Verified

* [Debug build 52518176087](https://github.com/Super-Protocol/sp-vm/actions/runs/52518176087) passed the image and manifest output checks for sp-vm 6627712. No release or VM image was published. All 26 rootfs suites passed, including a loopback test rerun outside the socket-restricted sandbox.

* Intel PCCS ran with a preloaded SQLite database in a network namespace
  with only loopback. WASM validated the TDX fixture, integrity and revocation.
  Untrusted TLS and cold-cache outage failed. The verified cache worked during
  downtime. A new cache worked after recovery. TCB status was **OutOfDate**.
* SNP Cached KDS 0.1.0 fetched collateral online. Two requests for the same
  signed report without embedded certificates shared a pending request.
  Importing the AMD chain, CRL and VCEK enabled fresh-cache verification.
  Direct AMD KDS HTTPS used the default public trust store.
* A separate Docker run with networking disabled repeated offline import,
  rejected absent, damaged and expired CRLs, and isolated a changed TCB
  request. Four parallel verifications passed after import, restart with
  a renewed leaf and rotation to a different CA. The old CA failed. The
  database persisted across container replacements. Only the verifier's
  clock was advanced for expiry. No physical TCB or host clock was changed.
* KDS transport tests covered a 16-request burst, bounded retries, one-second
  Retry-After, deadlines and recovery. The server integration suite passed
  16 tests including the tee-pki engine with and without embedded certificates.
* Two groups of tee-pki tests passed (64 and 88), covering Authority, sync,
  discovery, TLS and validator policy. Seven extension suites passed 84 tests.
  Four WASM cache, trust and policy tests passed.
* The provider recovery test reproduced a dropped dependency with temporary
  systemd user services. A successful provider retry requeued collateral.
  The shortened test uses the recovery command from the shipped unit.
* Five coordinator tests checked profile coverage, join configuration, run
  ownership and rejection of attempted site-to-vendor access.

## Reproduction and outstanding work

See the stage 8 instructions in README.md. For the server integration suite,
run `PKI_PREFIX="$TEE_PKI" node_modules/.bin/vitest run tests/integration/service.test.ts`
in snp-cached-kds. Run `bash src/rootfs/tests/manual_provider_recovery_user.sh`
in sp-vm with a running user systemd instance. No signing or release publishing
is required for these checks.

The normal CI build-only workflow does not return the VM image. Offline
hardware tests still require an approved private transfer of a debug bundle,
the stock service catalog and the pinned Authority image. Pending checks are
the stock bootstrap and automatic joins, all 16 hardware profile combinations,
guest restarts, actual service recovery and the live Chromium HTTPS flow.
The previous guest bootstrap helper and secondary DB tests are not substitutes.
No new release mirror, measurement algorithm or image trust policy is included.
