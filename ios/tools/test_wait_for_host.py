import unittest
from wait_for_host import wait_for_host
class Clock:
 def __init__(self):self.value=0
 def now(self):return self.value
 def sleep(self,value):self.value+=value
class HostAdmissionTests(unittest.TestCase):
 def run_samples(self,values,**kw):
  c=Clock();it=iter(values);return wait_for_host(lambda:next(it),clock=c.now,sleep=c.sleep,**kw)
 def test_requires_sustained_readiness(self):
  r=self.run_samples([8,9,10]);self.assertEqual(r['consecutiveHealthy'],3);self.assertEqual(r['elapsedSeconds'],60)
 def test_busy_sample_resets_healthy_streak(self):
  r=self.run_samples([8,9,600,8,9,10]);self.assertEqual(r['elapsedSeconds'],150)
 def test_overloaded_host_fails_before_any_test_admission(self):
  with self.assertRaises(TimeoutError):self.run_samples([600]*4,timeout=90)
 def test_invalid_samples_cannot_count_as_readiness(self):
  r=self.run_samples([8,float('nan'),8,9,10]);self.assertEqual(r['elapsedSeconds'],120)
 def test_three_invalid_measurements_fail_closed(self):
  with self.assertRaises(RuntimeError):self.run_samples([float('nan')]*3)
 def test_one_low_sample_at_deadline_is_insufficient(self):
  with self.assertRaises(TimeoutError):self.run_samples([600,600,8],timeout=90)
 def test_slow_final_measurement_cannot_admit_after_deadline(self):
  c=Clock()
  def slow_sample():c.value+=31;return 8
  with self.assertRaises(TimeoutError):wait_for_host(slow_sample,clock=c.now,sleep=c.sleep,interval=1,timeout=90)
if __name__=='__main__':unittest.main()
