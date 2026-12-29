"""Remote operations on disposable test units only. Invoked over SSH."""

import json
import os
import re
import shutil
import subprocess as sp
import sys
import time
from pathlib import Path


def run(*a, **kw):
    return sp.run(list(map(str, a)), check=True, **kw)


def read(*a):
    return run(*a, stdout=sp.PIPE, text=True).stdout.strip()


def guests():
    found = {}
    for p in Path("/proc").glob("[0-9]*/comm"):
        try:
            if p.read_text().strip().startswith("qemu-system"):
                found[p.parent.name] = (
                    (p.parent / "stat").read_text().rsplit(")", 1)[1].split()[19]
                )
        except FileNotFoundError:
            pass
    return found


def snapshot():
    cap, used = [
        dict(
            line.split()
            for line in Path("/sys/fs/cgroup/misc." + kind).read_text().splitlines()
        )
        for kind in ("capacity", "current")
    ]
    key = "tdx" if intel else "sev_es"
    nodes = {
        p.parent.name[4:]: int(re.search(r"MemFree:\s+(\d+)", p.read_text())[1])
        // 1048576
        for p in Path("/sys/devices/system/node").glob("node*/meminfo")
    }
    cpus = os.cpu_count()
    return {
        "boot": Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
        "guests": guests(),
        "nodes": nodes,
        "available": int(
            re.search(r"MemAvailable:\s+(\d+)", Path("/proc/meminfo").read_text())[1]
        )
        // 1048576,
        "slots": int(cap[key]) - int(used.get(key, 0)),
        "disk": shutil.disk_usage(Path.home()).free // 2**30,
        "cpus": cpus,
        "load": os.getloadavg()[0],
        "pressure": float(
            Path("/proc/pressure/memory").read_text().split("avg10=")[1].split()[0]
        ),
    }


def check():
    state = snapshot()
    if (
        state["available"] < 48
        or state["slots"] < 4
        or state["disk"] < 40
        or state["load"] > state["cpus"] * 0.65
        or state["pressure"] > 1
    ):
        raise RuntimeError("Insufficient headroom")
    if intel and not Path("/run/tdx-qgs/qgs.socket").is_socket():
        raise RuntimeError("No QGS socket")
    return state


def prop(unit, key):
    return read("systemctl", "show", unit, "-p", key, "--value")


def launch(name, props, *cmd):
    unit = tag + "-" + name + ".service"
    run(
        "sudo",
        "-n",
        "systemd-run",
        "--expand-environment=no",
        "--unit=" + unit,
        "--collect",
        "--property=RuntimeMaxSec=3h",
        "--property=CPUWeight=10",
        "--property=IOWeight=10",
        "--property=MemorySwapMax=0",
        "--property=WorkingDirectory=" + str(root),
        "--property=UMask=0077",
        *["-p" + x for x in props],
        *cmd,
    )
    ident = prop(unit, "InvocationID")
    if not re.fullmatch("[a-f0-9]{32}", ident):
        raise RuntimeError("Unit failed to start")
    (root / (name + ".id")).write_text(ident)
    time.sleep(1)
    unit_pid(name)


def unit_pid(name):
    u = tag + "-" + name + ".service"
    if prop(u, "InvocationID") != (root / (name + ".id")).read_text().strip():
        raise RuntimeError("Unit ownership changed")
    pid = int(prop(u, "MainPID"))
    if pid < 2:
        raise RuntimeError("Inactive unit")
    return pid


