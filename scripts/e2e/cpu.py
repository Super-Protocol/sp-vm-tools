"""Cross-check each report in each VM independently of enrollment."""

import json
from concurrent.futures import ThreadPoolExecutor

from matrix import cpu, run

guests = ("snp1", "snp2", "tdx1", "tdx2")


def verify(pair):
    verifier, source = pair
    try:
        result = cpu(verifier, source)
    except (RuntimeError, ValueError, OSError):
        result = False
    print(verifier, source, "PASS" if result else "FAIL", flush=True)
    return [verifier, source, result]


if __name__ == "__main__":
    with ThreadPoolExecutor(4) as pool:
        rows = list(pool.map(verify, [(a, b) for b in guests for a in guests]))
    (run / "cpu-results.json").write_text(json.dumps(rows, indent=2))
    if not all(row[2] for row in rows):
        raise SystemExit(1)
