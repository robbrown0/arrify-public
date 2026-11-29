import base64
import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest
import zlib
from unittest.mock import patch
from types import SimpleNamespace

from app.branding import Branding, PNG
from app import server
import test_party_http as fixtures


def png(width=64, height=32, transparent=False):
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    pixel = b'\x10\x90\x60\0' if transparent else b'\x10\x90\x60'
    return PNG + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 6 if transparent else 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress((b'\0' + pixel * width) * height)) + chunk(b'IEND', b'')


class BrandingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name); self.default = self.root/'default.png'; self.default.write_bytes(png())
        self.brand = Branding(self.root, self.default)

    def test_normalized_upload_survives_restart_and_reset_restores_default(self):
        before = self.brand.status()
        after = self.brand.update({'admin': True}, {'action': 'upload', 'image': base64.b64encode(png()).decode()})
        self.assertTrue(after['custom']); self.assertNotEqual(after['revision'], before['revision'])
        self.assertEqual(struct.unpack('>II', self.brand.image()[16:24]), (512, 512))
        self.assertEqual(Branding(self.root, self.default).status(), after)
        self.assertEqual(self.brand.update({'admin': True}, {'action': 'reset'}), before)

    def test_non_admin_cannot_upload_or_reset(self):
        for action in ('upload', 'reset'):
            with self.assertRaises(PermissionError): self.brand.update({'admin': False}, {'action': action})

    def test_invalid_or_oversized_images_do_not_replace_existing_icon(self):
        original = self.brand.image()
        invalid = [b'<svg onload="alert(1)"/>', PNG+b'x'*40, png()[:30], png(2049, 32)]
        for image in invalid:
            with self.assertRaises(ValueError):
                self.brand.update({'admin': True}, {'action': 'upload', 'image': base64.b64encode(image).decode()})
        with self.assertRaises(ValueError): self.brand.update({'admin': True}, {'action': 'upload', 'image': '!'*100})
        with self.assertRaises(ValueError): self.brand.update({'admin': True}, {'action': 'upload', 'image': 'a'*1400000})
        self.assertEqual(self.brand.image(), original)

    def test_decoder_failure_preserves_previous_image(self):
        original = self.brand.image()
        with patch('app.branding.subprocess.run', side_effect=OSError('unavailable')):
            with self.assertRaises(ValueError): self.brand.update({'admin': True}, {'action':'upload','image':base64.b64encode(png()).decode()})
        self.assertEqual(self.brand.image(), original)


