import tempfile
import unittest
from pathlib import Path
from uuid import uuid4

from agent.devices import Leases


class DeviceOwnershipTests(unittest.TestCase):
    def test_two_claims_and_competing_session(self):
        a, b = str(uuid4()).upper(), str(uuid4()).upper()
        with tempfile.TemporaryDirectory() as tmp:
            first, second = Leases(Path(tmp)), Leases(Path(tmp))
            try:
                first.claim(a)
                first.claim(b)
                first.claim(a.lower())
                self.assertEqual(first.require(b), b)
                with self.assertRaisesRegex(ValueError, "another session"):
                    second.claim(a)
                with self.assertRaisesRegex(ValueError, "Claim"):
                    second.require(b)
                first.release(a)
                second.claim(a)
                self.assertEqual(first.require(b), b)
            finally:
                first.close()
                second.close()
