# Hardware attestation lab

Run on two authorised Linux test hosts. Each host needs QEMU with KVM and
the corresponding confidential guest support, systemd, iproute2, dnsmasq,
Python 3, zstd, ext4 tools, NOPASSWD for the transient units and network
namespace operations, and a working TDX QGS or SNP platform. The SNP CPU
model and physical address width here target Genoa. Check CPU reservations,
NUMA, Nova placement and available confidential slots before each run.
The lab creates no libvirt domains, physical NIC attachments or host routes.
It uses one private network namespace per host, a bridge, two TAPs and an
SSH-carried Ethernet link restricted to the four test IPv4 addresses.
The host's other network interfaces are never joined to the bridge.

## Coordinator

Set E2E_RUN to a new mode-0700 directory without spaces. Use a private
SSH config named ssh with the aliases snp and tdx, pinned host keys and
agent forwarding disabled. Generate a separate disposable key pair named
guest and guest.pub for the debug guests. Do not copy host private keys.
Provide a verified debug bundle.tar containing vm.json, the compressed
image, vmlinuz, rootfs_hash.txt and OVMF files. Keep this bundle private.
Run from the coordinator with Python 3 and PyYAML.

1. Run `e2e-attestation preflight` and review the captured baseline.
2. Run `e2e-attestation prepare` and `e2e-attestation upload`. Each command
   also accepts a single host alias. Keep the same run directory throughout.
3. Start the isolated PCCS and Cached KDS on loopback. Write their local
   ports to pccs.port and kds.port. Run `python3 connect.py` in the
   foreground. The two site endpoints are available to both profiles.
   Guest 1 gets vendor access automatically. To grant it manually, create an empty
   online-10.77.0.N file in the corresponding host run directory. Delete the
   marker before testing disconnected operation. No general DNS forwarding.
4. Optionally supply snp1.yaml, snp2.yaml, tdx1.yaml or tdx2.yaml as provider
   configs. The default is an independent debug bootstrap. Start guests
   individually with `e2e-attestation start snp 1`, then snp 2, tdx 1 and
   tdx 2. Check `e2e-attestation status` and guest readiness after each.
   Addresses end in 11, 12, 21 and 22 respectively. The transient units
   expire after three hours, even if the coordinator goes away.
5. Use `e2e-attestation guest snp 1 'systemctl is-active tdx-collateral'`
   to run a command on a test guest. Only data transferred into the isolated
   guest is available there. Never replay a real provider configuration.
6. Stop connect.py before running `e2e-attestation cleanup`. This stops only
   tracked units with matching systemd invocation IDs, deletes their run
   directory and checks the original QEMU processes by boot ID, PID and
   start time. Remove the local disposable services, keys and evidence.

The debug network can skip trust checks. An enrollment alone does not
demonstrate successful CPU verification. Report the two outcomes separately.

## Run the four-guest suite

Use the feature branches of tee-pki and swarm-cloud. On the coordinator, set
`SWARM_CLOUD` to the absolute checkout path and `KDS_CONFIG` to the stock
snp-cached-kds config/config.example.yaml. Run commands below from this
scripts/e2e directory with E2E_RUN exported. Use only a fresh private run
directory and trusted debug artifacts. Allow about two minutes for boot
when the guest waits for a differently named NIC.

* After preflight run `./kds-lab start`. This creates disposable loopback
  Docker instances for online import, offline validation and pending tests.
  Supply a separate loopback Intel PCCS with a test certificate for pccs.test
  and 127.0.0.1. Save its PEM in pccs.pem and port number in pccs.port.
  Populate that PCCS for the target TDX platform. Offline here describes
  guest access. The coordinator can still contact upstream services.
* Copy vm.json and OVMF_AMD.fd from the same verified bundle to the run
  directory. Export the image named in authority.sh via docker save and gzip
  to authority.tar.gz there. Start connect.py and the four guests as above.
  The driver automatically opens the three vendor forwards for guest 1 on
  each host. Guest 2 uses the two site CAs and no vendor forwards. Do not
  override the default provider configs for the matrix.
* Run `./provision NAME` for snp1, snp2, tdx1 and tdx2 after swarm-db starts.
  This sets DNS inside each debug guest, preloads measurement inputs, creates
  native evidence and starts a guest-local Authority with the shipped plugin.
  Each guest is independently bootstrapped. Enrollment uses pki-sync-client
  in debug mode with the seed CA and checks the received key and chain.
