import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parents[1]))
from audit_ios_bundle import audit_mobile_runtime


class IOSRuntimeBundleTests(unittest.TestCase):
    def testMissingEngineAndEntryPointAreRejected(self):
        with tempfile.TemporaryDirectory() as folder:
            issues = audit_mobile_runtime(Path(folder))
            missing = {relative for relative, _ in issues}
            self.assertIn("Frameworks/NodeMobile.framework/NodeMobile", missing)
            self.assertIn("SpiderGateway/mobile-entry.mjs", missing)

    def testCompleteRuntimePassesAndMissingWorkerFails(self):
        with tempfile.TemporaryDirectory() as folder:
            bundle = Path(folder)
            for relative, _ in audit_mobile_runtime(bundle):
                file = bundle / relative
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b"fixture")
            self.assertEqual(audit_mobile_runtime(bundle), [])
            worker = "SpiderGateway/mobile-catvod-worker.mjs"
            (bundle / worker).unlink()
            self.assertEqual(audit_mobile_runtime(bundle), [(worker, "missing mobile script runtime")])


if __name__ == "__main__":
    unittest.main()
