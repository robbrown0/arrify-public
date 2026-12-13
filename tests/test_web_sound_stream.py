"""Real browser-facing HTTP renditions, gain measurements and source preservation."""
import hashlib
from pathlib import Path
import subprocess
import threading
import unittest
from app.sound import Sound
import test_stream_grants_http as fixtures
from test_sound_render import measure


class WebSoundStreamTests(unittest.TestCase):
    setUp=fixtures.StreamGrantHTTPTests.setUp
    tearDown=fixtures.StreamGrantHTTPTests.tearDown
    call=fixtures.StreamGrantHTTPTests.call
    raw=fixtures.StreamGrantHTTPTests.raw
    cmd=fixtures.StreamGrantHTTPTests.cmd
    url=fixtures.StreamGrantHTTPTests.url

    def test_browser_normalized_streams_match_and_original_files_are_unchanged(self):
        files={}
        for tid,volume in [(1,.5),(2,2)]:
            path=Path(self.tmp.name)/f'{tid}.wav'
            subprocess.run(['ffmpeg','-v','error','-nostdin','-threads','1','-filter_threads','1',
                '-f','lavfi','-i','sine=frequency=440:sample_rate=44100:duration=3',
                '-af',f'volume={volume}','-ac','2',str(path)],check=True)
            files[tid]=path
        def source(tid):
            path=files[tid];st=path.stat()
            return {'modified_ns':st.st_mtime_ns,'size':st.st_size,'mime_type':'audio/wav'},str(path)
        self.lib.music._track_file=source
        self.lib.technical=lambda tid:{'duration':3}
        self.s.transcodes=threading.BoundedSemaphore(2)
        sound=Sound(self.tmp.name,self.lib,self.a);self.s.sound=sound
        before=self.s.listening.load(self.uid)
        try:
            for tid in files:sound.cached(tid)
            sound.jobs.join()
            levels=[]
            for tid,path in files.items():
                original=hashlib.sha256(path.read_bytes()).digest()
                status,body,headers=self.raw(self.url(tid,profile='original',level='track'))
                self.assertEqual(status,200)
                self.assertEqual(headers['Content-Type'],'audio/flac')
                self.assertEqual(headers['X-Arrify-Leveling'],'ready')
                result=Path(self.tmp.name)/f'{tid}-normalized.flac';result.write_bytes(body)
                measured=measure(result);levels.append(float(measured['input_i']))
                self.assertLessEqual(float(measured['input_tp']),-1)
                self.assertEqual(hashlib.sha256(path.read_bytes()).digest(),original)
            self.assertLess(abs(levels[0]-levels[1]),.2)
            self.assertTrue(all(abs(value+16)<.2 for value in levels))
            self.assertEqual(self.s.listening.load(self.uid),before)
        finally:sound.db.close()