* Copy kds.mjs and negative.mjs into the run directory with node_modules
  pointing to the built tee-pki dependencies. From that directory run
  `node kds.mjs` once against a fresh database. It checks pending request
  deduplication and imports the chain, CRL and VCEK through the admin API.
  Use `node kds.mjs verify` for later checks. Supply fixture.json with
  evidenceBase64 for a different SNP chip including its VCEK, then run
  `node negative.mjs`. Its clock override is local to the test process.
* Run `python3 cpu.py`, `./e2e-attestation test`, `python3 mixed.py`,
  then `python3 summarize.py`. The latter checks all 16 combinations of
  Authority CPU, client CPU and both collateral profiles. The matrix
  temporarily switches one peer for same-platform same-profile cases.
  Mixed tests start separate guest Swarm DB instances on ports 17946,
  18001, 13306 and 18080. A temporary guest-only INPUT rule permits
  memberlist TCP/UDP on 17946. Two writers must replicate to all four
  databases for each seed. The test leaves the boot databases separate.
* For extension tests run browser.cjs from the run directory with
  playwright-core available, CHROME and EXTENSION set to the absolute
  Chromium and unpacked extension paths. Use a disposable HOME with the
  lab TLS certificates in its NSS trust store. Pass snp1 and tdx1 as
  arguments. Phase 1 is seeded with actual guest roots and the service
  worker runs Phase 2. Repeat with KDS_PORT_FILE=pending.port and
  EXPECT_ERROR=pending for the pending response. Use an unused loopback
  port file and EXPECT_ERROR=unreachable for the network error.
* Stop connect.py, run `./e2e-attestation cleanup` and `./kds-lab stop`,
  then stop the dedicated PCCS. Keep only sanitized results. Raw artifacts
  include keys, chip identifiers, serial output and test secrets.

A full guest power cycle uses `resume HOST N` after the tracked guest has
exited. The debug initramfs reformats writable state. Expect a new guest
SSH host key and new local PCCS CA. Remove only that guest's old entry in
the private known file after confirming the old unit exited, then repeat
provisioning. A service-only restart should preserve the CA.

For a cold-cache outage check after the matrix, run the following in a
site guest containing both reports. Port 29998 must have no listener.

```sh
cd /tmp/e7
node evidence.mjs outage snp site snp2
node evidence.mjs outage tdx site tdx2
```

## Stage 8 — isolated collateral checks without a VM

Run from this directory. Use a built tee-pki checkout, the test fixtures from
sp-nodejs-addons and the example configuration from snp-cached-kds. All
paths must be absolute. Never use live service directories or credentials.

```bash
export PKI_MODULES="$TEE_PKI/node_modules"
export KDS_CONFIG="$CACHED_KDS/config/config.example.yaml"
export SNP_FIXTURE="$ADDONS/attestation-wasm/test/sev-snp-evidence-fixture.json"
export GENOA_CRL="$CACHED_KDS/tests/fixtures/Genoa.crl"
export TDX_FIXTURE="$ADDONS/tee-addon/src/tee-native-module/__mocks__/tdx-quote-fixture.json"
./offline-kds
PCCS_DIR=/absolute/path/to/prepared-test-pccs ./offline-pccs
python3 -m unittest test_cluster
```

Use a current signed Genoa CRL when the fixture expires. The KDS test uses
Docker with no external interfaces, a disposable persistent store, ephemeral
CAs and fresh verifier caches. It imports the chain, CRL and VCEK, tests a
different TCB request and restarts the server twice with renewed certificates.
Expiration changes only the test process clock. The PCCS test needs a trusted
standalone Intel PCCS installation with its node_modules, SQLite cache warmed
for the fixture and HTTPS on 127.0.0.1 port 18081. It runs a private copy
inside a new Linux network namespace. The coordinator needs passwordless
sudo for unshare, ip and setpriv. Node runs as the invoking non-root user.
Both tests require actual signed collateral. Refresh fixtures when required.

## Stage 8 — stock bootstrap

Use a fresh run directory and fresh guest disks for each round. The stock
path depends on a working service catalog containing the Authority plugin,
the pinned Authority container and ordinary cluster provisioning. Make these
available to the guests before the bootstrap check. The stage 7 relay forwards
only collateral traffic. It does not supply these deployment prerequisites.
Use the normal provider YAML for the lab deployment with the run's networkID,
node_name, addresses, attestation endpoints and CAs. If supplied, per-node
YAML replaces the defaults before the worker join fields are merged.
Keep the seed in bootstrap mode. Do not use provision, authority.sh, mixed.py
or the manual enrollment matrix for a stock check.

1. After preflight run `python3 cluster.py prepare snp1`. Prepare hosts, upload
   and connect as above. Start only snp1, and wait for the real Authority.
