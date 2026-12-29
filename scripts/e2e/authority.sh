#!/bin/bash
set -euo pipefail
umask 077
cd /tmp/e7
python3 authority.py
mkdir -p /tmp/snp-mrenclave-cache
exec podman run --name e7-authority --rm --pull=never --network=host \
    -v /tmp/e7/authority.yaml:/app/conf/swarm.yaml:ro \
    -v /tmp/e7/storage:/app/swarm-storage \
    -v /etc/super/certs/vm:/app/vm-certs:ro \
    -v /tmp/snp-mrenclave-cache:/tmp/snp-mrenclave-cache \
    -e CONFIG_CHAIN=swarm,nvidia,sev-snp \
    ghcr.io/super-protocol/tee-pki-authority-service:v5.3.3-amd-air-gapped.6
