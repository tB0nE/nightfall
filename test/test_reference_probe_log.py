import unittest

from run_moonlight_reference import active_probe_log


class ProbeLogTests(unittest.TestCase):
    def test_previous_normal_disconnect_is_excluded(self):
        text = ('Control stream connection failed: 4\n'
                'PACING_PROBE_CONFIG tag=current fps=120\nOutput format changed\n')
        session = active_probe_log(text, 'current')
        self.assertIn('Output format changed', session)
        self.assertNotIn('Control stream connection failed', session)

    def test_current_failure_is_preserved(self):
        text = ('PACING_PROBE_CONFIG tag=current fps=120\n'
                'Control stream connection failed: 4\n')
        self.assertIn('Control stream connection failed', active_probe_log(text, 'current'))

    def test_prefix_or_other_tag_cannot_validate_start(self):
        self.assertEqual(active_probe_log('PACING_PROBE_CONFIG tag=current-extra fps=120', 'current'), '')


if __name__ == '__main__':
    unittest.main()
