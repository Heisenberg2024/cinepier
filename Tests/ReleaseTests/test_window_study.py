"""Exercise failure paths without relying on display hardware."""
from pathlib import Path
import runpy
import unittest

study = runpy.run_path(str(Path(__file__).resolve().parents[2] / "script" / "test-window-soak.py"))


class StudyTests(unittest.TestCase):
    def good(self, count=12):
        return [dict(t=str(i), sample=str(i), media=str(i), sec="1", seen=str(i), visible="true", external="true",
                     source="3840x2160", errors="0", uploadBytes="0", poolDrops="0", present="120",
                     real="60", generated="60", hz="180", physical="1024", metal="460", av="-0.24",
                     failed="0", dec="0", out="2") for i in range(1, count + 1)]

    def test_rejects_coverage_gaps_and_invalid_samples(self):
        study["check"](self.good(), 12)
        for key, bad in [("sec", "0.02"), ("sec", "nan"), ("generated", "-1"), ("real", "61"),
                         ("av", "105"), ("av", "inf"), ("failed", "1"), ("external", "false")]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                rows = self.good()
                rows[2][key] = bad
                study["check"](rows, 12)

    def test_no_visibility_or_timeline_holes_and_no_invalid_refresh_rates(self):
        for clock in ("t", "sample", "media"):
            for gap in (5, -2, float("nan")):
                rows = self.good()
                for record in rows[4:]:
                    record[clock] = str(float(record[clock]) + gap)
                with self.subTest(clock=clock, gap=gap), self.assertRaises(ValueError):
                    study["check"](rows, 12)
        rows = self.good()
        for row in rows:
            row["generated"] = "0"
        for rate in ("0", "60"):
            rows[4]["hz"] = rate
            with self.subTest(rate=rate), self.assertRaises(ValueError):
                study["check"](rows, 12)
        with self.assertRaises(ValueError):
            study["check"](self.good(), 12, hidden=True)

    def test_rejects_missing_sync_or_growing_memory(self):
        rows = self.good(1800)
        for row in rows:
            row["av"] = "N/A"
        with self.assertRaises(ValueError):
            study["check"](rows, 1800)
        rows = self.good(1800)
        for row in rows[-180:]:
            row["physical"] = "1190"
        with self.assertRaises(ValueError):
            study["check"](rows, 1800)

    def test_packaged_study_cannot_fall_back_to_development_paths(self):
        env = {"PATH": "/homebrew:/usr/bin", "SRV_PLAYBACK_PREFIX": "/build",
               "DYLD_FRAMEWORK_PATH": "/tmp/library", "DYLD_LIBRARY_PATH": "/opt/homebrew/lib",
               "SRV_LOCAL_SAMPLE": "/test/silent.mp4", "SRV_LOOP_PORT": "8080"}
        self.assertEqual(study["launch_environment"](env, False), env)
        isolated = study["launch_environment"](env, True)
        self.assertEqual(isolated, {"PATH": "/usr/bin:/bin", "SRV_LOCAL_SAMPLE": "/test/silent.mp4",
                                   "SRV_LOOP_PORT": "8080", "SRV_STUDY_PACKAGED": "1"})
        self.assertIn("SRV_PLAYBACK_PREFIX", env)

    def test_screen_blank_cannot_stand_in_for_sleep(self):
        check = study["check_transition"]
        close = dict(released="true", empty="true")
        event = dict(mode="wake", newSurface="true", sameLoad="true", slept="5.71", resumed="true")
        check("wake", event, close)
        for changed in ({"slept": "0.0"}, {"slept": "nan"}, {"mode": "restore"}, {"sameLoad": "false"},
                        {"newSurface": "false"}, {"resumed": "false"}):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                check("wake", {**event, **changed}, close)
        with self.assertRaises(ValueError):
            check("wake", None, close)
        with self.assertRaises(ValueError):
            check(None, None, {**close, "released": "false"})


if __name__ == "__main__":
    unittest.main()
