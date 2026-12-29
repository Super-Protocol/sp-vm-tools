"""Validate all profile pairs, then emit a sanitized summary for CI."""

import argparse
import itertools
import json
import os
from pathlib import Path


def summarize(run, stock=False):
    guests = ["snp1", "snp2", "tdx1", "tdx2"]
    expected = set(
        itertools.product(
            ("snp", "tdx"), ("snp", "tdx"), ("online", "site"), ("online", "site")
        )
    )
    rows = []
    for seed in guests:
        for record in json.loads((run / (seed + "-cases.json")).read_text()):
            client = record["client"]
            if client not in guests or client == seed or record["authority"] != seed:
                raise ValueError("Invalid peer")
            profiles = record["authorityProfile"], record["clientProfile"]
            expected.remove((seed[:3], client[:3], *profiles))
            if (
                record["status"] != "PASS"
                or not record["enrolled"]
                or not record["reconnected"]
            ):
                raise ValueError("Enrollment failed")
            for field, peer, mode in [
                ("clientEvidence", client, profiles[0]),
                ("authorityEvidence", seed, profiles[1]),
            ]:
                evidence = record[field]
                if (
                    evidence["mode"] != mode
                    or evidence["platform"] != peer[:3]
                    or evidence["measurementBytes"] != 32
                    or not all(
                        evidence[k] is True
                        for k in ("integrity", "crl", "reportData", "tamperRejected")
                    )
                    or (mode == "site" and evidence["swappedCaRejected"] is not True)
                ):
                    raise ValueError("Incomplete verification")
            rows.append(
                {
                    k: record[k]
                    for k in (
                        "authority",
                        "client",
                        "authorityProfile",
                        "clientProfile",
                        "enrolled",
                        "reconnected",
                        "status",
                    )
                }
            )
    if expected:
        raise ValueError("Incomplete matrix")
    for seed in ("snp1", "tdx1"):
        if stock:
            data = json.loads((run / (seed + "-stock.json")).read_text())
            if (
                data["seed"] != seed
                or data["members"] != guests
                or data["replication"] != "PASS"
                or len(data["checks"]) != 3
                or {v["client"] for v in data["checks"]} != set(guests) - {seed}
            ):
                raise ValueError("Incomplete boot cluster")
            for check in data["checks"]:
                for field, peer, verifier in (
                    ("authorityEvidence", seed, check["client"]),
                    ("clientEvidence", check["client"], seed),
                ):
                    evidence = check[field]
                    if (
                        check["authority"] != seed
                        or evidence["platform"] != peer[:3]
                        or evidence["mode"] != data["profiles"][verifier]
                        or evidence["measurementBytes"] != 32
                        or not all(
                            evidence[k] is True
                            for k in (
                                "integrity",
                                "crl",
                                "reportData",
                                "tamperRejected",
                            )
                        )
                        or (
                            evidence["mode"] == "site"
                            and evidence["swappedCaRejected"] is not True
                        )
                    ):
                        raise ValueError("Incomplete stock CPU verification")
            continue
        data = json.loads((run / (seed + "-mixed.json")).read_text())
        if (
            data["authority"] != seed
            or data["members"] != guests
            or data["status"] != "PASS"
            or len(set(data["writers"])) != 2
        ):
            raise ValueError("Incomplete mixed replication")
    return {"matrix": rows, "replicationSeeds": ["snp1", "tdx1"]}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--stock",
        action="store_true",
        help="Require both stock bootstrap reports instead of secondary DB results",
    )
    args = parser.parse_args()
    print(
        json.dumps(summarize(Path(os.environ["E2E_RUN"]), stock=args.stock), indent=2)
    )
