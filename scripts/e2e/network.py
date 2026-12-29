"""Private Ethernet link and explicitly allowlisted TCP relays. No host routing."""

import asyncio as aio
import fcntl
import os
import struct
import subprocess as sp
import sys
from pathlib import Path


async def copy(src, dst):
    try:
        while chunk := await src.read(65536):
            dst.write(chunk)
            await dst.drain()
    except (OSError, aio.CancelledError):
        pass
    finally:
        dst.close()


async def relay(directory):
    async def accept(client, writer):
        addr, port = writer.get_extra_info("sockname")
        peer = writer.get_extra_info("peername")[0]
        dest = addr.split(".")[-1]
        allowed = (
            (directory / ("online-" + peer)).is_file()
            if dest in ("5", "6", "7")
            else True
        )
        print(peer, addr, port, "ALLOW" if allowed else "BLOCK", flush=True)
        if not allowed:
            writer.close()
            return
        try:
            server, remote = await aio.open_unix_connection(
                str(directory / ("channel" + dest))
            )
        except OSError:
            writer.close()
            return
        await aio.gather(copy(client, remote), copy(server, writer))

    servers = []
    for n in range(3, 8):
        addr = "10.77.0." + str(n)
        await aio.to_thread(
            sp.run, ["ip", "address", "replace", addr + "/32", "dev", "lab"], check=True
        )
        servers.append(await aio.start_server(accept, addr, 443))
    # SSH closes stdin when the coordinator disconnects.
    await aio.to_thread(sys.stdin.buffer.read, 1)
    for server in servers:
        server.close()
        await server.wait_closed()


def link():
    fd = os.open("/dev/net/tun", os.O_RDWR)
    fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH", b"wire", 0x1002))
    sp.run(["ip", "link", "set", "wire", "master", "lab", "up"], check=True)
    import select

    while True:
        ready, _, _ = select.select([fd, 0], [], [])
        if fd in ready:
            data = os.read(fd, 65535)
            # Broadcast only guest ARP. Keep DHCP and gateway ARP on their own segment.
            if data[12:14] == b"\x08\x06":
                if data[38:41] != bytes([10, 77, 0]) or data[41] < 10:
                    continue
            elif (
                data[12:14] != b"\x08\x00"
                or data[30:33] != bytes([10, 77, 0])
                or data[33] not in (11, 12, 21, 22)
            ):
                continue
            sys.stdout.buffer.write(struct.pack("!H", len(data)) + data)
            sys.stdout.buffer.flush()
        if 0 in ready:
            head = sys.stdin.buffer.read(2)
            if not head:
                break
            frame = sys.stdin.buffer.read(struct.unpack("!H", head)[0])
            os.write(fd, frame)


if __name__ == "__main__":
    if sys.argv[1] == "link":
        link()
    elif sys.argv[1] == "relay":
        aio.run(relay(Path(sys.argv[2])))
