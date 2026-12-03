import unittest

from replay_moonlight_balanced import balanced_releases, selections


class MoonlightReferenceTests(unittest.TestCase):
    def test_one_slot_mode_keeps_only_latest_waiting_output(self):
        releases, drops = balanced_releases([(0, 10), (1, 11), (2, 12)], [3, 13], 10, capacity=1)
        self.assertEqual(releases, [(3, 12)])
        self.assertEqual(drops, 2)

    def test_single_frame_does_not_need_two_frame_priming(self):
        releases, drops = balanced_releases([(2, 10)], [3], 10)
        self.assertEqual(releases, [(3, 10)])
        self.assertEqual(drops, 0)

    def test_empty_tick_cannot_admit_a_later_arrival(self):
        releases, _ = balanced_releases([(6, 10)], [5, 15], 10)
        self.assertEqual(releases, [(15, 10)])

    def test_producer_drops_oldest_and_keeps_two_even_across_stalls(self):
        releases, drops = balanced_releases([(i, i) for i in range(10)], [10, 20], 10)
        self.assertEqual(releases, [(10, 8), (20, 9)])
        self.assertEqual(drops, 8)

    def test_callback_jitter_guard_does_not_release_twice_too_soon(self):
        releases, _ = balanced_releases([(0, 1), (1, 2)], [2, 3, 12], 10)
        self.assertEqual(releases, [(2, 1), (12, 2)])

    def test_fifo_absorbs_alternating_jitter_instead_of_skipping_latest(self):
        period = 10_000_000
        outputs = [(i * period + (3_000_000 if i % 2 else -3_000_000), i) for i in range(100)]
        ticks = [i * period for i in range(1, 100)]
        released, _ = balanced_releases(outputs, ticks, period)
        immediate = selections(outputs, outputs, ticks, 0, period)
        paced = selections(outputs, released, ticks, 0, period)
        self.assertGreater(immediate['repeat_pct'], 40)
        self.assertEqual(paced['repeats'], 0)


if __name__ == '__main__':
    unittest.main()
