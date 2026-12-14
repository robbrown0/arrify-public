from types import SimpleNamespace
import unittest
from app.media_identity import cache_source_revision, source_revision


class CacheSourceRevisionTests(unittest.TestCase):
    def stat(self, **changes):
        return SimpleNamespace(**dict(dict(st_dev=76, st_ino=10891542, st_size=39402861,
            st_mtime_ns=1752756625000000000, st_ctime_ns=1752756625000000000), **changes))

    def test_mount_identity_changes_keep_cache_version(self):
        before, after = self.stat(), self.stat(st_dev=77, st_ino=11061496)
        self.assertNotEqual(source_revision('/music/song', before), source_revision('/music/song', after))
        self.assertEqual(cache_source_revision('/music/song', before), cache_source_revision('/music/song', after))

    def test_source_metadata_changes_invalidate_cache_version(self):
        before = cache_source_revision('/music/song', self.stat())
        for key in ('st_size', 'st_mtime_ns', 'st_ctime_ns'):
            with self.subTest(key=key):
                stat = self.stat(**{key: getattr(self.stat(), key) + 1})
                self.assertNotEqual(before, cache_source_revision('/music/song', stat))
        self.assertNotEqual(before, cache_source_revision('/music/other', self.stat()))