class BrandingHTTPTests(unittest.TestCase):
    tearDown = fixtures.PartyHTTPTests.tearDown
    call = fixtures.PartyHTTPTests.call
    def setUp(self):
        fixtures.PartyHTTPTests.setUp(self)
        self.s.branding = Branding(self.tmp.name, server.WEB/'assets/icon-512.png')
        self.csrf = self.a.csrf(self.session)

    def test_public_branding_and_admin_csrf_boundary(self):
        status, raw, _ = self.call('/api/v1/branding'); self.assertEqual(status, 200)
        uri = json.loads(raw)['icon_url']
        status, image, headers = self.call(uri); self.assertEqual(status, 200)
        self.assertTrue(image.startswith(PNG)); self.assertEqual(headers['Content-Type'], 'image/png')
        self.assertEqual(self.call('/api/v1/admin/branding', {'action':'reset'})[0], 403)
        self.assertEqual(self.call('/api/v1/admin/branding', {'action':'reset'}, self.hostcookie, self.csrf)[0], 403)
        self.a.approve('partyhost', admin=True)
        self.assertEqual(self.call('/api/v1/admin/branding', {'action':'reset'}, self.hostcookie, 'bad')[0], 403)
        self.assertEqual(self.call('/api/v1/admin/branding', {'action':'reset'}, self.hostcookie, self.csrf, origin='https://other.invalid')[0], 403)
        self.assertEqual(self.call('/api/v1/admin/branding', {'action':'reset'}, self.hostcookie, self.csrf)[0], 200)

    def missing_cover(self, source='fallback'):
        self.lib.music = SimpleNamespace(artwork=lambda _: ('image/svg+xml', b'unused', source))
        self.lib.supplemental_artwork = lambda *args, **kwargs: None
        self.lib.related_artwork = lambda _: None

    def test_missing_album_cover_uses_live_branding_after_upload_and_reset(self):
        self.missing_cover()
        default = self.s.branding.image()
        status, image, headers = self.call('/api/v1/artwork/1', cookie=self.hostcookie)
        self.assertEqual(status, 200)
        self.assertEqual(hashlib.sha256(image).digest(), hashlib.sha256(default).digest())
        self.assertEqual(headers['Cache-Control'], 'private, no-store')
        self.a.approve('partyhost', admin=True)
        code, _, _ = self.call('/api/v1/admin/branding', {
            'action':'upload', 'image':base64.b64encode(png(64, 64, transparent=True)).decode()
        }, self.hostcookie, self.csrf)
        self.assertEqual(code, 200)
        custom = self.s.branding.image()
        self.assertNotEqual(custom, default)
        self.assertEqual(custom[25], 6, 'The uploaded PNG must retain an alpha channel')
        status, image, headers = self.call('/api/v1/artwork/1', cookie=self.hostcookie)
        self.assertEqual(status, 200)
        self.assertEqual(hashlib.sha256(image).digest(), hashlib.sha256(custom).digest())
        self.assertEqual(headers['Content-Type'], 'image/png')
        self.assertEqual(headers['Cache-Control'], 'private, no-store')
        self.assertEqual(self.call('/api/v1/admin/branding', {'action':'reset'}, self.hostcookie, self.csrf)[0], 200)
        status, image, _ = self.call('/api/v1/artwork/1', cookie=self.hostcookie)
        self.assertEqual(status, 200)
        self.assertEqual(hashlib.sha256(image).digest(), hashlib.sha256(default).digest())

    def test_real_album_covers_remain_ahead_of_server_branding(self):
        self.missing_cover()
        for source in ['confirmed', 'embedded', 'folder']:
            with self.subTest(source=source):
                self.lib.music.artwork = lambda _, source=source: ('image/jpeg', b'album-cover', source)
                status, image, headers = self.call('/api/v1/artwork/1', cookie=self.hostcookie)
                self.assertEqual((status, image), (200, b'album-cover'))
                self.assertEqual(headers['Content-Type'], 'image/jpeg')
                self.assertEqual(headers['Cache-Control'], 'private, max-age=300')
        self.missing_cover()
        self.lib.related_artwork = lambda _: ('image/jpeg', b'related-cover')
        self.assertEqual(self.call('/api/v1/artwork/1', cookie=self.hostcookie)[:2], (200, b'related-cover'))

    def test_native_missing_covers_reference_one_versioned_server_icon(self):
        self.missing_cover()
        for track in [1, 2, 3]:
            status, raw, headers = self.call('/api/v1/artwork/' + str(track) + '?placeholder=reference', cookie=self.hostcookie)
            self.assertEqual(status, 200)
            self.assertEqual(headers['Content-Type'], 'application/json')
            self.assertEqual(json.loads(raw), {'branding':self.s.branding.status()})
            self.assertLess(len(raw), 200, 'Missing covers send only a reference, never another logo image')
        self.lib.music.artwork = lambda _: ('image/jpeg', b'real-album-cover', 'embedded')
        self.assertEqual(self.call('/api/v1/artwork/1?placeholder=reference', cookie=self.hostcookie)[:2], (200, b'real-album-cover'))

    def test_temporary_artwork_outage_does_not_save_branding_as_album_art(self):
        self.missing_cover('deferred')
        status, image, headers = self.call('/api/v1/artwork/1', cookie=self.hostcookie)
        self.assertEqual((status, image), (204, b''))
        self.assertEqual(headers['Cache-Control'], 'private, no-store')
