import unittest
from unittest.mock import Mock, patch

from recover import recover


class RecoveryTests(unittest.TestCase):
    def test_refuse_wrong_target_before_restart(self):
        guest = Mock()
        for tag, name in (("bad", "tdx2"), ("e7-123456789abc", "snp1")):
            with self.assertRaises(ValueError):
                recover(guest, Mock(), tag, "snp1", name)
        guest.assert_not_called()

    @patch("recover.validate_guest")
    def test_keys_before_and_after(self, validate):
        guest, stage = Mock(), Mock()
        for keys in ([b"a", b"b"], [b"a", b"a", b"a", b"b"]):
            validate.side_effect = keys
            with self.assertRaises(ValueError):
                recover(guest, stage, "e7-123456789abc", "tdx1", "snp2")
            if len(keys) == 2:
                guest.assert_not_called()
        stage.assert_called_once_with("tdx1")
        self.assertEqual(
            [call.args[0] for call in guest.call_args_list], ["tdx1", "snp2"]
        )
