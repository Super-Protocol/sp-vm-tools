"""Restart only the seed Authority and one worker sync in a disposable stock cluster."""

import argparse
import json
import re
import subprocess as sp
from pathlib import Path

from cluster import GUESTS, validate_guest


def recover(guest, stage, tag, seed, worker):
    if not re.fullmatch("e7-[0-9a-f]{12}", tag):
        raise ValueError("Invalid run")
    if seed not in GUESTS or worker not in GUESTS or seed == worker:
        raise ValueError("Expected a seed and a different worker")
    key = validate_guest(guest, seed, seed, tag)
    if not key or validate_guest(guest, worker, seed, tag) != key:
        raise ValueError("Missing or different swarm keys")
    guest(
        seed,
        """set -eu
systemctl is-active --quiet pki-authority
old=$(systemctl show pki-authority -p InvocationID --value)
systemctl restart pki-authority
for i in {1..30}; do
    if curl -fsS -o /dev/null http://127.0.0.1:8000/healthcheck 2>/dev/null; then break; fi
    sleep 2
done
curl -fsS -o /dev/null http://127.0.0.1:8000/healthcheck
test "$old" != "$(systemctl show pki-authority -p InvocationID --value)"
""",
    )
    stage(seed)
    guest(
        worker,
        """set -eu
serial() { openssl x509 -in /etc/super/certs/vm/vm_cert.pem -noout -serial; }
old=$(serial)
systemctl restart pki-authority-sync
new=$(serial)
test "$old" != "$new"
for i in {1..45}; do
    if systemctl is-active --quiet swarm-db && systemctl is-active --quiet swarm-node &&
       test "$(mysql -h127.0.0.1 swarmdb -Ns -e 'select count(*) from Nodes' 2>/dev/null)" = 4; then
        exit 0
    fi
    sleep 2
done
exit 1
""",
    )
    for vm in (seed, worker):
        if validate_guest(guest, vm, seed, tag) != key:
            raise ValueError("Swarm key changed on restart")


if __name__ == "__main__":
    from matrix import guest, run, tag

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", choices=GUESTS)
    args = parser.parse_args()
    seed = json.loads((run / "stock.json").read_text())["seed"]

    def stage(vm):
        sp.run([Path(__file__).with_name("stage-authority-inputs"), vm], check=True)

    recover(guest, stage, tag, seed, args.worker)
    print("New certificate, same key, four members")
