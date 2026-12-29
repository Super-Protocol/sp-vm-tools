"""Configure and check the stock bootstrap path. No replacement services."""

import argparse
import json
import re
import secrets
import subprocess as sp
from pathlib import Path
from tempfile import TemporaryDirectory

import yaml

GUESTS = ("snp1", "snp2", "tdx1", "tdx2")


def layout(seed, same):
    if seed not in GUESTS:
        raise ValueError("Invalid seed")
    profiles = {vm: "online" if vm.endswith("1") else "site" for vm in GUESTS}
    if same:
        profiles[seed[:3] + ("1" if seed.endswith("2") else "2")] = profiles[seed]
    return {"seed": seed, "profiles": profiles}


def check_traffic(run, profiles, address):
    seen = set()
    for host in ("snp", "tdx"):
        for record in (run / (host + ".traffic")).read_text().splitlines():
            source, dest, _, decision = record.split()
            if dest in ("10.77.0.3", "10.77.0.4") and decision == "ALLOW":
                seen.add(source)
            if dest in ("10.77.0.5", "10.77.0.6", "10.77.0.7") and any(
                source == address(vm) and mode == "site"
                for vm, mode in profiles.items()
            ):
                raise ValueError("Site guest attempted vendor access: " + decision)

    for vm, mode in profiles.items():
        if mode == "site" and address(vm) not in seen:
            raise ValueError("No site collateral traffic observed for " + vm)


def validate_bundle(ca):
    """The enrollment endpoint returns the device subroot and one root."""
    certs = re.findall(
        r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", ca, re.DOTALL
    )
    if not certs or "".join(ca.split()) != "".join("".join(certs).split()):
        raise ValueError("Invalid CA bundle")
    with TemporaryDirectory() as work:
        paths, roots = [], []
        for n, pem in enumerate(certs):
            path = Path(work) / f"{n}.pem"
            path.write_text(pem + "\n")
            names = sp.check_output(
                ["openssl", "x509", "-in", path, "-noout", "-subject", "-issuer"],
                text=True,
            ).splitlines()
            if names[0].partition("=")[2] == names[1].partition("=")[2]:
                roots.append(path)
            paths.append(path)
        if len(roots) != 1:
            raise ValueError("Expected one cluster root")
        sp.run(
            ["openssl", "verify", "-check_ss_sig", "-trusted", roots[0], *paths],
            check=True,
            stdout=sp.DEVNULL,
        )


def join_config(config, seed, ip, ca):
    if seed not in GUESTS or config["swarm_db"]["node_name"] == seed:
        raise ValueError("Invalid seed")
    validate_bundle(ca)
    config["swarm_db"].update(bootstrap=False, join_addresses=[ip + ":7946"])
    config["pki_authority"].update(servers=[ip + ":9443"], caBundle=ca)
    return config


def validate_guest(guest, name, seed, tag):
    role = "init" if name == seed else "normal"
    gate = "pki-cert-init" if name == seed else "pki-authority-sync"
    # Check every unit separately: is-active with several units means ANY.
    guest(
        name,
        f"""set -eu
test "$(cat /etc/swarm/swarm-network-type)" = untrusted
test "$(cat /etc/swarm/swarm-vm-mode)" = {role}
for unit in provider-config tdx-collateral {gate} swarm-db swarm-node; do
    systemctl is-active --quiet "$unit"
done
test -s /etc/swarm/swarm.key
test ! -e /tmp/e7/authority.yaml
""",
    )
    identity = guest(
        name,
        """python3 - <<'PYTHON'
import yaml
with open('/sp/swarm/config.yaml') as f:
    cfg=yaml.safe_load(f)
print(cfg["pki_authority"]["networkID"], cfg["swarm_db"]["node_name"])
PYTHON""",
    )
    if identity.strip() != f"{tag} {name}".encode():
        raise ValueError("Guest does not belong to this run")
    if name != seed:
        guest(
            name,
            "cd /etc/super/certs/vm && openssl verify -CAfile vm_ca.pem -untrusted vm_cert.pem vm_cert.pem",
        )
    return guest(name, "sha256sum /etc/swarm/swarm.key | cut -d' ' -f1").strip()


