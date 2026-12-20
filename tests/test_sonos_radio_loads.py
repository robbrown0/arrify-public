"""Explicit cross-station loads reserve one durable start, not a new queue."""
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace
from unittest.mock import patch

from app.sonos_service import SonosService
from test_sonos_auth import SonosFixture


class SonosRadioLoadTests(SonosFixture):
    def setUp(self):
        super().setUp()
        for tid, row in self.library.tracks.items():
            row['duration'] = 200 + tid
        self.picks = []
        def pick(slug, history, candidates):
            self.picks.append((slug, list(history), list(candidates)))
            return history[-1] % 3 + 1 if history else 1
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': slug, 'name': name, 'section': 'channels'}
                for slug, name in (('sirius-thebridge', 'The Bridge'), ('the-spectrum', 'The Spectrum'))],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=pick)
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        self.addCleanup(self.service.close)
        credentials = self.connect()
        self.user = self.sonos.identity(credentials['authToken'], self.household)
        self.radio = self.service.radio
        self.queues = [self.radio.session(self.user, self.radio.program(self.user, definition)['id'], 'same-playback')
                       for definition in self.radio.channels(self.user)]

    def context(self, queue, params=None):
        return self.radio.context(self.user, queue,
            {'contextVersion': '', 'queueVersion': ''} if params is None else params)

    def load_params(self, context, **overrides):
        return {'reason': 'load', 'isExplicit': 'true', 'itemId': '', 'heardItemId': '',
            'contextVersion': context['contextVersion'], 'queueVersion': '', 'positionMillis': '0',
            'previousWindowSize': '9', 'upcomingWindowSize': '10', **overrides}

    def load(self, queue, context=None, **overrides):
        return self.radio.window(self.user, queue, self.load_params(context or self.context(queue), **overrides))

    def items(self, queue):
        return [tuple(row) for row in self.a.db.execute(
            'SELECT ordinal,occurrence,track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal', (queue,))]

    def active(self):
        row = self.a.db.execute('SELECT queue FROM sonos_radio_active WHERE family=? AND playback=?',
            (self.user['family'], self.a.digest('same-playback'))).fetchone()
        return row[0] if row else None

    def test_captured_bridge_spectrum_bridge_restarts_only_the_returned_station(self):
        bridge, spectrum = self.queues
        # Existing queues survive an upgrade; mere /version reads establish no active station.
        original = {queue: self.radio.window(self.user, queue, {'upcomingWindowSize': '10'})
                    for queue in self.queues}
        for queue in self.queues:
            self.radio.versions(self.user, queue)
        self.assertIsNone(self.active())
        first = self.load(bridge)
        self.assertEqual(first['items'], original[bridge]['items'])
        self.load(spectrum)
        before = self.items(bridge)
        back_context = self.context(bridge)
        self.assertEqual(before, self.items(bridge)[:-1])  # Context reserves one, but does not make it active.
        self.assertEqual(self.active(), spectrum)
        back = self.load(bridge, back_context)
        self.assertNotEqual(back['items'][0]['id'], first['items'][0]['id'])
        self.assertEqual(self.items(bridge)[:len(before)], before)
        self.assertEqual(back['items'][0]['track']['name'], self.library.tracks[3]['title'])
        self.assertEqual(self.picks[-11][1], [row[2] for row in before])
        self.assertEqual(back, self.load(bridge, back_context))
        self.assertEqual(back_context['contextVersion'], self.context(bridge)['contextVersion'])
        self.assertEqual(back, self.load(bridge))  # Ambiguous same-station selection stays stable.
        self.assertEqual(self.active(), bridge)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 2)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_load_survives_the_observed_sonos_64_character_context_echo_limit(self):
        bridge = self.queues[0]
        context = self.context(bridge)
        params = self.load_params(context)
        # Firmware echoed exactly the first 64 characters of the deployed
        # 76-character version, causing all four retries to fail with HTTP400.
        params['contextVersion'] = params['contextVersion'][:64]
        first = self.radio.window(self.user, bridge, params)
        self.assertLessEqual(len(context['contextVersion']), 64)
        self.assertEqual(context['contextVersion'], params['contextVersion'])
        self.assertEqual(first, self.radio.window(self.user, bridge, params))
        self.assertEqual(self.active(), bridge)

    def test_existing_pending_long_version_gets_a_short_version_without_a_receipt_reset(self):
        bridge = self.queues[0]
        self.context(bridge)
        row = self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=?', (bridge,)).fetchone()
        before = dict(row)
        old_version = 'ctx:2:' + bridge + ':load:' + row['ticket']
        self.assertEqual(len(old_version), 76)
        before_items = self.items(bridge)
        version = self.radio.versions(self.user, bridge)
        context = self.context(bridge, {'contextVersion': old_version[:64], 'queueVersion': version['queueVersion']})
        self.assertLessEqual(len(version['contextVersion']), 64)
        self.assertEqual(context['contextVersion'], version['contextVersion'])
        self.assertNotEqual(context['contextVersion'], old_version[:64])
        self.assertEqual(dict(self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=?', (bridge,)).fetchone()), before)
        self.assertEqual(self.items(bridge), before_items)
        # The old incomplete token cannot authorize an arbitrary first-item fallback.
        with self.assertRaises(ValueError):
            self.radio.window(self.user, bridge, self.load_params(context, contextVersion=old_version[:64]))
        self.assertEqual(self.items(bridge), before_items)
        first = self.load(bridge, context)
        self.assertEqual(first['items'][0]['id'], before_items[0][1])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_loads WHERE queue=?', (bridge,)).fetchone()[0], 1)

    def test_versions_fit_the_firmware_limit_after_ordinals_reach_two_digits(self):
        bridge = self.queues[0]
        context = self.context(bridge)
        first = self.load(bridge, context, upcomingWindowSize='10')
        self.assertEqual(self.items(bridge)[-1][0], 10)
        for response in (context, first, self.radio.versions(self.user, bridge)):
            self.assertLessEqual(len(response['contextVersion']), 64)
            self.assertLessEqual(len(response['queueVersion']), 64)
            self.assertRegex(response['queueVersion'], r'^q:[A-Za-z0-9_-]{43}$')
        advanced = self.radio.window(self.user, bridge,
            {'itemId': first['items'][-1]['id'], 'upcomingWindowSize': '1'})
        self.assertNotEqual(first['queueVersion'], advanced['queueVersion'])
        self.assertEqual(first['contextVersion'], advanced['contextVersion'])
        before_refresh = self.items(bridge)
        self.library.last_refresh_success = 'new committed catalog'
        refreshed = self.radio.versions(self.user, bridge)
        self.assertNotEqual(advanced['queueVersion'], refreshed['queueVersion'])
        self.assertEqual(self.items(bridge), before_refresh)
        self.assertLessEqual(len(refreshed['queueVersion']), 64)

    def test_lost_context_and_window_responses_and_old_consumed_tickets_replay(self):
        bridge, spectrum = self.queues
        first_context = self.context(bridge)
        self.assertEqual(first_context, self.context(bridge))
        first = self.load(bridge, first_context)
        spectrum_context = self.context(spectrum)
        self.assertEqual(spectrum_context, self.context(spectrum))
        other = self.load(spectrum, spectrum_context)
        self.assertEqual(other, self.load(spectrum, spectrum_context))
        returned_context = self.context(bridge)
        returned = self.load(bridge, returned_context)
        before = {queue: self.items(queue) for queue in self.queues}
        # A late old ticket can retrieve its start, but cannot promote the old station or allocate.
        self.assertEqual(other['items'], self.load(spectrum, spectrum_context)['items'])
        self.assertEqual(first['items'], self.load(bridge, first_context)['items'])
        self.assertEqual(self.active(), bridge)
        self.assertEqual(before, {queue: self.items(queue) for queue in self.queues})
        self.assertEqual(returned, self.load(bridge, returned_context))
        # An older metadata revision still addresses its exact consumed
        # receipt, even after /version advertises a newer context revision.
        old_context = dict(first_context, contextVersion='ctx:2:load:' + first_context['contextVersion'].rsplit(':', 1)[-1])
        self.assertEqual(first['items'], self.load(bridge, old_context)['items'])
        self.assertEqual(self.active(), bridge)
        self.assertEqual(before, {queue: self.items(queue) for queue in self.queues})

    def test_nonempty_resume_refresh_and_nonexplicit_loads_do_not_consume_or_promote(self):
        bridge, spectrum = self.queues
        first = self.load(bridge)
        context = self.context(spectrum)
        self.assertEqual(self.active(), bridge)
        before = self.items(spectrum)
        for overrides in ({'reason': 'refresh'}, {'reason': 'resume'}, {'reason': 'play'},
                          {'isExplicit': 'false'}, {'isExplicit': ''},
                          {'itemId': before[0][1]}):
            self.radio.window(self.user, spectrum, self.load_params(context, upcomingWindowSize='0', **overrides))
        self.assertEqual(before, self.items(spectrum))
        self.assertEqual(self.active(), bridge)
        self.assertIsNone(self.a.db.execute('SELECT start FROM sonos_radio_loads WHERE queue=?', (spectrum,)).fetchone()[0])
        self.radio.context(self.user, bridge, {'contextVersion': first['contextVersion'], 'queueVersion': first['queueVersion']})
        self.assertEqual(self.active(), bridge)
        self.load(spectrum, context)
        self.assertEqual(self.active(), spectrum)

    def test_durable_restart_and_concurrent_retries_consume_once(self):
        bridge, spectrum = self.queues
        self.load(bridge)
        self.load(spectrum)
        context = self.context(bridge)
        before = self.items(bridge)
        self.radio = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock).radio
        self.assertEqual(context, self.context(bridge))
        with ThreadPoolExecutor(max_workers=4) as pool:
            windows = list(pool.map(lambda _: self.load(bridge, context), range(8)))
        self.assertTrue(all(row == windows[0] for row in windows))
        self.assertEqual(len(self.items(bridge)), len(before) + 10)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_loads WHERE queue=? AND start IS NULL',
                                          (bridge,)).fetchone()[0], 0)
        self.assertEqual(self.active(), bridge)

    def test_unknown_or_other_queue_ticket_never_resets_or_allocates(self):
        bridge, spectrum = self.queues
        context = self.context(bridge)
        self.load(bridge, context)
        before = {queue: self.items(queue) for queue in self.queues}
        invalid = dict(context, contextVersion=context['contextVersion'][:-1] +
                       ('0' if context['contextVersion'][-1] != '0' else '1'))
        for queue, value in ((bridge, invalid), (spectrum, context)):
            with self.assertRaises(ValueError):
                self.load(queue, value)
        self.assertEqual(before, {queue: self.items(queue) for queue in self.queues})
        self.assertEqual(self.active(), bridge)
        with self.assertRaises(PermissionError):
            self.radio.window(dict(self.user, family='f' * 32), bridge, self.load_params(context))

    def test_picker_failure_rolls_back_reserved_start_and_ticket_consumption(self):
        bridge, spectrum = self.queues
        self.load(bridge)
        self.load(spectrum)
        context = self.context(bridge)
        before = self.items(bridge)
        with patch.object(self.radio.queues, 'channel_track', side_effect=ValueError('station unavailable')):
            with self.assertRaises(ValueError):
                self.load(bridge, context)
        self.assertEqual(before, self.items(bridge))
        self.assertEqual(self.active(), spectrum)
        self.assertIsNone(self.a.db.execute('SELECT start FROM sonos_radio_loads WHERE queue=? ORDER BY sequence DESC LIMIT 1',
                                          (bridge,)).fetchone()[0])
        self.load(bridge, context)
        self.assertEqual(self.active(), bridge)

    def test_receipts_and_queue_storage_stay_bounded_without_play_history(self):
        oldest = None
        for index in range(350):
            queue = self.queues[index % 2]
            context = self.context(queue)
            window = self.load(queue, context, previousWindowSize='0', upcomingWindowSize='0')
            if oldest is None:
                oldest = (queue, context, window['items'][0]['id'])
        for queue in self.queues:
            self.assertLessEqual(len(self.items(queue)), 129)
            self.assertLessEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_loads WHERE queue=?',
                                                 (queue,)).fetchone()[0], 163)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 2)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        queue, context, occurrence = oldest
        self.assertFalse(self.a.db.execute('SELECT 1 FROM speaker_queue_items WHERE queue=? AND occurrence=?',
                                          (queue, occurrence)).fetchone())
        before = self.items(queue)
        with self.assertRaises(ValueError):
            self.load(queue, context, upcomingWindowSize='0')
        self.assertEqual(before, self.items(queue))
