#!/usr/bin/env python3
"""Offline unit tests for reports (cumulative ZIP budget and malformed input handling)."""

import gzip
import importlib.machinery
import importlib.util
import io
import ipaddress
import json
import os
import tempfile
import unittest
import zipfile
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPORTS_PATH = os.path.join(ROOT, "reports")


def load_reports():
    loader = importlib.machinery.SourceFileLoader("reports_mod", REPORTS_PATH)
    spec = importlib.util.spec_from_loader("reports_mod", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class ReportsTest(unittest.TestCase):
    def setUp(self):
        self.mod = load_reports()
        self.ours = {ipaddress.ip_address("198.51.100.1")}

    def test_cumulative_zip_limit(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr("a.xml", b"A" * 600)
            z.writestr("b.xml", b"B" * 600)
        data = buf.getvalue()
        with mock.patch.object(self.mod, "LIMIT", 1000):
            with self.assertRaisesRegex(ValueError, "larger than 50 MB"):
                list(self.mod.unpack("bomb.zip", data))

    def test_valid_multi_member_zip_within_limit(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr("a.json", b'{"policies": []}')
            z.writestr("b.json", b'{"policies": []}')
        with mock.patch.object(self.mod, "LIMIT", 1000):
            items = list(self.mod.unpack("ok.zip", buf.getvalue()))
        self.assertEqual(len(items), 2)

    def test_malformed_inputs_do_not_abort_batch(self):
        with tempfile.TemporaryDirectory() as d:
            null_policies = os.path.join(d, "null.json")
            with open(null_policies, "w") as f:
                json.dump({"organization-name": "Example", "policies": None}, f)

            trunc_gz = os.path.join(d, "trunc.gz")
            raw_gz = gzip.compress(b'{"policies": []}')
            with open(trunc_gz, "wb") as f:
                f.write(raw_gz[:-6])

            corrupt_gz = os.path.join(d, "corrupt.gz")
            with open(corrupt_gz, "wb") as f:
                f.write(b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xff\xff\xff\xff")

            good_xml = os.path.join(d, "good.xml")
            with open(good_xml, "w") as f:
                f.write(
                    "<feedback><report_metadata><org_name>TestOrg</org_name></report_metadata>"
                    "<record><row><source_ip>198.51.100.1</source_ip><count>1</count>"
                    "<policy_evaluated><disposition>none</disposition><dkim>pass</dkim><spf>pass</spf></policy_evaluated></row>"
                    "<identifiers><header_from>teoyujie.org</header_from></identifiers></record></feedback>"
                )

            out = io.StringIO()
            with (
                mock.patch.object(self.mod, "server_addresses", return_value=self.ours),
                mock.patch("sys.stdout", out),
            ):
                rc = self.mod.main([null_policies, trunc_gz, corrupt_gz, good_xml])

            text = out.getvalue()
            self.assertEqual(rc, 1)
            self.assertIn("unreadable:", text)
            self.assertIn("null.json", text)
            self.assertIn("trunc.gz", text)
            self.assertIn("corrupt.gz", text)
            # Good XML after the three bad files must still be processed.
            self.assertIn("2 reports, 3 findings;", text)


if __name__ == "__main__":
    unittest.main()
