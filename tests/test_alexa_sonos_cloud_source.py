"""Authenticated Alexa items inside an external Sonos cloud queue; fake LAN only."""
import copy
import hashlib
import unittest
from types import SimpleNamespace
from xml.etree import ElementTree as E

from app.alexa_sonos import SonosObserver
from app.alexa_sonos_owned import OwnedSonosQueues
from app.alexa_sonos_legacy_source import cloud_source, legacy_source, source_fingerprint
from test_alexa import Fixture, CONFIG
from test_alexa_sonos_owned import Renderer, COORDINATOR


def cloud_metadata(coordinator=COORDINATOR, generation='3691330526'):
    didl = 'urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/'
    tree = E.Element('{' + didl + '}DIDL-Lite')
    item = E.SubElement(tree, '{' + didl + '}item', id='-1', parentID='-1', restricted='true')
    E.SubElement(item, '{urn:schemas-upnp-org:metadata-1-0/upnp/}class').text = 'object.container'
    E.SubElement(item, '{' + didl + '}desc', id='cdudn',
        nameSpace='urn:schemas-rinconnetworks-com:metadata-1-0/').text = (
            'https://ab-us.ws.sonos.com/cloudqueue/householdId/Sonos_TestHousehold-123/'
            'groupId/' + coordinator + ':' + generation + '/v2.1/')
    return E.tostring(tree, encoding='unicode')


class CloudRenderer(Renderer):
    def __init__(self, uri):
        super().__init__()
        self.uri = uri
        self.cloud_source = 'x-rincon-queue:' + COORDINATOR + '#43'
        self.source = self.cloud_source
        self.cloud_metadata = cloud_metadata()
        self.queues[43] = {'owner': 'foreign-cloud', 'context': 'not-arrify-owned',
            'items': [(uri, '')], 'update': 29}
        # Both outcomes must be tested: a receiver may preserve the current
        # external cloud queue, or invalidate it when allocating a new handle.
        self.discard_unselected_on_create = False
        self.evict_cloud_on_create = False
        self.transport_status = 'OK'
        self.all_calls = []

    def call(self, address, action, values, deadline, *, queue=False):
        self.all_calls.append((action, dict(values)))
        reply = super().call(address, action, values, deadline, queue=queue)
        if action == 'GetMediaInfo':
            reply['CurrentURIMetaData'] = self.cloud_metadata if self.source == self.cloud_source else ''
        if action == 'GetTransportInfo':
            reply['CurrentTransportStatus'] = self.transport_status
        if action == 'CreateQueue' and self.evict_cloud_on_create:
            self.source, self.uri = '', ''
            self.cloud_metadata = ''
        return reply


class CloudLegacyQueueTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.library.technical = lambda tid: {'duration': 60}
        self.first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer = CloudRenderer(self.first['url'])
        self.rooms = ({'address': '192.168.1.50', 'name': 'Any room name',
                       'coordinator': COORDINATOR},)
        self.observer = SonosObserver(self.playback, CONFIG['origin'], None,
            get=self.renderer.observed, clock=lambda: self.clock,
            discovery=SimpleNamespace(snapshot=lambda: self.rooms, close=lambda: None))
        self.addCleanup(self.observer.close)
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.renderer.call,
            clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)

    def started(self):
        self.play('started', token=self.first['token'], device_id='renderer-one')

    def no_allocation(self):
        self.assertEqual(self.renderer.calls, [])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_budgets').fetchone()[0], 0)

    def assert_cancelled_after_one_create(self):
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'detached')
        calls = list(self.renderer.calls)
        self.assertEqual([action for action, _ in calls], ['CreateQueue'])
        slot = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slots').fetchone())
        self.assertEqual(slot['native'], 44)
        self.assertEqual(slot['phase'], 'creating')
        self.assertEqual(self.a.db.execute('SELECT attempts FROM alexa_sonos_slot_budgets').fetchone()[0], 1)
        for _ in range(3):
            self.bridge.tick()
        self.assertEqual(self.renderer.calls, calls)
        self.assertEqual(self.a.db.execute('SELECT attempts FROM alexa_sonos_slot_budgets').fetchone()[0], 1)

    def test_fresh_cloud_wrapped_alexa_item_moves_without_editing_foreign_queue(self):
        foreign = copy.deepcopy(self.renderer.queues[43])
        self.started()
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'active')
        self.assertGreater(route['native'], 43)
        self.assertEqual(self.renderer.queues[43], foreign)
        self.assertEqual(self.renderer.queues[0]['update'], 7)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.renderer.calls), 1)
        self.assertEqual(self.renderer.position, 12)
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertFalse(any(action in ('Browse', 'AddURI', 'RemoveAllTracks', 'RemoveTrackRange')
            and values.get('QueueID') in (0, 43) for action, values in self.renderer.all_calls))
        for _, raw in self.renderer.queues[route['native']]['items']:
            node = E.fromstring(raw).find('{*}item')
            self.assertTrue(node.findtext('{*}title'))
            self.assertTrue(node.findtext('{*}artist'))
            self.assertTrue(node.findtext('{*}albumArtURI'))
            self.assertEqual(node.find('{*}res').get('duration'), '0:01:00')

    def test_foreign_descriptor_cannot_allocate(self):
        self.renderer.cloud_metadata = self.renderer.cloud_metadata.replace('ab-us.ws.sonos.com', 'foreign.example.com')
        self.started(); self.bridge.tick()
        self.no_allocation()

    def test_descriptor_for_another_coordinator_cannot_allocate(self):
        self.renderer.cloud_metadata = cloud_metadata('RINCON_AABBCCDDEEFF01400')
        self.started(); self.bridge.tick()
        self.no_allocation()

    def test_selected_source_for_another_coordinator_cannot_allocate(self):
        self.renderer.source = self.renderer.cloud_source = 'x-rincon-queue:RINCON_AABBCCDDEEFF01400#43'
        self.started(); self.bridge.tick()
        self.no_allocation()

    def test_stale_play_without_a_recent_started_event_cannot_allocate(self):
        self.clock += 31
        self.bridge.tick()
        self.no_allocation()
        self.assertEqual(self.bridge.load_routes(), [])

    def test_stale_started_event_cannot_allocate(self):
        self.started(); self.clock += 31
        self.bridge.tick()
        self.no_allocation()
        self.assertEqual(self.bridge.load_routes(), [])

    def test_historical_paused_cloud_source_is_not_adopted_on_startup(self):
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 31
        self.bridge.tick()
        self.no_allocation()
        self.assertEqual(self.bridge.load_routes(), [])

    def test_ambiguous_copied_signed_item_never_chooses_a_receiver(self):
        self.rooms += ({'address': '192.168.1.51', 'name': 'Another room',
                        'coordinator': 'RINCON_AABBCCDDEEFF01400'},)
        self.started(); self.bridge.tick()
        self.no_allocation()
        self.assertEqual(self.bridge.load_routes(), [])

    def test_old_item_after_a_new_selection_cannot_allocate(self):
        self.play('play', kind='song', query='Other song')
        self.bridge.tick()
        self.no_allocation()
        self.assertEqual(self.bridge.load_routes(), [])

    def test_revoked_family_cannot_allocate(self):
        self.started()
        self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
        self.bridge.tick()
        self.no_allocation()
        self.assertEqual(self.bridge.load_routes(), [])

    def test_error_transport_cannot_allocate(self):
        self.renderer.transport_status = 'ERROR_OCCURRED'
        self.started(); self.bridge.tick()
        self.no_allocation()

    def test_create_that_evicts_external_source_retains_ack_and_spent_budget(self):
        self.renderer.evict_cloud_on_create = True
        self.started()
        self.assert_cancelled_after_one_create()

    def test_cloud_context_change_inside_create_cancels_without_normalizing_proof(self):
        self.started()
        def changed(action, values):
            if action == 'CreateQueue':
                self.renderer.cloud_metadata = cloud_metadata(generation='3691330527')
        self.renderer.before = changed
        self.assert_cancelled_after_one_create()

    def test_current_ordinal_change_with_identical_uri_inside_create_cancels(self):
        self.started()
        def changed(action, values):
            if action == 'CreateQueue':
                self.renderer.current = 2
        self.renderer.before = changed
        self.assert_cancelled_after_one_create()

    def test_lost_create_reply_and_changed_context_never_fund_another_allocation(self):
        self.started()
        self.renderer.lose = 'CreateQueue'
        def changed(action, values):
            if action == 'CreateQueue':
                self.renderer.cloud_metadata = cloud_metadata(generation='3691330527')
        self.renderer.before = changed
        self.bridge.tick()
        slot = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slots').fetchone())
        self.assertEqual(slot['phase'], 'creating')
        self.assertEqual(slot['native'], 0)  # The receiver's reply was not received.
        self.assertEqual(self.a.db.execute('SELECT attempts FROM alexa_sonos_slot_budgets').fetchone()[0], 1)
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        for _ in range(3):
            self.bridge.tick()
        self.assertEqual([action for action, _ in self.renderer.calls], ['CreateQueue'])

    def test_context_change_during_destination_browse_blocks_the_first_add(self):
        self.started()
        def changed(action, values):
            if action == 'Browse' and self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links').fetchone()[0]:
                self.renderer.cloud_metadata = cloud_metadata(generation='3691330527')
        self.renderer.before = changed
        self.bridge.tick()
        self.assertFalse(any(action in ('AddURI', 'SetAVTransportURI', 'Play') for action, _ in self.renderer.calls))
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')


