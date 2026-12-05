import base64
import subprocess
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
from app.activity_artwork import ActivityArtwork
from app.artwork_reads import ArtworkReads

class ActivityArtworkTests(unittest.TestCase):
    def test_cached_decoration_bounds_and_coalesces_stalled_catalog_work(self):
        release, entered = threading.Event(), threading.Event()
        calls = []
        def stalled(track_id):
            calls.append(track_id)
            if len(calls) == 2: entered.set()
            release.wait(3)
            return ('image/svg+xml', b'', 'fallback')
        catalog = SimpleNamespace(artwork_version=lambda _: 'v1', artwork=stalled)
        cache = ActivityArtwork(catalog)
        reads = ArtworkReads(workers=2, capacity=4, timeout=0)
        with patch.object(ActivityArtwork, '_workers', reads):
            try:
                for track in range(1, 40):
                    self.assertIsNone(cache.cached(track))
                self.assertTrue(entered.wait(1))
                for _ in range(20): self.assertIsNone(cache.cached(1))
                with reads.lock: self.assertEqual(len(reads.pending), 4)
                self.assertEqual(sorted(calls), [1, 2])
            finally:
                release.set(); reads.queue.join()
            self.assertEqual(sorted(calls), [1, 2, 3, 4])

    def test_cached_cover_revalidates_off_thread_and_bounds_completed_entries(self):
        clock = [0]
        cache = ActivityArtwork(object(), now=lambda: clock[0])
        cache.get = Mock(return_value='cover-a')
        reads = ArtworkReads(workers=1, capacity=4, timeout=0)
        with patch.object(ActivityArtwork, '_workers', reads):
            self.assertIsNone(cache.cached(1)); reads.queue.join()
            self.assertEqual(cache.cached(1), 'cover-a')
            self.assertEqual(cache.get.call_count, 1)
            clock[0] = 31; cache.get.return_value = 'cover-b'
            self.assertEqual(cache.cached(1), 'cover-a'); reads.queue.join()
            self.assertEqual(cache.cached(1), 'cover-b')
            self.assertEqual(cache.get.call_count, 2)
            for track in range(2, 100):
                cache.cached(track); reads.queue.join()
            self.assertEqual(len(cache.ready), 64)

    def test_optional_renderer_failure_is_cooled_down_not_returned_to_controls(self):
        cache = ActivityArtwork(object())
        cache.get = Mock(side_effect=RuntimeError('private fixture failure'))
        reads = ArtworkReads(workers=1, capacity=4, timeout=0)
        with patch.object(ActivityArtwork, '_workers', reads):
            self.assertIsNone(cache.cached(1)); reads.queue.join()
            for _ in range(10): self.assertIsNone(cache.cached(1))
            self.assertEqual(cache.get.call_count, 1)

    def test_real_encoder_bounds_caches_and_invalidates_cover(self):
        image = subprocess.run(['ffmpeg','-v','error','-f','lavfi','-i','testsrc=size=128x128','-frames:v','1','-threads','1','-f','image2pipe','-vcodec','png','pipe:1'], capture_output=True, check=True).stdout
        catalog = SimpleNamespace(artwork_version=Mock(return_value='v1'), artwork=Mock(return_value=('image/png',image,'embedded')))
        cache = ActivityArtwork(catalog)
        cover = cache.get(1)
        self.assertIsNotNone(cover)
        self.assertLessEqual(len(base64.b64decode(cover)),1400)
        self.assertEqual(cache.get(1),cover)
        self.assertEqual(catalog.artwork.call_count,1)
        catalog.artwork_version.return_value='v2';cache.get(1)
        self.assertEqual(catalog.artwork.call_count,2)
    def test_missing_cover_does_not_block_push(self):
        catalog = SimpleNamespace(artwork_version=lambda _: 'v1', artwork=lambda _: ('image/svg+xml',b'<svg/>','fallback'))
        self.assertIsNone(ActivityArtwork(catalog).get(1))
