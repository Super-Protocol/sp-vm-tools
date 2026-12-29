"""Repack the verified service release for offline debug guests."""

import hashlib
import io
import os
import re
import sys
import tarfile
import zipfile
from pathlib import Path

source, expected = sys.argv[1:]
data = Path(source).read_bytes()
if hashlib.sha256(data).hexdigest() != expected:
    raise ValueError("Unexpected service catalog digest")
with (
    zipfile.ZipFile(io.BytesIO(data)) as archive,
    tarfile.open(Path(os.environ["E2E_RUN"]) / "catalog.tar", "x") as tar,
):
    for name in archive.namelist():
        match = re.fullmatch("([a-z0-9-]+)-amd-air-gapped[.]zip", name)
        if not match:
            continue
        with zipfile.ZipFile(io.BytesIO(archive.read(name))) as plugin:
            for file in plugin.namelist():
                if file.endswith("/"):
                    continue
                if Path(file).is_absolute() or ".." in Path(file).parts:
                    raise ValueError("Unsafe plugin path")
                entry = tarfile.TarInfo(match[1] + "/" + file)
                entry.mode = 0o755 if file == "main.py" else 0o644
                content = plugin.read(file)
                entry.size = len(content)
                tar.addfile(entry, io.BytesIO(content))
