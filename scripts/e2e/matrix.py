"""Issue per-case certificates and independently verify guest evidence in both directions."""

import json
import os
import re
import subprocess as sp
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import yaml

run = Path(os.environ["E2E_RUN"]).resolve()
cli = Path(__file__).with_name("e2e-attestation")
tag = (run / "tag").read_text()


def guest(vm, cmd, data=None):
    p = sp.run(
        [cli, "guest", vm[:3], vm[-1], cmd],
        input=data,
        check=False,
        capture_output=True,
        timeout=140,
    )
    if p.returncode:
        raise RuntimeError(
            re.sub("[a-fA-F0-9]{48,}", "[redacted]", p.stderr.decode()[:250])
        )
    return p.stdout


def send(vm, files):
    tar = sp.run(["tar", "cf", "-", *files], cwd=run, check=True, stdout=sp.PIPE)
    guest(vm, "cd /tmp/e7 && tar xf -", tar.stdout)


overrides = {}


def profile(vm):
    return overrides.get(vm, "online" if vm.endswith("1") else "site")


def address(vm):
    return "10.77.0." + ("1" if vm.startswith("snp") else "2") + vm[-1]


def cpu(vm, peer):
    send(vm, [peer + ".bin", peer + ".nonce"])
    return json.loads(
        guest(
            vm,
            f"cd /tmp/e7 && node evidence.mjs verify {peer[:3]} {profile(vm)} {peer}",
        ).splitlines()[-1]
    )


def enroll(vm, auth):
    path = "/tmp/e7/from-" + auth
    cfg = {
        "pki_authority": {
            "networkID": tag,
            "caBundle": (run / (auth + ".pem")).read_text(),
            "servers": [address(auth) + ":9443"],
        }
    }
    s = cfg["pki_authority"]
    if profile(vm) == "site":
        s.update(
            pccsUrl="https://pccs.test",
            pccsCaPem=(run / "pccs.pem").read_text(),
            kdsUrl="https://kds.test",
            kdsCaPem=(run / "kds.pem").read_text(),
        )
    else:
        s.update(
            pccsUrl="https://127.0.0.1:8081",
            pccsCaPem=guest(vm, "cat /etc/swarm/pccs-local-ca.pem").decode(),
        )
    guest(
        vm,
        f'umask 077; mkdir -p {path}; cd {path}; cat >env.yaml; echo "secrets: [{{secretName: swarmKey, saveTo: {path}/key}}]" >secrets.yaml',
        yaml.safe_dump(cfg).encode(),
    )
    cmd = f"""set -e; cd {path}; umask 077; timeout 85 pki-sync-client sync --swarm-env env.yaml --config secrets.yaml --save-certs-to-dir {path} --save-certs-prefix vm --network-type-file /etc/swarm/swarm-network-type --own-challenge {("tdx" if vm[:3] == "tdx" else "sev-snp")} --disable-server-identity-check --retry-attempts 1 --log-level info >sync.log 2>&1 || {{ echo 'Enrollment failed; inspect isolated guest sync.log' >&2; exit 1; }}; test -s key; openssl verify -CAfile vm_ca.pem -untrusted vm_cert.pem vm_cert.pem >/dev/null; sha256sum key|cut -d' ' -f1"""
    if (
        guest(vm, cmd).strip()
        != guest(auth, "sha256sum /etc/swarm/swarm.key|cut -d' ' -f1").strip()
    ):
        raise ValueError("Swarm key mismatch")


def case(auth, vm):
    started = time.monotonic()
    result = {
        "authority": auth,
        "client": vm,
        "authorityProfile": profile(auth),
        "clientProfile": profile(vm),
    }
    try:
        for a, b, name in (
            (auth, vm, "clientEvidence"),
            (vm, auth, "authorityEvidence"),
        ):
            result[name] = cpu(a, b)
        enroll(vm, auth)
        result["enrolled"] = True
        enroll(vm, auth)
        result["reconnected"] = True
        result["status"] = "PASS"
    except (RuntimeError, ValueError, OSError, sp.SubprocessError) as e:
        result.update(status="FAIL", error=str(e)[:250])
    result["seconds"] = round(time.monotonic() - started, 1)
    print(auth, vm, result["status"], result.get("error", ""), flush=True)
    return result


def same_profile(auth, vm):
    """Cover both local/local and site/site with only two guests per host."""
    if auth[:3] != vm[:3] or auth == vm or profile(vm) == profile(auth):
        raise ValueError("Expected two peers with opposite defaults")
    marker = "sp-attestation-e2e/" + tag + "/online-" + address(vm)

    def allow(enabled):
        command = ("touch " if enabled else "unlink ") + marker
        sp.run(["ssh", "-F", run / "ssh", vm[:3], command], check=True)

    online = profile(auth) == "online"
    overrides[vm] = profile(auth)
    allow(online)
    try:
        if online:
            guest(
                vm,
                "echo '{}' >/tmp/e7/default.yaml; SP_TDX_COLLATERAL_CONFIG=/tmp/e7/default.yaml /usr/local/bin/tdx-collateral.sh",
            )
        return case(auth, vm)
    finally:
        del overrides[vm]
        allow(not online)
        if online:
            guest(vm, "/usr/local/bin/tdx-collateral.sh")


if __name__ == "__main__":
    guests = ["snp1", "snp2", "tdx1", "tdx2"]
    failed = False
    for auth in guests:
        peers = [v for v in guests if v != auth]
        with ThreadPoolExecutor(max_workers=3) as pool:
            rows = list(pool.map(lambda v, auth=auth: case(auth, v), peers))
        rows.append(same_profile(auth, auth[:3] + ("2" if auth.endswith("1") else "1")))
        failed |= any(row["status"] != "PASS" for row in rows)
        (run / (auth + "-cases.json")).write_text(json.dumps(rows, indent=2))
    if failed:
        raise SystemExit(1)