class CloudSourceStructureTests(unittest.TestCase):
    def setUp(self):
        self.source = 'x-rincon-queue:' + COORDINATOR + '#43'
        self.metadata = cloud_metadata()

    def test_observed_descriptor_yields_only_pinned_identity_and_digest(self):
        result = cloud_source(self.source, self.metadata, COORDINATOR)
        self.assertEqual(set(result), {'coordinator', 'native', 'context_sha256'})
        self.assertEqual(result['coordinator'], COORDINATOR)
        self.assertEqual(result['native'], 43)
        self.assertEqual(len(result['context_sha256']), 64)

    def test_malformed_foreign_or_ambiguous_metadata_is_rejected(self):
        descriptor = cloud_metadata()
        root = E.fromstring(descriptor)
        root[0].append(copy.deepcopy(root[0][1]))
        other = E.fromstring(descriptor)
        other.append(copy.deepcopy(other[0]))
        malformed = [
            '', '<broken', '<!DOCTYPE x>' + descriptor, '<!ENTITY x "v">' + descriptor,
            descriptor + '\x00', descriptor.replace('object.container', '\ud800'), 'x' * 131073,
            E.tostring(root, encoding='unicode'), E.tostring(other, encoding='unicode'),
            descriptor.replace('object.container', 'object.item.audioItem.musicTrack'),
            descriptor.replace('id="cdudn"', 'id="other"'),
            descriptor.replace('urn:schemas-rinconnetworks-com:metadata-1-0/', 'urn:foreign'),
            descriptor.replace('https://ab-us.ws.sonos.com', 'http://ab-us.ws.sonos.com'),
            descriptor.replace('ab-us.ws.sonos.com', 'ab-us.ws.sonos.com.evil.example'),
            descriptor.replace('ab-us.ws.sonos.com', 'user:password@ab-us.ws.sonos.com'),
            descriptor.replace('ab-us.ws.sonos.com', 'ab-us.ws.sonos.com:444'),
            descriptor.replace('/v2.1/', '/v2.1/?token=changed'),
            descriptor.replace('/v2.1/', '/v2.1/#changed'),
            descriptor.replace('/v2.1/', '/v9.0/'),
            descriptor.replace(COORDINATOR + ':', 'RINCON_AABBCCDDEEFF01400:'),
        ]
        for metadata in malformed:
            with self.subTest(metadata=metadata[:100]):
                self.assertIsNone(cloud_source(self.source, metadata, COORDINATOR))

    def test_default_foreign_and_noncanonical_selected_queue_ids_are_rejected(self):
        for source in [self.source.rsplit('#', 1)[0] + suffix for suffix in
                       ('#0', '#01', '#-1', '#4294967296', '#43?changed=1', '')] + [
                self.source.replace(COORDINATOR, 'RINCON_AABBCCDDEEFF01400')]:
            with self.subTest(source=source):
                self.assertIsNone(cloud_source(source, self.metadata, COORDINATOR))

    def test_context_and_occurrence_are_in_the_wrapper_fingerprint(self):
        proof = {'source': self.source, 'uri': 'https://music.example.com/api/v1/alexa/audio/1.mp3?grant=g',
                 'state': 'PLAYING', 'track': 1,
                 'cloud_source': cloud_source(self.source, self.metadata, COORDINATOR)}
        changed = copy.deepcopy(proof); changed['cloud_source']['context_sha256'] = 'a' * 64
        self.assertNotEqual(source_fingerprint(proof), source_fingerprint(changed))
        self.assertNotEqual(source_fingerprint(proof), source_fingerprint(dict(proof, track=2)))
        direct = dict(proof, source=proof['uri']); direct.pop('cloud_source')
        self.assertEqual(source_fingerprint(direct), [hashlib.sha256(direct[key].encode()).hexdigest()
                                                    for key in ('source', 'uri', 'state')])

    def test_wrapper_marker_requires_matching_linked_claim_identity(self):
        proof = {'source': self.source, 'uri': 'https://music.example.com/api/v1/alexa/audio/1.mp3?grant=g',
                 'state': 'PLAYING', 'track': 1,
                 'cloud_source': cloud_source(self.source, self.metadata, COORDINATOR)}
        route = {'uid': 1, 'family': 'f', 'device': 'd', 'coordinator': COORDINATOR}
        self.assertFalse(legacy_source(route, proof))
        route['legacy_claims'] = {'u': 1, 'f': 'f', 'd': 'd'}
        self.assertTrue(legacy_source(route, proof))
        for changed in [dict(proof, track=0), dict(proof, track=True), dict(proof, cloud_source=None),
                        dict(proof, source=self.source.replace('#43', '#44'))]:
            self.assertFalse(legacy_source(route, changed))
