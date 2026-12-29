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