def main():
    from matrix import address, cpu, guest, overrides, run, send, tag

    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["prepare", "join-configs", "check"])
    parser.add_argument("seed", choices=GUESTS)
    parser.add_argument(
        "--same",
        action="store_true",
        help="Give the same-platform peer the seed profile",
    )
    args = parser.parse_args()
    seed = args.seed
    if not re.fullmatch("e7-[0-9a-f]{12}", tag):
        raise ValueError("Invalid run")
    plan = run / "stock.json"
    if args.action == "prepare":
        with plan.open("x") as f:
            json.dump(layout(seed, args.same), f)
        return
    settings = json.loads(plan.read_text())
    if settings["seed"] != seed:
        raise ValueError("Run was configured for another seed")
    profiles = settings["profiles"]
    overrides.update(profiles)
    key = validate_guest(guest, seed, seed, tag)
    guest(
        seed,
        "systemctl is-active --quiet pki-authority && curl -fsS -o /dev/null http://127.0.0.1:8000/healthcheck",
    )
    # Read over guest SSH, pinned by the isolated coordinator. Only the public root leaves the seed.
    ca = guest(
        seed, "curl -kfSs --max-time 10 https://127.0.0.1:9443/api/v1/pki/certs/ca"
    )
    validate_bundle(ca.decode())
    root = run / "cluster-root.pem"
    if root.exists() and root.read_bytes() != ca:
        raise ValueError("Cluster root changed")
    if not root.exists():
        if args.action != "join-configs":
            raise ValueError("No previously pinned cluster root")
        root.write_bytes(ca)
    sp.run(["openssl", "verify", "-check_ss_sig", "-CAfile", root, root], check=True)
    for vm in GUESTS:
        if vm == seed:
            continue
        if args.action == "join-configs":
            # The driver merges this into its profile-specific provider config.
            base = {"swarm_db": {"node_name": vm}, "pki_authority": {}}
            cfg = join_config(base, seed, address(seed), ca.decode())
            with (run / (vm + ".join")).open("x") as f:
                yaml.safe_dump(cfg, f)
        else:
            if validate_guest(guest, vm, seed, tag) != key:
                raise ValueError("Different swarm key")
            guest(
                vm,
                "cd /etc/super/certs/vm && openssl verify -CAfile /dev/stdin -untrusted vm_cert.pem vm_cert.pem",
                ca,
            )
    if args.action == "check":
        # Probe only this run's validated disposable boot databases.
        sql = "mysql -h127.0.0.1 -P3306 -Ns swarmdb -e "

        for writer in [seed, next(v for v in GUESTS if v[:3] != seed[:3])]:
            nonce = secrets.token_hex(12)
            row = "e8_" + nonce
            guest(
                writer,
                sql
                + f"\"insert into SwarmSecrets (id,value) values ('{row}','{nonce}')\"",
            )
            for vm in GUESTS:
                guest(
                    vm,
                    f"""for i in {{1..30}}; do [ "$({sql}"select value from SwarmSecrets where id='{row}'")" = "{nonce}" ] && exit 0; sleep 1; done; exit 1""",
                )
        # Generate evidence in the existing guests without replacing any boot service.
        for vm in GUESTS:
            guest(
                vm,
                "umask 077; mkdir -p /tmp/e7; cd /tmp/e7; ln -sfn /usr/local/lib/pki-components/node_modules node_modules; cat >evidence.mjs",
                Path(__file__).with_name("evidence.mjs").read_bytes(),
            )
            send(vm, ["vm.json", "OVMF_AMD.fd", "pccs.pem", "kds.pem"])
            guest(
                vm,
                f"cd /tmp/e7 && node evidence.mjs seed && node evidence.mjs generate {vm[:3]} {profiles[vm]} {vm}",
            )
            for ext in (".bin", ".nonce"):
                (run / (vm + ext)).write_bytes(guest(vm, "cat /tmp/e7/" + vm + ext))
        checks = []
        for vm in GUESTS:
            if vm != seed:
                checks.append(
                    {
                        "authority": seed,
                        "client": vm,
                        "clientEvidence": cpu(seed, vm),
                        "authorityEvidence": cpu(vm, seed),
                    }
                )
        check_traffic(run, profiles, address)
        (run / (seed + "-stock.json")).write_text(
            json.dumps(
                {
                    "seed": seed,
                    "members": GUESTS,
                    "replication": "PASS",
                    "checks": checks,
                    "profiles": profiles,
                }
            )
        )
        print("Stock enrollment and replication passed")


if __name__ == "__main__":
    main()
