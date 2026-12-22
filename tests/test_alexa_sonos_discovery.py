"""Name-independent Sonos household discovery, grouping and source fencing."""
import json
from types import SimpleNamespace
import unittest
from unittest.mock import Mock
from xml.etree import ElementTree as E

from app.alexa import configuration
from app.alexa_sonos import SonosObserver
from app.alexa_sonos_discovery import SonosDiscovery, address, groups, xml, NS, SERVICE
from app.alexa_sonos_continuity import SonosContinuity
from app.alexa_sonos_control import metadata
from test_alexa import CONFIG, Fixture
from test_alexa_sonos_continuity import Renderer


def description(manufacturer='Sonos, Inc.'):
    return E.fromstring('<root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>'
        'urn:schemas-upnp-org:device:ZonePlayer:1</deviceType><manufacturer>' + manufacturer +
        '</manufacturer></device></root>')


def topology(rows):
    root = E.Element('{' + NS + '}Envelope')
    body = E.SubElement(root, '{' + NS + '}Body')
    response = E.SubElement(body, '{' + SERVICE + '}GetZoneGroupStateResponse')
    state = E.Element('ZoneGroups')
    for coordinator, members in rows:
        group = E.SubElement(state, 'ZoneGroup', {'Coordinator': coordinator})
        for uuid, ip, name in members:
            E.SubElement(group, 'ZoneGroupMember', {'UUID': uuid, 'ZoneName': name,
                'Location': 'http://' + ip + ':1400/xml/device_description.xml'})
    E.SubElement(response, 'ZoneGroupState').text = E.tostring(state, encoding='unicode')
    return root


ONE, TWO = 'RINCON_00112233445501400', 'RINCON_AABBCCDDEEFF01400'


class DiscoveryTests(unittest.TestCase):
    def test_discovery_is_an_explicit_global_opt_in_without_room_configuration(self):
        self.assertNotIn('sonos_discovery', configuration(dict(CONFIG, enabled=True), CONFIG['origin']))
        enabled = configuration(dict(CONFIG, enabled=True, sonos_discovery=True, sonos_continuity=True), CONFIG['origin'])
        self.assertTrue(enabled['sonos_discovery'])
        self.assertNotIn('sonos_players', enabled)

    def test_multicast_finds_a_household_without_any_room_or_ip_configuration(self):
        state = topology([(ONE, [(ONE, '192.168.1.10', 'Véranda')]),
                          (TWO, [(TWO, '192.168.1.20', 'Music')])])
        get = Mock(side_effect=lambda ip, group=False: state if group else description())
        search = Mock(return_value=['192.168.1.10'])
        discovery = SonosDiscovery(get=get, search=search, start=False)
        self.assertTrue(discovery.refresh())
        self.assertEqual(discovery.snapshot(), ({'address': '192.168.1.10', 'name': 'Véranda', 'coordinator': ONE},
                                               {'address': '192.168.1.20', 'name': 'Music', 'coordinator': TWO}))
        search.assert_called_once()
        self.assertEqual([call.args for call in get.call_args_list], [('192.168.1.10',), ('192.168.1.10', True)])

    def test_group_coordinator_is_selected_once_and_renames_and_address_changes_refresh(self):
        state = topology([(TWO, [(ONE, '192.168.1.10', 'Old'), (TWO, '192.168.1.20', 'Patio')])])
        get = Mock(side_effect=lambda ip, group=False: state if group else description())
        discovery = SonosDiscovery(['192.168.1.10'], get=get, start=False)
        self.assertTrue(discovery.refresh())
        self.assertEqual(discovery.snapshot(), ({'address': '192.168.1.20', 'name': 'Patio + 1', 'coordinator': TWO},))
        state = topology([(TWO, [(TWO, '192.168.1.20', 'Renamed')])])
        self.assertTrue(discovery.refresh())
        self.assertEqual(discovery.snapshot()[0]['name'], 'Renamed')

    def test_unavailable_topology_expires_and_does_not_keep_authorizing_old_addresses(self):
        now = 100
        state = topology([(ONE, [(ONE, '192.168.1.10', 'Anywhere')])])
        get = Mock(side_effect=lambda ip, group=False: state if group else description())
        discovery = SonosDiscovery(['192.168.1.10'], get=get, search=lambda: [], clock=lambda: now, start=False)
        self.assertTrue(discovery.refresh())
        now += 89
        get.side_effect = TimeoutError()
        self.assertFalse(discovery.refresh())
        self.assertTrue(discovery.snapshot())
        now += 1
        self.assertEqual(discovery.snapshot(), ())

    def test_addresses_and_nested_xml_are_restricted(self):
        for ip in ('127.0.0.1', '169.254.169.254', '8.8.8.8', 'example.com', '::1'):
            with self.subTest(ip=ip), self.assertRaises(ValueError):
                address(ip)
        for raw in (b'<!DOCTYPE x><root/>', b'<root>\x00</root>', b'x' * 131073):
            with self.assertRaises(ValueError):
                xml(raw)
        for rows in ([(ONE, [(ONE, '8.8.8.8', 'Public')])],
                     [(TWO, [(ONE, '192.168.1.10', 'Missing coordinator')])]):
            with self.assertRaises(ValueError):
                groups(topology(rows), '192.168.1.10')

    def test_non_sonos_discovery_and_unrelated_households_are_not_accepted(self):
        state = topology([(ONE, [(ONE, '192.168.1.10', 'Room')])])
        discovery = SonosDiscovery(['192.168.1.10'], get=lambda ip, group=False:
            state if group else description('Other'), search=lambda: [], start=False)
        self.assertFalse(discovery.refresh())
        with self.assertRaises(ValueError):
            groups(state, '192.168.1.99')


class DiscoveredPlaybackTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.renderer = Renderer()
        self.rooms = ({'address': '192.168.1.50', 'name': 'Any name'},)
        self.discovery = SimpleNamespace(snapshot=lambda: self.rooms, close=lambda: None)
        self.observer = SonosObserver(self.playback, CONFIG['origin'], None, get=self.renderer.get,
            clock=lambda: self.clock, discovery=self.discovery)
        self.bridge = SonosContinuity(self.playback, self.observer, send=self.renderer.send,
            get=self.renderer.get, clock=lambda: self.clock, start=False)

    def tearDown(self):
        self.bridge.close()
        self.observer.close()
        super().tearDown()

    def test_new_destination_receives_continuity_without_hard_coded_room_names(self):
        first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer.uri = first['url']
        self.play('started', token=first['token'])
        self.play('nearly_finished', token=first['token'])
        self.play('finished', token=first['token'])
        self.renderer.state = 'STOPPED'
        self.clock += 2
        self.rooms = ({'address': '192.168.1.51', 'name': 'Newly discovered speaker'},)
        self.bridge.tick()
        self.assertIn('Play', [action for action, values in self.renderer.calls])
        route = self.a.db.execute('SELECT address,enabled FROM alexa_sonos_routes').fetchone()
        self.assertEqual(tuple(route), ('192.168.1.51', 1))

    def test_discovery_alone_does_not_control_a_different_source(self):
        self.renderer.uri = 'https://other.example/music.mp3'
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])

    def test_expired_topology_does_not_fall_back_to_a_competing_alexa_start(self):
        first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer.uri = first['url']
        self.play('nearly_finished', token=first['token'])
        self.play('finished', token=first['token'])
        self.renderer.state = 'STOPPED'
        self.clock += 2
        self.bridge.tick()
        before = len(self.renderer.calls)
        self.rooms = ()
        reply = self.bridge.execute(self.tokens['access_token'], {'action': 'next', 'device_id': 'echo-one',
            'request_id': 'during-topology-outage'})
        self.assertTrue(reply['control_unconfirmed'])
        self.assertNotIn('play', reply)
        self.assertEqual(len(self.renderer.calls), before)

    def test_copied_signed_uri_in_two_separate_groups_is_ambiguous_and_not_controlled(self):
        first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer.uri = first['url']
        self.play('nearly_finished', token=first['token'])
        self.play('finished', token=first['token'])
        self.renderer.state = 'STOPPED'
        self.clock += 2
        self.rooms += ({'address': '192.168.1.51', 'name': 'Different group'},)
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])

    def test_album_duration_and_xml_characters_are_preserved_in_sonos_metadata(self):
        self.library.tracks[1].update(album='A & B <Live>', duration=3723)
        item = self.play('play', kind='song', query='First song')['play']
        root = E.fromstring(metadata(item))
        fields = {node.tag.rsplit('}', 1)[-1]: node for node in root.iter()}
        self.assertEqual(fields['album'].text, 'A & B <Live>')
        self.assertEqual(fields['res'].get('duration'), '1:02:03')
        self.assertEqual(fields['res'].text, item['url'])
