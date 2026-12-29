"""Exercise a separate four-member Swarm DB with keys from real enrollment."""

import json
import secrets
import sys
from concurrent.futures import ThreadPoolExecutor

from matrix import address, guest, run

guests = ["snp1", "snp2", "tdx1", "tdx2"]


def cluster(auth):
    if auth not in guests:
        raise ValueError(auth)
    unit = "e7-db-" + auth
    path = "/tmp/e7/" + unit + "-" + secrets.token_hex(4)
    sql = "mysql -h127.0.0.1 -P13306 -Ns swarmdb -e "
    peers = [vm for vm in guests if vm != auth]

    def start(vm):
        key = "/etc/swarm/swarm.key" if vm == auth else "/tmp/e7/from-" + auth + "/key"
        join = [] if vm == auth else [address(auth) + ":17946"]
        guest(
            vm,
            f"""set -eu
umask 077
test "$(cat /etc/swarm/swarm-network-type)" = untrusted
for proto in tcp udp; do iptables -I INPUT -s 10.77.0.0/24 -p "$proto" --dport 17946 -m comment --comment {unit} -j ACCEPT; done
mkdir {path}
cd {path}
python3 - <<'PYTHON'
import yaml
from pathlib import Path
cfg=yaml.safe_load(Path('/etc/swarm-db/config.yaml').read_text())
cfg['node'].update(name='{vm}',port=18001,data_dir='{path}/data')
cfg['memberlist'].update(bind_port=17946,advertise_port=17946,advertise_addr='{address(vm)}',join_addresses={join!r},encryption=dict(mode='static',static_value=Path('{key}').read_text().strip()))
cfg['sql'].update(port=13306)
cfg['jq'].update(port=18080)
Path('config.yaml').write_text(yaml.safe_dump(cfg))
PYTHON
systemd-run --collect --unit={unit} /usr/local/bin/swarm-db-linux-amd64 -config {path}/config.yaml
for i in {{1..15}}; do {sql}"select count(*) from SwarmSecrets" 2>/dev/null && exit 0; sleep 1; done
exit 1""",
        )

    try:
        start(auth)
        with ThreadPoolExecutor(3) as pool:
            list(pool.map(start, peers))
        for writer in (auth, peers[-1]):
            probe = secrets.token_hex(8)
            guest(
                writer,
                sql
                + f"\"insert into SwarmSecrets (id,value) values ('probe_{writer}','{probe}')\"",
            )

            def verify(vm, writer=writer, probe=probe):
                guest(
                    vm,
                    f"""for i in {{1..30}}; do [ "$({sql}"select value from SwarmSecrets where id='probe_{writer}'")" = "{probe}" ] && exit 0; sleep 1; done; exit 1""",
                )

            with ThreadPoolExecutor(4) as pool:
                list(pool.map(verify, guests))
            print(auth, writer, "replication PASS", flush=True)
        (run / (auth + "-mixed.json")).write_text(
            json.dumps(
                {
                    "authority": auth,
                    "members": guests,
                    "writers": [auth, peers[-1]],
                    "status": "PASS",
                }
            )
        )
    finally:
        for vm in guests:
            guest(
                vm,
                f"""systemctl stop {unit} 2>/dev/null || true
for proto in tcp udp; do iptables -D INPUT -s 10.77.0.0/24 -p "$proto" --dport 17946 -m comment --comment {unit} -j ACCEPT || true; done""",
            )


if __name__ == "__main__":
    for seed in sys.argv[1:] or ["snp1", "tdx1"]:
        cluster(seed)
