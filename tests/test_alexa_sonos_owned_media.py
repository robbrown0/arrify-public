"""Stable owned-Sonos grants require retained occurrences and a current lease."""
import json
from urllib.parse import parse_qs, urlsplit
from unittest.mock import patch
from app import alexa_sonos_owned_media as owned
from app.native_auth import NativeSessions
from app.speaker_queues import SpeakerQueues, SpeakerQueueError, QUEUE_SECONDS
from test_alexa import Fixture


class OwnedSonosMediaTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.user = self.auth.identity(self.tokens['access_token'])
        self.leases = {}
        self.media = owned.OwnedSonosMedia(self.s, self.auth, lease=self.lease, now=lambda: self.clock,
            channel_track=lambda slug, history: history[-1] % 3 + 1 if history else 1)
        self.queue, self.items = self.create()

    def create(self, user=None, *, request='owned-selection', channel=None):
        user = self.user if user is None else user
        queue = self.media.create(user, [1] if channel else [1, 2, 1], label='Selection',
                                  request=request, content_id=request, channel=channel)
        items = self.media.window(user, queue, upcoming=2)['items']
        self.leases[queue] = {'family': user['family'], 'fresh': True, 'epoch': 'generation-' + queue,
                              'retained': {item['occurrence'] for item in items}, 'active': True}
        return queue, items

    def lease(self, user, queue, occurrence, *, fresh):
        lease = self.leases.get(queue)
        if (not lease or lease['family'] != user['family'] or not lease['active']
                or fresh and not lease['fresh']
                or occurrence is not None and occurrence not in lease['retained']):
            raise PermissionError('Private lease details must not escape.')
        return {'device': 'opaque-alexa-device', 'coordinator': 'RINCON_123456789ABC',
                'epoch': lease['epoch'], 'observed_at': self.clock}

    @staticmethod
    def token(url):
        return parse_qs(urlsplit(url).query)['grant'][0]

    def url(self, item=None, role='audio'):
        item = self.items[0] if item is None else item
        return self.media.media_url(self.user, self.queue, item['occurrence'], role)

    def test_opaque_grant_is_stable_across_restart_and_renew_without_play_history(self):
        first = self.url()
        token = self.token(first)
        self.assertRegex(token, r'^[A-Za-z0-9_-]{43}$')
        self.assertEqual(urlsplit(first).path, '/api/v1/alexa/sonos/audio/1.mp3')
        self.clock += owned.MEDIA_SECONDS + 1
        with self.assertRaises(PermissionError):
            self.media.stream_identity(token, 1, 'audio')
        self.media.renew(self.user, self.queue)
        self.assertEqual(self.media.stream_identity(token, 1, 'audio'), self.user)
        restarted = owned.OwnedSonosMedia(self.s, self.auth, lease=self.lease, now=lambda: self.clock)
        self.assertEqual(restarted.media_url(self.user, self.queue, self.items[0]['occurrence'], 'audio'), first)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_playback').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM player').fetchone()[0], 0)

    def test_claims_expose_exact_scope_plus_lease_details_without_renewing_expiry(self):
        token = self.token(self.url())
        media_before = self.a.db.execute('SELECT expires FROM alexa_sonos_media_links').fetchone()[0]
        queue_before = self.a.db.execute('SELECT expires FROM speaker_queues WHERE id=?', (self.queue,)).fetchone()[0]
        self.clock += 20
        claims = self.media.claims(token, 1, 'audio')
        self.assertEqual({key: claims[key] for key in ('u', 'f', 'q', 'i', 't', 'role')},
                         {'u': self.uid, 'f': self.user['family'], 'q': self.queue,
                          'i': self.items[0]['occurrence'], 't': 1, 'role': 'audio'})
        self.assertEqual(claims['coordinator'], 'RINCON_123456789ABC')
        self.assertEqual(self.a.db.execute('SELECT expires FROM alexa_sonos_media_links').fetchone()[0], media_before)
        self.assertEqual(self.a.db.execute('SELECT expires FROM speaker_queues WHERE id=?', (self.queue,)).fetchone()[0], queue_before)

    def test_stale_identification_remains_account_fenced_and_cannot_serve_or_renew(self):
        token = self.token(self.url())
        self.clock += owned.MEDIA_SECONDS + 1
        self.leases[self.queue]['fresh'] = False
        self.assertEqual(self.media.claims(token, 1, 'audio', check_expiry=False, fresh=False)['u'], self.uid)
        for verify in (lambda: self.media.stream_identity(token, 1, 'audio'),
                       lambda: self.media.stream_identity(token, 1, 'audio', check_expiry=False),
                       lambda: self.media.renew(self.user, self.queue)):
            with self.assertRaises(PermissionError):
                verify()
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(PermissionError):
            self.media.claims(token, 1, 'audio', check_expiry=False, fresh=False)

    def test_media_url_renews_existing_record_without_changing_uri(self):
        first = self.url()
        self.clock += owned.MEDIA_SECONDS + 1
        self.assertEqual(self.url(), first)
        self.assertEqual(self.media.stream_identity(self.token(first), 1, 'audio'), self.user)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links').fetchone()[0], 1)

    def test_rows_store_only_grant_digest_and_no_urls_or_raw_grants(self):
        url = self.url()
        stored = dict(self.a.db.execute('SELECT * FROM alexa_sonos_media_links').fetchone())
        self.assertEqual(stored['digest'], self.a.digest(self.token(url)))
        self.assertNotIn(url, json.dumps(stored))
        self.assertNotIn(self.token(url), json.dumps(stored))

    def test_issuance_rejects_missing_occurrence_and_hides_lease_error_details(self):
        with self.assertRaises(SpeakerQueueError):
            self.media.media_url(self.user, self.queue, None, 'audio')
        self.leases[self.queue]['active'] = False
        with self.assertRaises(PermissionError) as raised:
            self.url()
        self.assertNotIn('Private lease details', str(raised.exception))

    def test_wrong_track_role_token_and_protocol_are_rejected(self):
        token = self.token(self.url())
        for supplied, tid, role in ((token, 2, 'audio'), (token, 1, 'artwork'), (token, True, 'audio'),
                                    (token, 1, 'video'), ('x' * 43, 1, 'audio'), (token + '.', 1, 'audio')):
            with self.subTest(tid=tid, role=role), self.assertRaises(PermissionError):
                self.media.stream_identity(supplied, tid, role)
        for protocol in ('alexa-music', 'sonos'):
            queues = SpeakerQueues(self.s, self.auth, protocol, now=lambda: self.clock)
            queue = queues.create(self.user, [1], label='Other protocol', request='other-' + protocol, content_id='other')
            occurrence = queues.window(self.user, queue)['items'][0]['occurrence']
            foreign_token = self.token(queues.media_url(self.user, queue, occurrence, 'audio'))
            with self.assertRaises(PermissionError):
                self.media.stream_identity(foreign_token, 1, 'audio')
            self.leases[queue] = dict(self.leases[self.queue], retained={occurrence})
            with self.assertRaises(PermissionError):
                self.media.media_url(self.user, queue, occurrence, 'audio')
        echo_token = self.token(self.play('play', kind='song', query='First song')['play']['url'])
        with self.assertRaises(PermissionError):
            self.media.stream_identity(echo_token, 1, 'audio')
        with self.assertRaises(PermissionError):
            self.playback.stream_identity(token, 1, 'audio')

    def test_family_and_account_cannot_issue_for_another_queue(self):
        first = self.url()
        other_tokens = self.exchange()
        other_family = self.auth.identity(other_tokens['access_token'])
        with self.assertRaises(PermissionError):
            self.media.media_url(other_family, self.queue, self.items[0]['occurrence'], 'audio')
        other_queue, other_items = self.create(other_family, request='other-family')
        other_url = self.media.media_url(other_family, other_queue, other_items[0]['occurrence'], 'audio')
        self.assertNotEqual(first, other_url)
        with self.assertRaises(PermissionError):
            self.media.media_url({'id': self.other, 'family': self.user['family']}, self.queue,
                                 self.items[0]['occurrence'], 'audio')

    def test_changed_generation_stays_invalid_even_after_pruning_all_its_links(self):
        token = self.token(self.url())
        self.leases[self.queue]['epoch'] = 'new-generation'
        with self.assertRaises(PermissionError):
            self.media.claims(token, 1, 'audio', fresh=False)
        with self.assertRaises(PermissionError):
            self.media.renew(self.user, self.queue)
        with self.a.transaction():
            self.media._prune(self.user)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links').fetchone()[0], 0)
        with self.assertRaises(PermissionError):
            self.url()

    def test_detached_queue_unretained_occurrence_closed_or_expired_queue_are_denied(self):
        token = self.token(self.url())
        self.leases[self.queue]['active'] = False
        with self.assertRaises(PermissionError):
            self.media.claims(token, 1, 'audio', check_expiry=False, fresh=False)
        self.leases[self.queue]['active'] = True
        self.leases[self.queue]['retained'].remove(self.items[0]['occurrence'])
        with self.assertRaises(PermissionError):
            self.media.stream_identity(token, 1, 'audio')
        self.leases[self.queue]['retained'].add(self.items[0]['occurrence'])
        self.media.close(self.user, self.queue)
        with self.assertRaises(PermissionError):
            self.media.claims(token, 1, 'audio', check_expiry=False, fresh=False)
        other_queue, other_items = self.create(request='queue-to-expire')
        other_token = self.token(self.media.media_url(self.user, other_queue, other_items[0]['occurrence'], 'audio'))
        self.clock += QUEUE_SECONDS + 1
        with self.assertRaises(PermissionError):
            self.media.claims(other_token, 1, 'audio')
        with self.assertRaises(PermissionError):
            self.media.stream_identity(other_token, 1, 'audio', check_expiry=False)
        self.assertEqual(self.media.claims(other_token, 1, 'audio', check_expiry=False, fresh=False)['u'], self.uid)
        self.leases[other_queue]['active'] = False
        with self.assertRaises(PermissionError):
            self.media.claims(other_token, 1, 'audio', check_expiry=False, fresh=False)
        self.leases[other_queue]['active'] = True
        self.leases[other_queue]['fresh'] = False
        with self.assertRaises(PermissionError):
            self.media.renew(self.user, other_queue)
        self.leases[other_queue]['fresh'] = True
        self.media.renew(self.user, other_queue)
        self.assertEqual(self.media.stream_identity(other_token, 1, 'audio'), self.user)

    def test_revocation_cascades_lookup_and_bindings(self):
        token = self.token(self.url())
        NativeSessions(self.a).revoke(self.uid, self.user['family'])
        with self.assertRaises(PermissionError):
            self.media.claims(token, 1, 'audio', check_expiry=False, fresh=False)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_bindings').fetchone()[0], 0)

    def test_duplicate_tracks_keep_different_occurrences_and_tokens(self):
        self.assertNotEqual(self.url(), self.url(self.items[2]))
        self.assertNotEqual(self.url(), self.url(role='artwork'))

    def test_history_eviction_cascades_media_lookup_without_creating_history(self):
        queue, items = self.create(request='channel', channel='channel-one')
        first = items[0]
        token = self.token(self.media.media_url(self.user, queue, first['occurrence'], 'audio'))
        current = items[-1]
        for _ in range(132):
            current = self.media.adjacent(self.user, queue, current['occurrence'], 1)
        with self.assertRaises(PermissionError):
            self.media.claims(token, first['track'], 'audio', check_expiry=False, fresh=False)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE queue=?', (queue,)).fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_cap_preserves_expired_retained_links_but_prunes_unretained_ones(self):
        first = self.url()
        self.clock += owned.MEDIA_SECONDS + 1
        with patch.object(owned, 'MAX_LINKS', 1):
            with self.assertRaises(SpeakerQueueError):
                self.url(self.items[1])
            self.assertEqual(self.media.claims(self.token(first), 1, 'audio', check_expiry=False, fresh=False)['u'], self.uid)
            self.leases[self.queue]['retained'].remove(self.items[0]['occurrence'])
            second = self.url(self.items[1])
            self.assertEqual(self.media.stream_identity(self.token(second), 2, 'audio'), self.user)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links').fetchone()[0], 1)

    def test_fresh_renew_updates_only_retained_entries_and_queue_expiry(self):
        first, second = self.url(), self.url(self.items[1])
        self.leases[self.queue]['retained'].remove(self.items[0]['occurrence'])
        self.clock += 200
        self.media.renew(self.user, self.queue)
        with self.assertRaises(PermissionError):
            self.media.claims(self.token(first), 1, 'audio', check_expiry=False, fresh=False)
        self.assertEqual(self.media.stream_identity(self.token(second), 2, 'audio'), self.user)
        self.assertEqual(self.a.db.execute('SELECT expires FROM speaker_queues WHERE id=?', (self.queue,)).fetchone()[0],
                         self.clock + QUEUE_SECONDS)

    def test_cap_pruning_preserves_expired_base_queue_for_fresh_recovery(self):
        first = self.url()
        other_queue, other_items = self.create(request='other-paused-queue')
        self.clock += QUEUE_SECONDS + 1
        self.media.renew(self.user, other_queue)
        with patch.object(owned, 'MAX_LINKS', 1), self.assertRaises(SpeakerQueueError):
            self.media.media_url(self.user, other_queue, other_items[0]['occurrence'], 'audio')
        self.media.renew(self.user, self.queue)
        self.assertEqual(self.media.stream_identity(self.token(first), 1, 'audio'), self.user)

    def test_retained_url_is_read_only_across_link_and_base_expiry_and_stale_lease(self):
        original = self.url()
        media_expiry = self.a.db.execute('SELECT expires FROM alexa_sonos_media_links').fetchone()[0]
        queue_expiry = self.a.db.execute('SELECT expires FROM speaker_queues WHERE id=?', (self.queue,)).fetchone()[0]
        self.clock += QUEUE_SECONDS + 1
        self.leases[self.queue]['fresh'] = False
        changes = self.a.db.total_changes
        self.assertEqual(self.media.retained_url(self.user, self.queue, self.items[0]['occurrence'], 'audio'), original)
        self.assertEqual(self.a.db.total_changes, changes)
        self.assertEqual(self.a.db.execute('SELECT expires FROM alexa_sonos_media_links').fetchone()[0], media_expiry)
        self.assertEqual(self.a.db.execute('SELECT expires FROM speaker_queues WHERE id=?', (self.queue,)).fetchone()[0], queue_expiry)
        with self.assertRaises(PermissionError):
            self.media.stream_identity(self.token(original), 1, 'audio')
        with self.assertRaises(PermissionError):
            self.media.renew(self.user, self.queue)

    def test_retained_url_cannot_issue_missing_links_or_cross_retention_and_generation(self):
        with self.assertRaises(PermissionError):
            self.media.retained_url(self.user, self.queue, self.items[0]['occurrence'], 'audio')
        self.url()
        other_family = self.auth.identity(self.exchange()['access_token'])
        with self.assertRaises(PermissionError):
            self.media.retained_url(other_family, self.queue, self.items[0]['occurrence'], 'audio')
        self.leases[self.queue]['retained'].remove(self.items[0]['occurrence'])
        with self.assertRaises(PermissionError):
            self.media.retained_url(self.user, self.queue, self.items[0]['occurrence'], 'audio')
        self.leases[self.queue]['retained'].add(self.items[0]['occurrence'])
        self.leases[self.queue]['epoch'] = 'different-generation'
        with self.assertRaises(PermissionError):
            self.media.retained_url(self.user, self.queue, self.items[0]['occurrence'], 'audio')
