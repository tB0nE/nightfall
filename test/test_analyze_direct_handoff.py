import unittest

from analyze_direct_handoff import analyze, owned_repeat_readiness


class HandoffTests(unittest.TestCase):
    def test_repeat_then_two_latches_is_overwrite_not_stale_copy(self):
        result = analyze([[3, 10, 1], [6, 20, 1], [1, 25, 2],
                          [6, 30, 1], [3, 35, 2], [3, 38, 3], [6, 40, 3]])
        self.assertEqual(result['repeated_copy_sources'], 1)
        self.assertEqual(result['latch_changes_between_copies'], {0: 1, 2: 1})
        self.assertEqual(result['copies_not_using_latest_latched_identity'], 0)
        self.assertEqual(result['intermediate_latched_images_overwritten_between_copies'], 1)
        self.assertEqual(result['repeated_copies_with_newer_codec_output'], 1)

    def test_duplicate_latch_calls_are_not_new_frames(self):
        result = analyze([[3, 10, 1], [6, 20, 1], [3, 22, 1],
                          [3, 25, 2], [3, 26, 2], [6, 30, 2]])
        self.assertEqual(result['latch_changes_between_copies'], {1: 1})
        self.assertEqual(result['intermediate_latched_images_overwritten_between_copies'], 0)

    def test_actually_stale_copy_is_distinguished(self):
        result = analyze([[3, 10, 1], [6, 20, 1], [3, 25, 2], [6, 30, 1]])
        self.assertEqual(result['copies_not_using_latest_latched_identity'], 1)

    def test_output_arriving_during_poll_is_not_ready_before_poll(self):
        rows = [[1, 1, 1], [11, 5, 1], [6, 8, 1],
                [11, 15, 1], [1, 16, 2], [6, 18, 1]]
        result = owned_repeat_readiness(rows)
        self.assertEqual(result['repeat_categories'], {'newer_output_after_poll_started': 1})

    def test_output_before_poll_is_separately_measured(self):
        rows = [[1, 1, 1], [11, 5, 1], [6, 8, 1],
                [1, 14, 2], [11, 15, 1], [6, 18, 1]]
        rows = [[stage, stamp * 1_000_000, value] for stage, stamp, value in rows]
        result = owned_repeat_readiness(rows)
        self.assertEqual(result['repeat_categories'], {'newer_output_before_poll_started': 1})
        self.assertEqual(result['newer_output_age_before_poll_ms']['max'], 1.0)

    def test_no_new_decoded_output_is_not_a_latch_failure(self):
        rows = [[1, 1, 1], [11, 5, 1], [6, 8, 1], [11, 15, 1], [6, 18, 1]]
        result = owned_repeat_readiness(rows)
        self.assertEqual(result['repeat_categories'], {'no_newer_output_by_copy': 1})


if __name__ == '__main__':
    unittest.main()
