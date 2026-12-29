"""Run in the foreground on the coordinator. Closing SSH closes all tunnels."""

import os
import re
import shlex
import signal
import subprocess as sp
import sys
import time
from pathlib import Path

r = Path(os.environ["E2E_RUN"]).resolve()
tag = (r / "tag").read_text()
if not re.fullmatch("e7-[0-9a-f]{12}", tag):
    raise ValueError()
procs = []


def open_ssh(h, *args, **kw):
    p = sp.Popen(
        [
            "ssh",
            "-F",
            r / "ssh",
            "-S",
            "none",
            "-o",
            "ControlMaster=no",
            "-o",
            "ControlPersist=no",
            "-o",
            "ExitOnForwardFailure=yes",
            *args[:-1],
            h,
            args[-1],
        ],
        **kw,
    )
    procs.append(p)
    return p


def handle(*_):
    sys.exit(0)


signal.signal(signal.SIGTERM, handle)
try:
    streams = []
    for h in ("snp", "tdx"):
        root = (
            sp.check_output(["ssh", "-F", r / "ssh", h, "pwd"], text=True).strip()
            + "/sp-attestation-e2e/"
            + tag
        )
        unit = tag + "-net.service"
        ssh = ["ssh", "-F", r / "ssh", h]
        pid = int(
            sp.check_output([*ssh, "systemctl show " + unit + " --value -p MainPID"])
        )
        if pid < 2:
            raise RuntimeError("Test namespace is down")
        sp.run(
            [*ssh, "cat >" + shlex.quote(root + "/network.py")],
            input=Path(__file__).with_name("network.py").read_bytes(),
            check=True,
        )
        cmd = (
            f"sudo -n nsenter -t {pid} -n python3 -I -u {shlex.quote(root)}/network.py "
        )
        ports = [
            "127.0.0.1:" + str(int((r / "pccs.port").read_text())),
            "127.0.0.1:" + str(int((r / "kds.port").read_text())),
            "api.trustedservices.intel.com:443",
            "certificates.trustedservices.intel.com:443",
            "kdsintf.amd.com:443",
        ]
        forwards = [
            "-R" + root + "/channel" + str(i) + ":" + target
            for i, target in enumerate(ports, 3)
        ]
        with (r / (h + ".traffic")).open("ab") as log:
            open_ssh(
                h,
                "-o",
                "StreamLocalBindUnlink=yes",
                *forwards,
                cmd + "relay " + shlex.quote(root),
                stdin=sp.PIPE,
                stdout=log,
            )
        streams.append(cmd + "link")
    a, b = os.pipe()
    c, d = os.pipe()
    open_ssh("snp", streams[0], stdin=a, stdout=d)
    open_ssh("tdx", streams[1], stdin=c, stdout=b)
    for fd in (a, b, c, d):
        os.close(fd)
    while all(p.poll() is None for p in procs):
        time.sleep(1)
    raise RuntimeError("A test tunnel exited")
finally:
    for p in procs:
        if p.poll() is None:
            p.terminate()
    for p in procs:
        p.wait()
