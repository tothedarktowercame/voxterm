import json
import os
import tempfile
import time
import unittest

import server


class MonthlyUsageTest(unittest.TestCase):
    def test_platform_month_to_date_uses_enforcement_ledger(self):
        old_path = server.CLAUDE_PLATFORM_LEDGER
        old_limit = server.CLAUDE_PLATFORM_MONTHLY_USD
        month = "%04d-%02d" % (time.gmtime().tm_year, time.gmtime().tm_mon)
        with tempfile.TemporaryDirectory() as root:
            path = os.path.join(root, "platform.jsonl")
            with open(path, "w", encoding="utf-8") as h:
                h.write(json.dumps({"at": month + "-02T00:00:00Z", "cost-usd": 12.5}) + "\n")
                h.write("not json\n")
                h.write(json.dumps({"at": "2020-01-02T00:00:00Z", "cost-usd": 99}) + "\n")
            try:
                server.CLAUDE_PLATFORM_LEDGER = path
                server.CLAUDE_PLATFORM_MONTHLY_USD = 200.0
                got = server._usage_claude_platform()
            finally:
                server.CLAUDE_PLATFORM_LEDGER = old_path
                server.CLAUDE_PLATFORM_MONTHLY_USD = old_limit
        self.assertEqual(got["monthly_spend_usd"], 12.5)
        self.assertEqual(got["monthly_used_pct"], 6.25)
        self.assertEqual(got["monthly_receipts"], 1)

    def test_missing_ledger_is_measured_zero(self):
        old_path = server.CLAUDE_PLATFORM_LEDGER
        try:
            server.CLAUDE_PLATFORM_LEDGER = "/definitely/missing/platform.jsonl"
            got = server._usage_claude_platform()
        finally:
            server.CLAUDE_PLATFORM_LEDGER = old_path
        self.assertEqual(got["monthly_used_pct"], 0.0)
        self.assertEqual(got["monthly_receipts"], 0)

    def test_platform_resets_at_the_start_of_the_next_utc_month(self):
        got = server._usage_claude_platform()
        t = time.gmtime(got["monthly_resets_at"])
        now = time.gmtime()
        self.assertEqual((t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec), (1, 0, 0, 0))
        self.assertEqual(t.tm_mon, now.tm_mon % 12 + 1)
        self.assertGreater(got["monthly_resets_at"], time.time())
        self.assertLessEqual(got["monthly_resets_at"] - time.time(), 31 * 86400)

    def test_days_to_reset_are_derived_for_every_monthly_provider(self):
        soon = time.time() + 36 * 3600
        old = (server._usage_claude, server._usage_codex, server._usage_zai,
               server._usage_kimi, server._usage_claude_platform)
        iso = time.strftime("%Y-%m-%dT%H:%M:%S+00:00", time.gmtime(soon))
        try:
            server._usage_claude = server._usage_codex = server._usage_zai = lambda: {"error": "off"}
            server._usage_kimi = lambda: {"monthly_used_pct": 20.0, "monthly_resets_at": iso}
            server._usage_claude_platform = lambda: {"monthly_used_pct": 5.0, "monthly_resets_at": soon}
            server._usage_cache.update(at=0.0, data=None)
            got = server.collect_usage()["providers"]
        finally:
            (server._usage_claude, server._usage_codex, server._usage_zai,
             server._usage_kimi, server._usage_claude_platform) = old
            server._usage_cache.update(at=0.0, data=None)
        self.assertEqual(got["kimi"]["monthly_resets_in_days"], 1.5)
        self.assertEqual(got["claude_platform"]["monthly_resets_in_days"], 1.5)
        self.assertNotIn("monthly_resets_in_days", got["claude"])

    def test_browser_shows_days_to_reset_beside_the_monthly_figure(self):
        with open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8") as h:
            page = h.read()
        self.assertIn("p.monthly_resets_in_days", page)

    def test_browser_has_separate_monthly_row(self):
        with open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8") as h:
            page = h.read()
        self.assertIn('id="monthlyUsage"', page)
        self.assertIn("['claude_platform', 'platform'], ['kimi', 'kimi']", page)
        self.assertNotIn("['zai', 'zai'],\n                         ['kimi', 'kimi']", page)


if __name__ == "__main__":
    unittest.main()
