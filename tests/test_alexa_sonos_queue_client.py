"""Owned-queue SOAP transport checks; all HTTP and deadline timers are fake."""
import http.client
import socket
import traceback
import unittest
from unittest.mock import Mock, patch
from xml.etree import ElementTree

from app import alexa_sonos_queue_client as client


def reply(action, values=None, *, queue=False):
    envelope = ElementTree.Element('{' + client.SOAP + '}Envelope')
    body = ElementTree.SubElement(envelope, '{' + client.SOAP + '}Body')
    result = ElementTree.SubElement(body, '{' + (client.QUEUE_SERVICE if queue else client.AV_SERVICE)
                                   + '}' + action + 'Response')
    for key, value in (values or {}).items():
        ElementTree.SubElement(result, key).text = str(value)
    return ElementTree.tostring(envelope)


def fault(code):
    return ('<s:Envelope xmlns:s="' + client.SOAP + '"><s:Body><s:Fault>'
        '<faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>'
        '<UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>' + str(code)
        + '</errorCode><errorDescription>private-grant</errorDescription></UPnPError>'
        '</detail></s:Fault></s:Body></s:Envelope>').encode()


class SonosQueueClientTests(unittest.TestCase):
    def setUp(self):
        self.factory_patch = patch.object(client.http.client, 'HTTPConnection')
        self.factory = self.factory_patch.start()
        self.addCleanup(self.factory_patch.stop)
        self.connection = self.factory.return_value
        self.response = self.connection.getresponse.return_value
        self.response.status = 200
        self.response.read.return_value = reply('GetPositionInfo', {'TrackURI': 'private-media', 'RelTime': '0:00:05'})
        self.clock_patch = patch.object(client.time, 'monotonic', return_value=10)
        self.clock = self.clock_patch.start()
        self.addCleanup(self.clock_patch.stop)
        self.timer_patch = patch.object(client.threading, 'Timer')
        self.timer = self.timer_patch.start()
        self.addCleanup(self.timer_patch.stop)

    def call(self, action='GetPositionInfo', values=None, *, queue=False, deadline=12):
        return client.call('192.168.1.50', action, {} if values is None else values, deadline, queue=queue)

    def sent(self):
        method, path, payload, headers = self.connection.request.call_args.args
        tree = ElementTree.fromstring(payload)
        body = tree.find('{' + client.SOAP + '}Body')
        return method, path, body[0], headers

    def test_av_read_uses_fixed_endpoint_and_instance_and_returns_texts(self):
        self.assertEqual(self.call(), {'TrackURI': 'private-media', 'RelTime': '0:00:05'})
        self.factory.assert_called_once_with('192.168.1.50', 1400, timeout=2)
        method, path, command, headers = self.sent()
        self.assertEqual((method, path), ('POST', '/MediaRenderer/AVTransport/Control'))
        self.assertEqual(command.tag, '{' + client.AV_SERVICE + '}GetPositionInfo')
        self.assertEqual({node.tag: node.text for node in command}, {'InstanceID': '0'})
        self.assertEqual(headers['SOAPACTION'], '"' + client.AV_SERVICE + '#GetPositionInfo"')
        self.response.read.assert_called_once_with(client.XML_LIMIT + 1)
        self.timer.assert_called_once()
        self.assertEqual(self.timer.call_args.args[0], 2)
        self.timer.return_value.start.assert_called_once()
        self.timer.return_value.cancel.assert_called_once()
        self.connection.close.assert_called_once()

    def test_play_mode_read_and_write_use_fixed_transport_and_validate_values(self):
        self.response.read.return_value = reply('GetTransportSettings', {'PlayMode': 'NORMAL'})
        self.assertEqual(self.call('GetTransportSettings'), {'PlayMode': 'NORMAL'})
        self.response.read.return_value = reply('SetPlayMode')
        self.assertEqual(self.call('SetPlayMode', {'NewPlayMode': 'SHUFFLE_NOREPEAT'}), {})
        _, path, command, _ = self.sent()
        self.assertEqual(path, '/MediaRenderer/AVTransport/Control')
        self.assertEqual({node.tag: node.text for node in command},
                         {'InstanceID': '0', 'NewPlayMode': 'SHUFFLE_NOREPEAT'})
        before = self.connection.request.call_count
        with self.assertRaises(ValueError):
            self.call('SetPlayMode', {'NewPlayMode': 'unrecognized'})
        self.assertEqual(self.connection.request.call_count, before)

    def test_create_queue_shape_and_xml_escaping(self):
        self.response.read.return_value = reply('CreateQueue', {'QueueID': 9}, queue=True)
        self.assertEqual(self.call('CreateQueue', {'QueueOwnerID': 'opaque-owner',
            'QueueOwnerContext': '<generation> & context', 'QueuePolicy': ''}, queue=True), {'QueueID': '9'})
        _, path, command, headers = self.sent()
        self.assertEqual(path, '/MediaRenderer/Queue/Control')
        self.assertEqual({node.tag: node.text or '' for node in command}, {
            'QueueOwnerID': 'opaque-owner', 'QueueOwnerContext': '<generation> & context', 'QueuePolicy': ''})
        self.assertNotIn('InstanceID', [node.tag for node in command])
        self.assertEqual(headers['SOAPACTION'], '"' + client.QUEUE_SERVICE + '#CreateQueue"')

    def test_browse_preserves_escaped_didl_result_as_text(self):
        didl = '<DIDL-Lite><item id="occurrence"><title>A &amp; B</title></item></DIDL-Lite>'
        self.response.read.return_value = reply('Browse', {'Result': didl, 'NumberReturned': 1,
            'TotalMatches': 2, 'UpdateID': 3}, queue=True)
        result = self.call('Browse', {'QueueID': 7, 'StartingIndex': 0, 'RequestedCount': 10}, queue=True)
        self.assertEqual(result['Result'], didl)
        self.assertEqual(result['UpdateID'], '3')

    def test_all_allowlisted_actions_serialize_only_their_exact_fields(self):
        examples = {
            'GetPositionInfo': {}, 'GetTransportInfo': {}, 'GetMediaInfo': {},
            'SetAVTransportURI': {'CurrentURI': 'x-rincon-queue:RINCON_123#7', 'CurrentURIMetaData': ''},
            'Play': {'Speed': '1'}, 'Pause': {}, 'Stop': {}, 'Seek': {'Unit': 'REL_TIME', 'Target': '0:00:05'},
            'Next': {}, 'Previous': {},
            'CreateQueue': {'QueueOwnerID': 'opaque', 'QueueOwnerContext': 'generation', 'QueuePolicy': ''},
            'AttachQueue': {'QueueOwnerID': 'opaque'},
            'AddURI': {'QueueID': 7, 'UpdateID': 2, 'EnqueuedURI': 'private-media',
                'EnqueuedURIMetaData': '<DIDL-Lite/>', 'DesiredFirstTrackNumberEnqueued': 0, 'EnqueueAsNext': 0},
            'Browse': {'QueueID': 7, 'StartingIndex': 0, 'RequestedCount': 10},
            'RemoveAllTracks': {'QueueID': 7, 'UpdateID': 3},
            'RemoveTrackRange': {'QueueID': 7, 'UpdateID': 4, 'StartingIndex': 1, 'NumberOfTracks': 1},
        }
        for action, values in examples.items():
            queue = action in client.QUEUE_ACTIONS
            with self.subTest(action=action):
                self.response.read.return_value = reply(action, queue=queue)
                self.call(action, values, queue=queue)
                _, _, command, _ = self.sent()
                self.assertEqual({node.tag: node.text or '' for node in command},
                    {**({} if queue else {'InstanceID': '0'}), **{key: str(value) for key, value in values.items()}})

    def test_only_literal_rfc1918_ipv4_is_accepted(self):
        for address in ('speaker.local', 'http://192.168.1.50', '192.168.1.50:1400', '192.168.1.50/path',
                        '127.0.0.1', '169.254.169.254', '8.8.8.8', '100.64.0.1', '172.15.0.1',
                        '172.32.0.1', '192.168.01.50', '192.168.1.50 ', '::1', '::ffff:192.168.1.50',
                        3232235826, None):
            with self.subTest(address=address), self.assertRaises(ValueError):
                client.call(address, 'GetPositionInfo', {}, 12)
        self.factory.assert_not_called()
        for address in ('10.0.0.1', '172.16.0.1', '172.31.255.254', '192.168.1.50'):
            client.call(address, 'GetPositionInfo', {}, 12)

    def test_unknown_actions_wrong_service_extra_fields_and_bad_values_are_rejected_before_http(self):
        invalid = [('DestroyQueue', {}, True), ('SetVolume', {}, False), ('GetMediaInfo', {}, True),
            ('CreateQueue', {}, False), ('Play', {}, False), ('Pause', {'InstanceID': 0}, False),
            ('Play', {'Speed': '1', 'Address': 'elsewhere'}, False), ('Play', {'Speed': None}, False),
            ('Play', {'Speed': '\x00'}, False), ('Play', {'Speed': '\ud800'}, False),
            ('GetPositionInfo', {}, 1)]
        for action, values, queue in invalid:
            with self.subTest(action=action, values=values), self.assertRaises(ValueError):
                self.call(action, values, queue=queue)
        self.factory.assert_not_called()

    def test_every_queue_id_action_rejects_default_negative_and_non_integer_ids(self):
        for action, fields in client.QUEUE_ACTIONS.items():
            if 'QueueID' not in fields:
                continue
            for qid in (0, -1, False, True, '0', '1', 1.0, None, 4294967296):
                values = {field: 0 for field in fields}
                values.update(QueueID=qid)
                if action == 'AddURI':
                    values.update(EnqueuedURI='private-media', EnqueuedURIMetaData='')
                with self.subTest(action=action, qid=qid), self.assertRaises(ValueError):
                    self.call(action, values, queue=True)
        self.factory.assert_not_called()

    def test_queue_numeric_fields_and_flags_are_bounded(self):
        for key, value in [('UpdateID', -1), ('UpdateID', True), ('DesiredFirstTrackNumberEnqueued', 4294967296),
                           ('EnqueueAsNext', 2), ('EnqueueAsNext', '0')]:
            values = {'QueueID': 7, 'UpdateID': 0, 'EnqueuedURI': 'private-media', 'EnqueuedURIMetaData': '',
                      'DesiredFirstTrackNumberEnqueued': 0, 'EnqueueAsNext': False}
            values[key] = value
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                self.call('AddURI', values, queue=True)
        self.factory.assert_not_called()

    def test_request_size_is_bounded_after_xml_escaping(self):
        with self.assertRaises(ValueError):
            self.call('SetAVTransportURI', {'CurrentURI': 'private-media', 'CurrentURIMetaData': '&' * client.XML_LIMIT})
        self.factory.assert_not_called()

    def test_deadlines_are_finite_elapsed_deadlines_do_not_connect_and_future_is_capped(self):
        for deadline in (None, True, float('nan'), float('inf')):
            with self.subTest(deadline=deadline), self.assertRaises(ValueError):
                self.call(deadline=deadline)
        for deadline in (9, 10):
            with self.subTest(deadline=deadline), self.assertRaises(TimeoutError):
                self.call(deadline=deadline)
        self.factory.assert_not_called()
        self.call(deadline=100)
        self.factory.assert_called_once_with('192.168.1.50', 1400, timeout=client.REQUEST_SECONDS)
        self.assertEqual(self.timer.call_args.args[0], client.REQUEST_SECONDS)

    def test_connect_time_consumes_overall_deadline_and_cannot_send_after_it(self):
        self.clock.side_effect = [10, 10, 12]
        with self.assertRaises(TimeoutError):
            self.call('Play', {'Speed': '1'})
        self.connection.request.assert_not_called()
        self.timer.assert_not_called()
        self.connection.close.assert_called_once()

    def test_connect_failure_is_sanitized_and_is_not_an_uncertain_write(self):
        self.connection.connect.side_effect = OSError('private-media?grant=secret')
        with self.assertRaises(OSError) as raised:
            self.call('Play', {'Speed': '1'})
        self.assertNotIsInstance(raised.exception, client.QueueWriteUncertain)
        self.assertNotIn('secret', ''.join(traceback.format_exception(raised.exception)))
        self.connection.request.assert_not_called()
        self.connection.close.assert_called_once()

    def test_lost_write_reply_or_partial_transmission_requires_readback_and_hides_private_error(self):
        for stage in ('request', 'getresponse', 'read'):
            with self.subTest(stage=stage):
                self.connection.request.side_effect = None
                self.connection.getresponse.side_effect = None
                self.response.read.side_effect = None
                target = self.response.read if stage == 'read' else getattr(self.connection, stage)
                target.side_effect = http.client.RemoteDisconnected('https://private/audio?grant=secret')
                with self.assertRaises(client.QueueWriteUncertain) as raised:
                    self.call('Play', {'Speed': '1'})
                self.assertEqual(raised.exception.action, 'Play')
                self.assertNotIn('secret', ''.join(traceback.format_exception(raised.exception)))

    def test_read_failure_is_sanitized_without_write_uncertainty(self):
        self.response.read.side_effect = http.client.IncompleteRead(b'private-grant')
        with self.assertRaises(OSError) as raised:
            self.call()
        self.assertNotIsInstance(raised.exception, client.QueueWriteUncertain)
        self.assertNotIn('private-grant', ''.join(traceback.format_exception(raised.exception)))

    def test_unusable_success_acknowledgement_is_an_uncertain_write(self):
        for raw in (reply('Stop'), b'<broken', b'x' * (client.XML_LIMIT + 1)):
            with self.subTest(raw=raw[:60]):
                self.response.read.return_value = raw
                with self.assertRaises(client.QueueWriteUncertain) as raised:
                    self.call('Play', {'Speed': '1'})
                self.assertEqual(raised.exception.action, 'Play')

    def test_unverified_http_error_is_an_uncertain_write(self):
        for status in (301, 400, 500, 503):
            with self.subTest(status=status):
                self.response.status = status
                self.response.read.return_value = b'private-grant'
                with self.assertRaises(client.QueueWriteUncertain) as raised:
                    self.call('Play', {'Speed': '1'})
                self.assertEqual(raised.exception.action, 'Play')

    def test_exact_missing_queue_lookup_faults_are_typed_without_private_player_text(self):
        for action, code, values in (('AttachQueue', 718, {'QueueOwnerID': 'opaque'}),
                ('Browse', 701, {'QueueID': 7, 'StartingIndex': 0, 'RequestedCount': 1})):
            self.response.status = 500
            self.response.read.return_value = fault(code)
            with self.subTest(action=action), self.assertRaises(client.QueueActionRejected) as raised:
                self.call(action, values, queue=True)
            self.assertEqual((raised.exception.action, raised.exception.code), (action, code))
            self.assertNotIn('private-grant', ''.join(traceback.format_exception(raised.exception)))

    def test_missing_lookup_requires_complete_namespaced_fault_and_never_reclassifies_writes(self):
        for raw in (b'<errorCode>718</errorCode>', fault(718).replace(b's:Fault', b's:Other'),
                    fault(718).replace(b'urn:schemas-upnp-org:control-1-0', b'wrong'),
                    fault(718).replace(b'</errorCode>', b'</errorCode><errorCode>701</errorCode>'),
                    b'<!DOCTYPE x>' + fault(718), fault(718) + b'\x00'):
            self.response.status = 500; self.response.read.return_value = raw
            with self.subTest(raw=raw[:30]), self.assertRaises(client.QueueWriteUncertain):
                self.call('AttachQueue', {'QueueOwnerID': 'opaque'}, queue=True)
        self.response.read.return_value = fault(718)
        with self.assertRaises(client.QueueWriteUncertain):
            self.call('CreateQueue', {'QueueOwnerID': 'opaque', 'QueueOwnerContext': 'opaque',
                                     'QueuePolicy': ''}, queue=True)

    def test_queue_write_reply_loss_and_attach_lookup_are_conservatively_uncertain(self):
        self.connection.getresponse.side_effect = http.client.RemoteDisconnected('private-grant')
        for action, values in [('CreateQueue', {'QueueOwnerID': 'opaque', 'QueueOwnerContext': 'generation', 'QueuePolicy': ''}),
                               ('AttachQueue', {'QueueOwnerID': 'opaque'}),
                               ('RemoveAllTracks', {'QueueID': 7, 'UpdateID': 3})]:
            with self.subTest(action=action), self.assertRaises(client.QueueWriteUncertain) as raised:
                self.call(action, values, queue=True)
            self.assertEqual(raised.exception.action, action)

    def test_browse_reply_loss_is_a_read_failure(self):
        self.connection.getresponse.side_effect = http.client.RemoteDisconnected('private-grant')
        with self.assertRaises(OSError) as raised:
            self.call('Browse', {'QueueID': 7, 'StartingIndex': 0, 'RequestedCount': 10}, queue=True)
        self.assertNotIsInstance(raised.exception, client.QueueWriteUncertain)

    def test_timer_aborts_slow_response_and_is_cancelled(self):
        def stalled_read(limit):
            self.timer.call_args.args[1]()
            raise TimeoutError('private-grant')
        self.response.read.side_effect = stalled_read
        with self.assertRaises(client.QueueWriteUncertain):
            self.call('Pause')
        self.connection.sock.shutdown.assert_called_once_with(socket.SHUT_RDWR)
        self.connection.sock.close.assert_called_once()
        self.timer.return_value.cancel.assert_called_once()
        self.connection.close.assert_called_once()

    def test_read_that_finishes_after_deadline_is_not_accepted(self):
        self.clock.side_effect = [10, 10, 10, 12]
        with self.assertRaises(client.QueueWriteUncertain):
            self.call('Stop')

    def test_response_size_declarations_nuls_bad_xml_and_wrong_action_are_rejected(self):
        good = reply('GetPositionInfo')
        bad = [b'x' * (client.XML_LIMIT + 1), b'<!DOCTYPE x>' + good, b'<!entity x "secret">' + good,
               good + b'\x00', b'<broken', reply('GetMediaInfo'), reply('GetPositionInfo', queue=True),
               b'<Envelope><Body/></Envelope>',
               good.replace(b'</ns0:Body>', b'<other/></ns0:Body>'),
               reply('GetPositionInfo', {'Nested': 'text'}).replace(b'<Nested>text</Nested>', b'<Nested><child/></Nested>')]
        for raw in bad:
            with self.subTest(raw=raw[:60]), self.assertRaises(ValueError) as raised:
                self.response.read.return_value = raw
                self.call()
            self.assertNotIn('secret', str(raised.exception))

    def test_http_rejection_and_duplicate_response_fields_are_rejected_privately(self):
        self.response.status = 500
        self.response.read.return_value = b'private-grant'
        with self.assertRaisesRegex(ValueError, 'rejected'):
            self.call()
        self.response.status = 200
        self.response.read.return_value = reply('GetPositionInfo', {'TrackURI': 'one'}).replace(
            b'</TrackURI>', b'</TrackURI><TrackURI>two</TrackURI>')
        with self.assertRaises(ValueError):
            self.call()


if __name__ == '__main__':
    unittest.main()
