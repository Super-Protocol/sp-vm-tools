import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from cluster import GUESTS, check_traffic, join_config, layout, validate_guest

ROOT = "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----"


class ClusterTests(unittest.TestCase):
    def test_all_pairs(self):
        cases = set()
        for seed in GUESTS:
            for same in (True, False):
                profiles = layout(seed, same)["profiles"]
                for vm in GUESTS:
                    if seed != vm:
                        cases.add((seed[:3], vm[:3], profiles[seed], profiles[vm]))
        self.assertEqual(len(cases), 16)

    def test_vendor_attempt_fails_even_when_blocked(self):
        with TemporaryDirectory() as work:
            for decision in ("ALLOW", "BLOCK"):
                (Path(work) / "snp.traffic").write_text(
                    f"10.77.0.12 10.77.0.7 443 {decision}\n"
                )
                with self.assertRaises(ValueError):
                    check_traffic(Path(work), {"snp2": "site"}, lambda vm: "10.77.0.12")

    def test_join_preserves_site_and_pins_seed(self):
        for seed, peer in (("tdx1", "snp2"), ("snp1", "tdx2")):
            config = {
                "swarm_db": {"node_name": peer, "bootstrap": True},
                "pki_authority": {"networkID": "demo"},
                "attestation": {"snp": {"kdsUrl": "https://kds.test"}},
            }
            join_config(config, seed, "10.77.0.11", ROOT)
            self.assertFalse(config["swarm_db"]["bootstrap"])
            self.assertEqual(config["swarm_db"]["join_addresses"], ["10.77.0.11:7946"])
            self.assertEqual(
                config["pki_authority"],
                {"networkID": "demo", "caBundle": ROOT, "servers": ["10.77.0.11:9443"]},
            )
            self.assertEqual(config["attestation"]["snp"]["kdsUrl"], "https://kds.test")

    def test_rejects_seed_as_its_own_peer_and_ambiguous_root(self):
        cfg = {"swarm_db": {"node_name": "snp1"}}
        for seed, ca in (("snp1", ROOT), ("tdx1", ROOT + ROOT), ("tdx1", "")):
            with self.assertRaises(ValueError):
                join_config(cfg, seed, "10.77.0.11", ca)

    def test_rejects_other_run_before_touching_db(self):
        calls = []

        def guest(name, cmd):
            calls.append(cmd)
            return b"pki_authority: {networkID: other}"

        with self.assertRaises(ValueError):
            validate_guest(guest, "tdx1", "snp1", "test")
        self.assertEqual(len(calls), 2)
        self.assertIn("pki-authority-sync", calls[0])
        self.assertNotIn("mysql", "".join(calls))


if __name__ == "__main__":
    unittest.main()