def net():
    suffix = 2 if intel else 1
    ips = "21 22" if intel else "11 12"
    options = [
        "--dhcp-host=02:70:"
        + tag[-4:-2]
        + ":"
        + tag[-2:]
        + ":00:"
        + i
        + ",10.77.0."
        + i
        for i in ips.split()
    ]
    launch(
        "net",
        ["PrivateNetwork=yes", "MemoryMax=128M", "CPUQuota=50%"],
        "/bin/bash",
        "-euc",
        """
test "$(ip -o link show | wc -l)" = 1
ip link show lo >/dev/null
ip link add lab type bridge
ip addr add 10.77.0.$1/24 dev lab
ip link set lab up
for dev in tap1 tap2;do
 ip tuntap add dev "$dev" mode tap
 ip link set "$dev" master lab up
done
shift
exec dnsmasq -k --conf-file=/dev/null --no-hosts --no-resolv --interface=lab --bind-interfaces \\
 --dhcp-range=10.77.0.0,static,255.255.255.0,1h --dhcp-ignore=tag:!known --leasefile-ro \\
 --log-queries --log-dhcp --log-facility=- --pid-file= \\
 --host-record=pccs.test,10.77.0.3 --host-record=kds.test,10.77.0.4 \\
 --host-record=api.trustedservices.intel.com,10.77.0.5 --host-record=certificates.trustedservices.intel.com,10.77.0.6 \\
 --host-record=kdsintf.amd.com,10.77.0.7 "$@"
""",
        "net",
        suffix,
        *options,
    )


def start(n, resume=False):
    state = check()
    node = max(state["nodes"], key=state["nodes"].get)
    if state["nodes"][node] < 20:
        raise RuntimeError("No NUMA headroom")
    if (root / "owner").read_text() != tag or root.resolve() != root:
        raise ValueError()
    d = root / n
    disk = d / "state"
    if resume:
        if (
            not disk.is_file()
            or d.is_symlink()
            or prop(tag + "-vm" + n + ".service", "LoadState") != "not-found"
        ):
            raise ValueError("Guest is still active or state is missing")
    else:
        d.mkdir(mode=0o700)
        run("qemu-img", "create", "-f", "qcow2", disk, "32G")
        run("truncate", "-s", "8M", d / "provider")
        run(
            "mkfs.ext4",
            "-q",
            "-O",
            "^has_journal",
            "-L",
            "provider_config",
            "-d",
            root / ("cfg" + n),
            d / "provider",
        )
    for field in ("uid 0", "gid 0", "mode 0100400"):
        run(
            "debugfs",
            "-w",
            "-R",
            "set_inode_field /authorized_keys " + field,
            d / "provider",
        )
    info_stat = read("debugfs", "-R", "stat /authorized_keys", d / "provider")
    if (
        not re.search(r"User:\s+0\s+Group:\s+0", info_stat)
        or "Mode:  0400" not in info_stat
    ):
        raise RuntimeError("Invalid authorized_keys ownership")
    info = json.loads((root / "vm.json").read_text())["image"]
    v = info["prefix"]
    ip = str((20 if intel else 10) + int(n))
    mac = "02:70:" + tag[-4:-2] + ":" + tag[-2:] + ":00:" + ip
    args = [
        "/usr/bin/qemu-system-x86_64",
        "-name",
        tag + "-" + n,
        "-uuid",
        read("cat", "/proc/sys/kernel/random/uuid"),
        "-enable-kvm",
        "-nodefaults",
        "-no-reboot",
        "-display",
        "none",
        "-m",
        "8G",
        "-smp",
        "cores=4",
        "-serial",
        "file:" + str(d / "serial"),
        "-qmp",
        "unix:" + str(d / "qmp") + ",server=on,wait=off",
        "-netdev",
        "tap,id=test,ifname=tap" + n + ",script=no,downscript=no",
        "-device",
        "virtio-net-pci,netdev=test,mac=" + mac,
        "-device",
        "vhost-vsock-pci,guest-cid=" + str(int(tag[-6:], 16) * 4 + 10000 + int(n)),
        "-drive",
        "file="
        + str(root / info["uncompressed_filename"])
        + ",if=virtio,format=raw,readonly=on",
        "-drive",
        "file=" + str(disk) + ",if=virtio,format=qcow2",
        "-drive",
        "file=" + str(d / "provider") + ",if=virtio,format=raw,readonly=on",
        "-kernel",
        root / "vmlinuz",
        "-bios",
        root / ("OVMF_TDX.fd" if intel else "OVMF_AMD.fd"),
    ]
    cmd = (
        "root=LABEL=rootfs "
        + ("clearcpuid=mtrr " if intel else "")
        + "rootfs_verity.scheme=dm-verity rootfs_verity.hash="
        + (root / "rootfs_hash.txt").read_text().strip()
    )
    if intel:
        args += [
            "-cpu",
            "host,-avx10",
            "-machine",
            "q35,kernel_irqchip=split,confidential-guest-support=tdx,memory-backend=mem0",
            "-object",
            "memory-backend-ram,id=mem0,size=8G",
            "-object",
            json.dumps(
                {
                    "qom-type": "tdx-guest",
                    "id": "tdx",
                    "quote-generation-socket": {
                        "type": "unix",
                        "path": "/var/run/tdx-qgs/qgs.socket",
                    },
                }
            ),
        ]
    else:
        bits = (
            int(
                re.search(
                    "ebx=0x([0-9a-f]+)", read("cpuid", "-1", "-r", "-l", "0x8000001f")
                )[1],
                16,
            )
            & 63
        )
        cmd += " build=" + v + " pci=realloc,nocrs"
        args += [
            "-cpu",
            "EPYC-v4,phys-bits=52",
            "-machine",
            "q35,confidential-guest-support=sev0,vmport=off",
            "-object",
            f"sev-snp-guest,id=sev0,cbitpos={bits},reduced-phys-bits=1,policy=0x30000,kernel-hashes=on",
        ]
    args += ["-append", cmd + " console=ttyS0"]
    launch(
        "vm" + n,
        [
            f"NetworkNamespacePath=/proc/{unit_pid('net')}/ns/net",
            "MemoryMax=11G",
            "CPUQuota=400%",
            "LimitMEMLOCK=11G",
            "Nice=10",
            "AllowedMemoryNodes=" + node,
            "TasksMax=128",
            "ProtectSystem=strict",
            "ReadWritePaths=" + str(d),
            "PrivateTmp=yes",
            "NoNewPrivileges=yes",
        ],
        *args,
    )


