import unittest
from run_windows_pacing_comparison import comparison_modes,pacing_arguments,OWNED_MODES,PACED_MODES
class ModeTests(unittest.TestCase):
    def test_xr_phase_is_counterbalanced_two_mode_comparison(self):
        self.assertEqual(comparison_modes('xr-phase',2),['feature-paced','xr-paced','xr-paced','feature-paced'])
    def test_existing_feature_pair_is_preserved(self):
        self.assertEqual(comparison_modes('feature-paced',2),['feature-immediate','feature-paced','feature-paced','feature-immediate'])
    def test_xr_clock_always_has_pacer_and_owned_poll(self):
        flags=pacing_arguments('xr-paced')
        for flag in ['--xr-owned-latch','--display-paced','--xr-release-clock']:self.assertIn(flag,flags)
        self.assertNotIn('--xr-release-clock',pacing_arguments('feature-paced'))
    def test_notification_pacing_preserves_texture_dispatch(self):
        self.assertEqual(pacing_arguments('notification-paced'),['--display-paced'])
    def test_one_slot_override_is_not_default(self):
        self.assertIn('--display-queue-capacity',pacing_arguments('display-paced-one'))
        self.assertNotIn('--display-queue-capacity',pacing_arguments('xr-paced'))
if __name__=='__main__':unittest.main()
