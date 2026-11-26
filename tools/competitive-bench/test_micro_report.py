#!/usr/bin/env python3
import importlib.util
import unittest
from pathlib import Path

path = Path(__file__).with_name("micro-report.py")
spec = importlib.util.spec_from_file_location("micro_report_tool", path)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)

HASH = "a" * 64


def record(mode, instructions, ns):
    return f"DISPATCH_BENCH name={mode} insns={instructions} ns={ns} mips=1\n"


def entries(**kwargs):
    return [
        ("tiny", f"DISPATCH_BINARY_SHA256 {HASH}\n" + "".join(
            kwargs.get(mode, record(mode, 100, 200)) for mode in tool.MODES
        )),
        ("swip", f"DISPATCH_BINARY_SHA256 {HASH}\n" + "SWIPTERM_RESULT " +
         '{"jitPrepared":false,"jitEnabled":false,"jitActive":false}\n' + "".join(
             kwargs.get(mode, record(mode, 100, 100)) for mode in tool.MODES
         )),
    ]


class MicroReportTests(unittest.TestCase):
    def test_time_ratios_and_hash_match(self):
        result = tool.analyze(entries())
        self.assertEqual(result["hash"], HASH)
        self.assertEqual(result["engines"][0]["modes"]["alu"]["relative_percent"], 0)
        self.assertEqual(result["engines"][1]["modes"]["mem"]["relative_percent"], -50)
        self.assertEqual(result["engines"][0]["modes"]["call"]["instructions"], 100)

    def test_rejects_different_hashes(self):
        valid = entries()
        valid[1] = (valid[1][0], valid[1][1].replace(HASH, "b" * 64, 1))
        with self.assertRaisesRegex(ValueError, "hashes differ"):
            tool.analyze(valid)

    def test_rejects_jit_or_missing_samples(self):
        valid = entries()
        valid[1] = (valid[1][0], valid[1][1].replace('"jitEnabled":false', '"jitEnabled":true'))
        with self.assertRaisesRegex(ValueError, "not explicitly disabled"):
            tool.analyze(valid)
        valid = entries(call="")
        with self.assertRaisesRegex(ValueError, "missing call samples"):
            tool.analyze(valid)

    def test_rejects_instruction_mismatch_and_missing_hash(self):
        variant = entries()
        variant[0] = (variant[0][0], variant[0][1].replace("insns=100 ns=200", "insns=101 ns=200", 1))
        with self.assertRaisesRegex(ValueError, "different instruction counts"):
            tool.analyze([variant[0], ("swip", variant[1][1])])
        with self.assertRaisesRegex(ValueError, "missing shared ELF hash"):
            tool.analyze([("tiny", ""), ("swip", "")])


if __name__ == "__main__":
    unittest.main()
