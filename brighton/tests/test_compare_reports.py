import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HEADER = "seconds,cpu_ms,resident_kb,thermal,headroom,battery_tenths,battery_percent,tick_ns,ticks,ios_rate,ios_clock_hz,engine.retired,engine.virtual_time,engine.idle_ns,display.draws,display.swaps,display.swap_ns,gl.calls,engine.panel_lit"


def run(seconds, mips, idle, frames, cpu):
    rows = [HEADER]
    for second in range(seconds + 1):
        rows.append(",".join(str(value) for value in (
            second, cpu * 10 * second, 400_000, 0, -1, 330, 80, 1_000_000 * second, 60 * second, 60, 192_000_000,
            int(mips * 1e6) * second, int(192_000_000 * second * 0.9), int(idle * 1e9) * second, frames * second, frames * second, 2_000_000 * frames * second,
            5000 * second, 1)))
    return "\n".join(rows) + "\n"


class CompareTests(unittest.TestCase):
    def compare(self, before, after, *extra):
        with tempfile.TemporaryDirectory() as directory:
            paths = []
            for name, text in (("a.csv", before), ("b.csv", after)):
                paths.append(os.path.join(directory, name))
                with open(paths[-1], "w") as handle:
                    handle.write(text)
            return subprocess.run([sys.executable, os.path.join(ROOT, "scripts/compare_reports.py"), *paths, *extra],
                                  check=True, capture_output=True, text=True).stdout

    def test_headline_figures_and_verdicts(self):
        output = self.compare(run(20, 100, 0.3, 30, 90), run(20, 130, 0.2, 40, 80))
        self.assertRegex(next(row for row in output.splitlines() if row.startswith("instructions per busy second")), r"142\.86\s+162\.50\s+\+13\.7%\s+better")
        self.assertRegex(next(row for row in output.splitlines() if row.startswith("frames drawn on screen")), r"30\.00\s+40\.00\s+\+33\.3%\s+better")
        self.assertRegex(next(row for row in output.splitlines() if row.startswith("host cpu")), r"90\.00\s+80\.00\s+-11\.1%\s+better")
        self.assertRegex(next(row for row in output.splitlines() if row.startswith("ios seconds per phone second")), r"0\.90\s+0\.90")

    def test_all_lists_counters_and_only_filters_them(self):
        output = self.compare(run(10, 100, 0.3, 30, 90), run(10, 100, 0.3, 30, 90), "--all")
        self.assertIn("engine.retired", output)
        self.assertIn("gl.calls", output)
        filtered = self.compare(run(10, 100, 0.3, 30, 90), run(10, 100, 0.3, 30, 90), "--only", "gl.")
        self.assertIn("gl.calls", filtered)
        self.assertNotIn("engine.retired", filtered)

    def test_levels_compare_by_mean(self):
        output = self.compare(run(10, 100, 0.3, 30, 90), run(10, 100, 0.3, 30, 90), "--all")
        self.assertRegex(next(row for row in output.splitlines() if row.startswith("engine.panel_lit")), r"1\.0\s+1\.0.*mean")

    def test_one_sample_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "a.csv")
            with open(path, "w") as handle:
                handle.write(HEADER + "\n0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0\n")
            result = subprocess.run([sys.executable, os.path.join(ROOT, "scripts/compare_reports.py"), path, path], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("at least two samples", result.stderr)


if __name__ == "__main__":
    unittest.main()
