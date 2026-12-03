import unittest
from replay_presentation_buffer import replay


class BufferReplay(unittest.TestCase):
    def test_fifo_absorbs_alternating_jitter_with_bounded_age(self):
        period=10_000_000
        outputs=[(i*period+(3_000_000 if i%2 else -3_000_000),i) for i in range(100)]
        ticks=[i*period for i in range(1,100)]
        latest=replay(outputs,ticks,'latest',period)
        delayed=replay(outputs,ticks,'delayed-latest',period)
        fifo=replay(outputs,ticks,'fifo2',period)
        self.assertGreater(latest['repeat_pct'],40)
        self.assertGreater(delayed['repeat_pct'],40)
        self.assertEqual(fifo['repeated_identity'],0)
        self.assertLessEqual(fifo['first_selection_age_ms']['max'],20)

    def test_stall_recovery_does_not_accumulate_unbounded_latency(self):
        period=10_000_000
        outputs=[(i*period,i) for i in range(200)]
        ticks=[i*period for i in list(range(1,30))+list(range(100,200))]
        fifo=replay(outputs,ticks,'fifo2',period)
        self.assertGreater(fifo['capacity_drops'],0)
        self.assertLessEqual(fifo['first_selection_age_ms']['max'],20)


if __name__=='__main__':unittest.main()
