"""Real channel-image conversion stays public, bounded, and cache-versioned."""
import base64
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

from app.sonos_artwork import SonosArtwork, ArtworkBusy, MAX_SOURCE

WEBP = base64.b64decode('UklGRjgAAABXRUJQVlA4ICwAAACQAQCdASoQABAAAgA0JaACdLoAA5gA/vmTb/+QH/+QH/+QH/8gP+IXeyAwAA==')


class SonosArtworkTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.logo = self.root / 'the-spectrum.webp'
        self.logo.write_bytes(WEBP)
        self.art = SonosArtwork('https://music.example.com', self.root)

    def test_url_never_converts_and_public_png_reuses_the_actual_source(self):
        with patch('app.sonos_artwork.subprocess.run') as run:
            url = self.art.url('the-spectrum')
            run.assert_not_called()
        self.assertTrue(url.startswith('https://music.example.com/sonos-assets/channels/the-spectrum.png?v='))
        revision = url.split('?v=')[1]
        with patch('app.sonos_artwork.subprocess.run', wraps=__import__('subprocess').run) as run:
            first = self.art.image('the-spectrum', revision)
            self.assertEqual(first, self.art.image('the-spectrum', revision))
            self.assertEqual(run.call_count, 1)
        self.assertEqual(first[0][:8], b'\x89PNG\r\n\x1a\n')
        self.assertEqual(struct.unpack('>II', first[0][16:24]), (512, 512))
        self.assertEqual(first[1], revision)

    def test_replacing_the_local_source_changes_url_and_rejects_old_versions(self):
        before = self.art.url('the-spectrum')
        self.logo.write_bytes(WEBP + b'changed-source')
        self.assertNotEqual(before, self.art.url('the-spectrum'))
        self.assertIsNone(self.art.image('the-spectrum', before.split('?v=')[1]))

    def test_missing_invalid_oversized_traversing_and_symlinked_logos_are_not_published(self):
        for slug in ('../the-spectrum', 'the-spectrum/other', 'unknown', None):
            self.assertIsNone(self.art.url(slug))
        self.logo.write_bytes(b'not-an-image')
        self.assertIsNone(self.art.url('the-spectrum'))
        self.logo.write_bytes(WEBP + b'x' * MAX_SOURCE)
        self.assertIsNone(self.art.url('the-spectrum'))
        target = self.root / 'hidden.webp'
        target.write_bytes(WEBP)
        self.logo.unlink()
        self.logo.symlink_to(target)
        self.assertIsNone(self.art.url('the-spectrum'))
        linked_directory = self.root / 'linked'
        linked_directory.symlink_to(self.root, target_is_directory=True)
        self.assertIsNone(SonosArtwork('https://music.example.com', linked_directory).url('the-spectrum'))

    def test_busy_renderer_does_not_start_another_process_or_cache_a_fallback(self):
        self.assertTrue(self.art.renderers.acquire(blocking=False))
        self.assertTrue(self.art.renderers.acquire(blocking=False))
        try:
            with patch('app.sonos_artwork.subprocess.run') as run:
                with self.assertRaises(ArtworkBusy):
                    self.art.image('the-spectrum')
                run.assert_not_called()
            self.assertFalse(self.art.cache)
        finally:
            self.art.renderers.release()
            self.art.renderers.release()