def verify():
    manifest = json.loads((root / "vm.json").read_text())
    for item in manifest.values():
        f = root / item["filename"]
        if (
            f.parent != root
            or f.is_symlink()
            or read("sha256sum", f).split()[0] != item["sha256"]
        ):
            raise ValueError(f.name)
    i = manifest["image"]
    out = root / i["uncompressed_filename"]
    if out.parent != root or out.exists():
        raise ValueError("Unsafe output path")
    run("nice", "-n", "15", "zstd", "-qd", root / i["filename"], "-o", out)
    if read("sha256sum", out).split()[0] != i["uncompressed_sha256"]:
        raise ValueError("Invalid raw image")
    (root / "verified").touch()


if __name__ == "__main__":
    tag, host, action, *rest = sys.argv[1:]
    if not re.fullmatch(r"e7-[0-9a-f]{12}", tag) or host not in ("tdx", "snp"):
        raise ValueError()
    intel = host == "tdx"
    root = Path.home() / "sp-attestation-e2e" / tag
    if action == "preflight":
        print(json.dumps(check()))
    elif action == "status":
        print(json.dumps(snapshot()))
    elif action == "net":
        net()
    elif action == "verify":
        verify()
    elif (
        action in ("start", "resume")
        and rest[0] in ("1", "2")
        and (root / "verified").is_file()
    ):
        start(rest[0], action == "resume")
    elif action == "stop" and rest[0] in ("1", "2"):
        name = "vm" + rest[0]
        unit_pid(name)
        run("sudo", "-n", "systemctl", "stop", tag + "-" + name + ".service")
    elif action == "pid":
        print(unit_pid("net"))
    elif action == "cleanup":
        for name in ("vm2", "vm1", "net"):
            if not (root / (name + ".id")).is_file():
                continue
            u = tag + "-" + name + ".service"
            if prop(u, "LoadState") == "not-found":
                continue
            unit_pid(name)
            run("sudo", "-n", "systemctl", "stop", u)
        if root.resolve() != root or not (root / "owner").read_text() == tag:
            raise ValueError()
        run("sudo", "-n", "rm", "-rf", "--one-file-system", "--", root)
    else:
        raise ValueError(action)
