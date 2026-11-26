#!/usr/bin/env python3
import importlib.util
import unittest
from pathlib import Path

path = Path(__file__).with_name("profile-coverage.py")
spec = importlib.util.spec_from_file_location("profile_coverage_tool", path)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


REGIONS = r"""
pub const Region = struct { el: u2, words: []const u32, entries: []const u16 = &.{0} };
pub const regions = [_]Region{
    .{ .el = 0, .words = &.{ 0xaaaaaaaa, 0xbbbbbbbb }, .entries = &.{ 0 } },
    .{ .el = 0, .words = &.{ 0xaaaaaaaa, 0xbbbbbbbb, 0xcccccccc, 0xdddddddd }, .entries = &.{ 0, 2 } },
};
"""

PROFILE = """
# count EL class len pc words
2 0 u 2 deadbeef aaaaaaaa bbbbbbbb
3 0 k 4 cafebabe aaaaaaaa bbbbbbbb cccccccc dddddddd
1 0 u 1 400090 eeeeeeee
5 1 u 2 400100 aaaaaaaa bbbbbbbb
"""


class ProfileCoverageTests(unittest.TestCase):
    def test_warm_profile_matches_exact_block_words_and_el(self):
        report = tool.profile_coverage([PROFILE], REGIONS)
        self.assertEqual(report["instructions"]["total"], 27)
        self.assertEqual(report["instructions"]["matched"], 4)
        self.assertEqual(report["blocks"]["total"], 4)
        self.assertEqual(report["blocks"]["matched"], 1)
        self.assertEqual(len(tool.region_blocks(REGIONS)), 2)
        self.assertEqual(report["top_uncovered"][0]["instructions"], 12)
        self.assertEqual(report["top_uncovered"][0]["example_pc"], "cafebabe")

    def test_empty_profile_is_rejected(self):
        with self.assertRaises(ValueError):
            tool.profile_coverage([], REGIONS)
        with self.assertRaises(ValueError):
            tool.profile_coverage(["# no executed instructions\n"], REGIONS)

    def test_empty_regions_and_invalid_offsets_are_rejected(self):
        with self.assertRaises(ValueError):
            tool.region_blocks("pub const regions = [_]Region{};")
        invalid = REGIONS.replace(".entries = &.{ 0, 2 }", ".entries = &.{ 2 }")
        with self.assertRaises(ValueError):
            tool.profile_coverage([PROFILE], invalid)

    def test_truncated_or_malformed_profile_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "profile line 1"):
            tool.profile_coverage(["1 0 u 2 deadbeef aaaaaaaa\n"], REGIONS)
        with self.assertRaisesRegex(ValueError, "profile line 1"):
            tool.profile_coverage(["1 0 u 0 deadbeef\n"], REGIONS)


if __name__ == "__main__":
    unittest.main()
