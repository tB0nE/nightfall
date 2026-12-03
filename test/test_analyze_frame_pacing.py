import unittest
import tempfile
from pathlib import Path
from analyze_frame_pacing import analyze, host_arrivals, native_timing, quest_runtime_timing, native_xr_timing, native_render_cost, xr_display_timing


class PacingAnalysis(unittest.TestCase):
    def test_predicted_schedule_deduplicates_queries_and_preserves_clock_epoch(self):
        base=900000000000000
        rows=[]
        for i in range(5):
            rows.extend([[8,100+i*100+j,base+i*8333333] for j in range(3)])
        # A missed prediction must be a gap, not a lower median refresh rate.
        rows.append([8,1000,base+6*8333333])
        rows.append([9,1001,8333333])
        result=xr_display_timing({'native_trace':{'rows':rows}})
        self.assertEqual(result['query_samples'],16)
        self.assertEqual(result['unique_predicted_times'],6)
        self.assertAlmostEqual(result['median_predicted_cadence_hz'],120,places=4)
        self.assertAlmostEqual(result['runtime_predicted_refresh_hz'],120,places=4)
        self.assertEqual(result['predicted_gaps_over_1_5_periods'],1)
        self.assertFalse(xr_display_timing({})['available'])
        self.assertFalse(xr_display_timing({'native_trace':{'rows':[[8,1,100],[8,2,90]]}})['available'])

    def test_native_cost_uses_only_matching_time_windows(self):
        log='100.0 1 2 I nightfall-xr : Native render timing avg over 120 frames: total=2.0ms depth=0.4ms(n=20) acquire/wait=0.1ms\n102.0 1 2 I nightfall-xr : Native render timing avg over 120 frames: total=9.0ms'
        result=native_render_cost(log,99,101)
        self.assertEqual(result['windows'],1)
        self.assertEqual(result['window_means_ms']['total']['max'],2)
        self.assertEqual(result['window_means_ms']['depth']['p50'],.4)
        self.assertFalse(native_render_cost(log,200,201)['available'])
    def capture(self, rows):
        return {'metadata': {'stream_fps': 72}, 'rows': rows}

    def test_expected_double_sampling_is_not_a_long_gap(self):
        result = analyze(self.capture([[round(i*1e6/144), 1+i//2, 1+i//2, 0] for i in range(144)]))
        self.assertGreater(result['sampled_same_frame'], 0)
        self.assertEqual(result['selected_frame_gaps_over_1_5_periods'], 0)

    def test_long_gap_and_skipped_ids_are_separate_observations(self):
        result = analyze(self.capture([[0, 1, 1, 0], [13889, 2, 2, 0], [55556, 5, 5, 3]]))
        self.assertEqual(result['selected_frame_gaps_over_2_5_periods'], 1)
        self.assertEqual(result['selected_frame_number_skips'], 2)
        self.assertEqual(result['max_decode_queue'], 3)

    def test_missing_native_ids_are_reported_as_unavailable(self):
        result = analyze(self.capture([[0, 0, 0, 0], [13889, 0, 0, 0]]))
        self.assertFalse(result['frame_ids_available'])
        self.assertIsNone(result['selected_frame_interval_ms'])

    def test_host_trace_is_scoped_to_the_client_frame_range(self):
        capture=self.capture([[0,2,2,0],[27778,4,4,0]])
        with tempfile.TemporaryDirectory() as root:
            path=Path(root)/'frames.tsv'
            path.write_text('# index\tarrival_unix_us\tbytes\tidr\n1\t0\t100\t1\n2\t13889\t100\t0\n3\t27778\t100\t0\n4\t41667\t100\t0\n5\t100000\t100\t0\n')
            result=host_arrivals(capture,path)
        self.assertEqual(result['frames'],3)
        self.assertAlmostEqual(result['fps'],72,places=2)
        self.assertEqual(result['gaps_over_1_5_periods'],0)

    def test_native_trace_matches_pts_without_mixing_clock_epochs(self):
        capture=self.capture([])
        capture['native_trace']={'rows':[[1,100000000,123],[2,101000000,123],[3,104000000,123],[5,105000000,123],[5,118000000,123],[10,119000000,123],[11,120000000,0],[11,121000000,1],[12,122000000,1]],'dropped':0}
        result=native_timing(capture)
        self.assertEqual(result['presentation_gate_watchdog_fallbacks'],1)
        self.assertEqual(result['xr_late_latch_checks'],2)
        self.assertEqual(result['xr_late_latch_attempts'],1)
        self.assertEqual(result['xr_late_latch_unavailable'],1)
        self.assertEqual(result['codec_output_to_release_ms']['p50'],1)
        self.assertEqual(result['release_call_to_texture_latch_ms']['p50'],3)
        self.assertEqual(result['texture_latch_to_first_render_post_draw_ms']['p50'],1)
        self.assertEqual(result['codec_output_to_first_render_post_draw_ms']['p50'],5)
        self.assertEqual(result['render_boundary_same_pts'],1)

    def test_missing_native_trace_does_not_claim_measurement(self):
        self.assertFalse(native_timing(self.capture([]))['available'])

    def test_latched_frame_overwritten_before_render_is_counted(self):
        capture=self.capture([])
        capture['native_trace']={'rows':[
            [3,100000000,1],[5,101000000,1],
            [3,120000000,2],[3,121000000,3],[5,122000000,3],
            [3,150000000,4],[5,151000000,4]]}
        result=native_timing(capture)
        self.assertEqual(result['latched_but_not_seen_at_render_boundary_inside_window'],1)

    def test_runtime_samples_are_time_scoped_and_stale_is_not_video_loss(self):
        log='\n'.join(['100.000 20 30 I VrApi : FPS=72/72,Prd=20ms,Stale=9,Other=0',
                       '101.000 20 30 I VrApi : FPS=120/120,Prd=20ms,Stale=0,Other=0',
                       '102.000 20 30 I VrApi : FPS=119/120,Prd=20ms,Stale=1,Other=0',
                       '103.000 20 30 I Other : FPS=1/120,Stale=99,Other=0'])
        result=quest_runtime_timing(log,100.5,103)
        self.assertEqual(result['samples'],2)
        self.assertEqual(result['requested_hz'],[120])
        self.assertEqual(result['stale_counter_sum'],1)
        self.assertFalse(quest_runtime_timing(log,200,201)['available'])

    def test_repeat_can_be_split_by_codec_output_readiness(self):
        capture=self.capture([])
        capture['native_trace']={'rows':[
            [1,100000000,1],[3,101000000,1],[5,105000000,1],
            [5,110000000,1],[1,112000000,2],[5,115000000,1],
            [3,116000000,2],[5,120000000,2]]}
        result=native_timing(capture)
        self.assertEqual(result['render_boundary_same_pts'],2)
        self.assertEqual(result['render_repeats_with_newer_codec_output_available'],1)
        self.assertEqual(result['newer_codec_output_age_at_repeated_render_ms']['p50'],3)
        self.assertEqual(result['codec_output_interval_ms']['p50'],12)

    def test_xr_layer_identity_does_not_follow_a_texture_until_copied(self):
        capture=self.capture([])
        capture['native_trace']={'rows':[
            [1,100000000,1],[3,101000000,1],[6,102000000,1],[7,103000000,1],
            [7,103100000,1],[7,103200000,1],[5,104000000,1],
            [1,110000000,2],[3,111000000,2],[7,117000000,1],[5,118000000,2],
            [6,120000000,2],[7,121000000,2],[5,122000000,2]]}
        result=native_xr_timing(capture)
        self.assertEqual(result['layer_samples'],3)
        self.assertEqual(result['layer_query_samples'],5)
        self.assertEqual(result['layer_same_pts'],1)
        self.assertEqual(result['source_unique_pts'],2)
        self.assertEqual(result['codec_output_to_first_xr_layer_ms']['max'],11)
        self.assertFalse(native_xr_timing(self.capture([]))['available'])


if __name__ == '__main__':
    unittest.main()