2. Run `python3 cluster.py join-configs snp1`. This retrieves the public root
   over the isolated guest SSH channel, checks its self-signature and creates
   worker settings. Start the remaining guests with the usual start command.
3. Put vm.json, OVMF_AMD.fd, kds.pem and pccs.pem in E2E_RUN. After enrollment,
   run `python3 cluster.py check snp1`. The command checks boot units, key
   equality, worker certificate chains and replication via two random,
   non-secret probe rows on the disposable boot DB. It independently checks
   native evidence in both directions with WASM, then rejects vendor access
   attempts by site guests. Do not point it at a persistent cluster.
4. Save the sanitized *-stock.json results and perform normal cleanup after
   every round. Use each of snp1, snp2, tdx1 and tdx2 as seed once with
   default profiles and once with `--same` on prepare. The second round
   assigns the seed profile to its same-platform peer. The eight rounds
   cover 16 distinct combinations. A generated layout is not a test result.

For real browser checks set LIVE_HTTPS=1. Expose each guest's HTTPS site
and signed /.well-known/swarm-evidence bundle through a trusted loopback
endpoint on port 443 under NAME.test and provide NAME.pem with the expected
Authority root. The test removes prior extension results, navigates over
HTTPS without Playwright route interception, requires a valid Phase 1 result
and compares its root to NAME.pem before accepting the Phase 2 result.
The launch measurement files are still preloaded. Browser trust belongs
in a disposable profile only.

### Reproducing stock deployment with preloaded inputs

The following helper commands assume you are in scripts/e2e and E2E_RUN
points to a private run directory. Keep the four-guest network and the
coordinator services isolated. Use the same on-disk bundle for all guests.
No private key from any VM is needed by the coordinator.

1. Produce catalog.tar with
   `python3 make-catalog.py /path/to/services-amd-air-gapped.zip SHA256`.
   Use the expected digest from the trusted build. Provide authority.tar.gz
   with the pinned Docker image, vm.json, OVMF_AMD.fd and both site PEMs.
   Leave tags.services empty when supplying the catalog this way.
2. Run `./stage-stock NAME` immediately after each guest start. It waits
   for SSH and installs the catalog, DNS, measurement inputs and local
   Podman image during debug boot. The guest boot units own enrollment,
   placement and service starts. A slow transfer may require waiting for
   the guest's automated retries. No secondary DB or Authority is created.
3. When the seed Authority passes its health check, run
   `./stage-authority-inputs NAME` before enrolling workers. Repeat for
   each Authority used in the supplemental matrix and after its container
   is recreated. The container has its own measurement cache. Copying
   asset and ovmf leaves its collateral caches untouched. Missing input
   files can cause a GitHub access attempt during SNP verification.
4. Perform the stock checks described above. Keep the stock traffic logs
   before running supplemental profile switches. For an additional direct
   enrollment matrix against the four stock Authorities, copy each public
   guest vm_ca.pem to NAME.pem via the guest command, then run
   `./e2e-attestation test`. This extra matrix runs the actual sync CLI
   with separate output directories and temporarily changes a peer's
   vendor allowlist. It is separate from the stock boot checks.
   With both seed reports and all four case files in one results directory,
   `python3 summarize.py --stock` validates the combined results.

### Live browser fixture

Create a short-lived lab TLS certificate covering the tested NAME.test
hostnames in site.pem and site.key. Trust it and the site service CAs only
in a disposable browser profile. With the guest ready, use
`./stock-bundle NAME` to sign a test deployment statement with the existing
guest device key inside the guest. The statement binds the HTTPS leaf
fingerprint and a digest of vm.json. Only the public chain and signed
statement return to the coordinator. This fixture exercises browser
verification without requiring a deployed customer workload.

From the run directory, start `node /path/to/site.cjs` on loopback. Run
`LIVE_HTTPS=1 SITE_PORT=28443 node /path/to/browser.cjs NAME` with the
browser variables described above. The browser maps NAME.test to that
loopback port, performs the real HTTPS fetch and verifies the signed
bundle and embedded evidence. Debug roots are expected to be untrusted.
Stop the fixture and remove the private lab directory after use.

### Stock recovery check

After a successful stock check, run `python3 recover.py tdx2` for an SNP
seed or `python3 recover.py snp2` for a TDX seed. Use a disposable cluster
only. The helper validates the run ID, roles, node names and shared key,
restarts the seed Authority, stages measurement inputs again, and restarts
the selected worker sync. It requires a different leaf serial, a valid
chain, the same swarm key and four database members. This checks service
recovery within the same boot. A fresh debug boot creates new state.
