import unittest
from analyze_frame_phase import analyse, fit_clock, period_search, circular_drift


class PhaseAnalysis(unittest.TestCase):
    def test_circular_drift_survives_wraps_and_short_missing_windows(self):
        points=[(i,(.8-.025*i)%1,1) for i in range(180) if not 60<=i<66]
        result=circular_drift(points)
        self.assertAlmostEqual(result['phase_cycles_per_second'],-.025)
        self.assertAlmostEqual(result['candidate_period_s'],40)
        self.assertAlmostEqual(result['observed_phase_cycles'],-4.475)
        self.assertIsNone(circular_drift([]))
    def test_endpoint_rate_does_not_add_a_frame_per_window(self):
        stamps=[round(i*1e9/120) for i in range(2401)]
        result=fit_clock(stamps)
        self.assertAlmostEqual(result['endpoint_hz'],120,places=5)
        self.assertAlmostEqual(result['fit_hz'],120,places=5)
        self.assertAlmostEqual(len(stamps)/20,120.05)

    def test_synthetic_drift_and_jitter_have_phase_dependent_misses(self):
        import bisect
        origin=10**14
        outputs=[origin+round(i*1e9/120.05+(600000 if i%2 else -600000)) for i in range(7800)]
        rows=[[1,t,i+1] for i,t in enumerate(outputs)]
        for frame in range(1,7800):
            tick=origin+round(frame*1e9/120)
            selected=bisect.bisect_right(outputs,tick-3000000)
            if selected:
                rows.extend([[7,tick-200000,selected],[7,tick-100000,selected],[5,tick,selected]])
        result,_=analyse({'metadata':{'stream_fps':120},'native_trace':{'rows':rows}})
        self.assertTrue(result['available'])
        self.assertAlmostEqual(result['codec_clock']['fit_hz'],120.05,places=3)
        self.assertAlmostEqual(result['render_clock_proxy']['fit_hz'],120,places=3)
        bins=result['phase_bins_output_not_seen']
        total=sum(b['not_seen'] for b in bins)
        peak=max(sum(bins[(i+j)%len(bins)]['not_seen'] for j in range(3)) for i in range(len(bins)))
        self.assertGreater(total,0)
        self.assertGreater(peak/total,.7)

    def test_period_search_is_exploratory_and_rejects_short_records(self):
        import math
        self.assertIsNone(period_search([(i,0) for i in range(20)]))
        result=period_search([(i,.1+.05*math.sin(2*math.pi*i/20)) for i in range(100)])
        self.assertAlmostEqual(result['period_s'],20,delta=.3)
        self.assertGreater(result['explained_fraction'],.95)

    def test_absent_trace_is_not_evidence(self):
        self.assertFalse(analyse({})[0]['available'])


if __name__=='__main__':unittest.main()
