"""Use the shipped Authority plugin to render a test-only guest instance."""

import subprocess
from pathlib import Path

import helpers as plugin
import yaml

site = Path("/sp/swarm/config.yaml")
config = yaml.safe_load(site.read_text())
storage = Path("/tmp/e7/storage")
storage.mkdir(exist_ok=True, mode=0o700)
if Path("/etc/swarm/swarm-network-type").read_text().strip() != "untrusted":
    raise RuntimeError("Only disposable debug guests are supported")
# Boot removes the initialization directory after populating the guest's own DB.
plugin.STORAGE_PATH = storage
items = []
for key in plugin.SECRETS_MAP:
    value = subprocess.check_output(
        [
            "mysql",
            "-h127.0.0.1",
            "-uroot",
            "-N",
            "-B",
            "-r",
            "swarmdb",
            "-e",
            f"SELECT value FROM SwarmSecrets WHERE id='{key}'",
        ],
        text=True,
    ).rstrip("\n")
    if not value:
        raise ValueError(f"{key} is not ready")
    items.append({"id": key, "value": value})
plugin.sync_secrets({"swarmSecrets": items})
plugin.APP_CONFIG_PATH = Path("/tmp/e7/authority.yaml")
plugin.patch_yaml_config(
    network_type=plugin.NetworkType.UNTRUSTED,
    network_id=config["pki_authority"]["networkID"],
    swarm_key=Path("/etc/swarm/swarm.key").read_text().strip(),
    tunnel_ip=None,
    storage_path=storage,
    attestation=plugin.read_attestation(),
)
