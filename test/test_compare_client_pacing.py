import json
from pathlib import Path
import tempfile
import unittest
from compare_client_pacing import extract, require_eligible

class ComparisonTests(unittest.TestCase):
    def capture(self, repeats=False):
        rows=[]
        for i in range(24):
            t=1000000000+i*10000000
            pts=100+i//2 if repeats else 100+i
            if not repeats or i%2==0:
                rows += [[1,t,pts],[2,t+100000,pts],[3,t+200000,pts]]
            rows += [[8,t+300000,9000000000+i*10000000],[9,t+300000,10000000],
                     [7,t+400000,pts],[7,t+450000,pts],[5,t+500000,pts]]
        return {'metadata':{'stream_fps':100,'display_hz':100},'native_trace':{'rows':rows,'dropped':0}}
    def result(self,data):
        with tempfile.TemporaryDirectory() as root:
            path=Path(root)/'capture.json';path.write_text(json.dumps(data));return extract(path)[0]
    def test_multiple_layer_queries_are_one_frame(self):
        r=self.result(self.capture());self.assertEqual(r['xr_video_samples'],24)
        self.assertEqual(r['repeated_video_images'],0);self.assertEqual(r['outputs_not_submitted'],0)
        self.assertAlmostEqual(r['distributions']['codec_output_to_xr_submission_ms']['p50'],.45)
        self.assertTrue(r['matched_rates_verified'])
    def test_expected_half_rate_repeats_are_not_missing_outputs(self):
        r=self.result(self.capture(True));self.assertEqual(r['repeated_video_images'],12)
        self.assertEqual(r['outputs_not_submitted'],0);self.assertFalse(r['matched_rates_verified'])
    def test_unresolved_identities_invalidate_trace(self):
        data=self.capture();data['native_trace']['rows'].append([98,1100000000,123])
        self.assertFalse(self.result(data)['valid'])
    def test_overflow_invalidates_trace(self):
        data=self.capture();data['native_trace']['dropped']=1
        self.assertFalse(self.result(data)['valid'])
    def test_exclusive_latch_is_not_pooled_with_normal_frames(self):
        data=self.capture();data['metadata']['xr_owned_latch']=True
        self.assertEqual(self.result(data)['metadata']['frame_pacing'],'xr-owned')
    def test_display_pacing_is_separate_from_owned_unbuffered(self):
        data=self.capture();data['metadata'].update(xr_owned_latch=True,display_paced=True)
        self.assertEqual(self.result(data)['metadata']['frame_pacing'],'display-paced')
    def test_xr_clock_is_not_pooled_with_choreographer(self):
        data=self.capture();data['metadata'].update(xr_owned_latch=True,display_paced=True,display_queue_capacity=2,display_release_clock=1)
        self.assertEqual(self.result(data)['metadata']['frame_pacing'],'display-paced-xr')
    def test_notification_pacing_is_not_pooled_with_exclusive_latch(self):
        data=self.capture();data['metadata'].update(xr_owned_latch=False,display_paced=True,display_queue_capacity=2)
        self.assertEqual(self.result(data)['metadata']['frame_pacing'],'display-paced-notifications')
    def test_one_slot_is_not_pooled_with_balanced(self):
        data=self.capture();data['metadata'].update(xr_owned_latch=True,display_paced=True,display_queue_capacity=1)
        self.assertEqual(self.result(data)['metadata']['frame_pacing'],'display-paced-one')
    def test_rate_mismatch_requires_explicit_diagnostic_override(self):
        result=self.result(self.capture(True))
        with self.assertRaises(ValueError):require_eligible(result)
        require_eligible(result,allow_unmatched=True)
    def test_corrupt_identities_cannot_be_overridden(self):
        data=self.capture();data['native_trace']['dropped']=1
        with self.assertRaises(ValueError):require_eligible(self.result(data),allow_unmatched=True)

if __name__=='__main__':unittest.main()
