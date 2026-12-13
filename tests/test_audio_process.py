import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from app.audio_process import run_audio


class AudioProcessTests(unittest.TestCase):
    def test_advancing_media_has_no_total_duration_cutoff(self):
        script='import time\nfor n in range(8):\n print("out_time_us="+str(n),flush=True);time.sleep(.08)\n'
        self.assertEqual(run_audio([sys.executable,'-c',script],idle_timeout=.3).returncode,0)

    def test_stalled_conversion_is_killed_including_after_output_pipes_close(self):
        for script in ['import time;time.sleep(10)', 'import os,time;os.close(1);os.close(2);time.sleep(10)']:
            with self.subTest(script=script),self.assertRaises(subprocess.TimeoutExpired):
                run_audio([sys.executable,'-c',script],idle_timeout=.2)

    def test_faststart_output_writes_count_as_progress(self):
        with tempfile.TemporaryDirectory() as directory:
            output=Path(directory)/'output'
            script='import pathlib,time,sys\np=pathlib.Path(sys.argv[1])\nfor n in range(8):\n p.write_bytes(bytes(n+1));time.sleep(.08)\n'
            run_audio([sys.executable,'-c',script,str(output)],output=output,idle_timeout=.3)
            self.assertEqual(output.stat().st_size,8)

    def test_diagnostics_are_bounded_and_nonzero_exit_is_not_success(self):
        with self.assertRaises(subprocess.CalledProcessError) as error:
            run_audio([sys.executable,'-c','import sys;sys.stderr.write("x"*300000);sys.exit(3)'])
        self.assertEqual(error.exception.returncode,3)
        self.assertEqual(len(error.exception.stderr),131072)
