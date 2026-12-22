import importlib.util
import json
import multiprocessing
import os
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError

from app.provider_pacing import ProviderDeferred, provider_slot


class Clock:
    def __init__(self, stamp=1797960000):
        self.stamp = stamp
        self.elapsed = 0

    def time(self): return self.stamp + self.elapsed
    def monotonic(self): return self.elapsed
    def sleep(self, seconds): self.elapsed += seconds


class Response:
    headers = {}
    def __enter__(self): return self
    def __exit__(self, *args): pass
    def read(self, *args): return b'{"recordings":[]}'


def simultaneous_request(kind, directory, ready, start, observations):
    """Exercise real player and helper call paths in separate processes."""
    os.environ['ARRIFY_METADATA_STATE'] = directory
    url = 'https://musicbrainz.org/ws/2/recording/?query=fixture&fmt=json'

    def fetched(*args, **kwargs):
        observations.put((kind, time.monotonic()))
        return Response()

    ready.put(kind)
    if not start.wait(10):
        raise RuntimeError('Concurrent test did not start')
    if kind == 'player':
        from app.radio import SimilarArtists
        with tempfile.TemporaryDirectory() as player_directory:
            player = SimilarArtists(player_directory, enabled=False)
            try:
                with patch('app.radio.urllib.request.urlopen', side_effect=fetched):
                    player._fetch(url)
            finally:
                player.db.close()
    elif kind == 'discovery':
        from hitdiscovery.api import HTTP
        with patch('hitdiscovery.api.urlopen', side_effect=fetched):
            HTTP().json(url)
    else:
        source = Path(__file__).resolve().parents[1] / 'request-bridge/deploy-overrides/metadata_transport.py'
        spec = importlib.util.spec_from_file_location('paced_helper_fixture', source)
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        with patch.object(helper, 'urlopen', side_effect=fetched):
            helper.fetch_json(url)


def crashed_attempt(directory):
    with provider_slot('musicbrainz', directory):
        os._exit(0)


class ProviderPacingTests(unittest.TestCase):
    def test_player_discovery_and_acquisition_share_actual_start_spacing(self):
        context = multiprocessing.get_context('spawn')
        with tempfile.TemporaryDirectory() as directory:
            ready, observations = context.Queue(), context.Queue()
            start = context.Event()
            children = [context.Process(target=simultaneous_request, args=(kind, directory, ready, start, observations))
                        for kind in ('player', 'discovery', 'acquisition')]
            try:
                for child in children: child.start()
                for _ in children: ready.get(timeout=15)
                start.set()
                seen = sorted((observations.get(timeout=20) for _ in children), key=lambda row: row[1])
                for child in children:
                    child.join(10)
                    self.assertEqual(child.exitcode, 0)
                self.assertEqual({row[0] for row in seen}, {'player', 'discovery', 'acquisition'})
                self.assertTrue(all(b[1] - a[1] >= 3.95 for a, b in zip(seen, seen[1:])), seen)
            finally:
                for child in children:
                    if child.is_alive(): child.terminate()
                    child.join(5)
                ready.close(); observations.close()

    def test_providers_have_independent_slots_and_retries_are_paced(self):
        clock = Clock()
        with tempfile.TemporaryDirectory() as directory:
            seen = []
            for provider in ('musicbrainz', 'hardcover', 'musicbrainz'):
                with provider_slot(provider, directory, clock=clock): seen.append(clock.time())
            self.assertEqual(seen, [clock.stamp, clock.stamp, clock.stamp + 4])

    def test_crashed_caller_leaves_a_bounded_lease_instead_of_an_immediate_retry(self):
        context = multiprocessing.get_context('spawn')
        with tempfile.TemporaryDirectory() as directory:
            child = context.Process(target=crashed_attempt, args=(directory,))
            child.start(); child.join(10)
            try:
                self.assertEqual(child.exitcode, 0)
                with self.assertRaises(ProviderDeferred):
                    with provider_slot('musicbrainz', directory, deadline=time.monotonic() + 1):
                        self.fail('A crashed attempt was immediately retried')
            finally:
                if child.is_alive(): child.terminate()
                child.join(5)

    def test_slow_reservation_write_cannot_cause_a_following_request_burst(self):
        from app import provider_pacing
        clock = Clock()
        save = provider_pacing._save
        writes = []

        def delayed_save(path, state):
            writes.append(path)
            if len(writes) == 1: clock.sleep(6)
            save(path, state)

        with tempfile.TemporaryDirectory() as directory, patch.object(provider_pacing, '_save', side_effect=delayed_save):
            seen = []
            for _ in range(2):
                with provider_slot('musicbrainz', directory, clock=clock): seen.append(clock.time())
            self.assertGreaterEqual(seen[1] - seen[0], 4)

    def test_provider_retry_after_is_shared_by_other_callers(self):
        clock = Clock()
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(HTTPError):
                with provider_slot('musicbrainz', directory, clock=clock):
                    raise HTTPError('https://musicbrainz.org/ws/2/recording/', 503, 'busy', {'Retry-After': '30'}, None)
            with provider_slot('musicbrainz', directory, clock=clock):
                self.assertEqual(clock.elapsed, 30)

    def test_short_deadline_does_not_reserve_or_send_an_attempt(self):
        clock = Clock()
        with tempfile.TemporaryDirectory() as directory:
            with provider_slot('hardcover', directory, clock=clock): pass
            with self.assertRaises(ProviderDeferred):
                with provider_slot('hardcover', directory, clock=clock, deadline=1):
                    self.fail('An expired attempt must not reach the provider')
            state = json.loads((Path(directory) / 'hardcover.pacing.json').read_text())
            self.assertEqual(state['used'], 1)

    def test_hardcover_headers_account_for_other_clients_and_stop_at_daily_cap(self):
        clock = Clock()
        with tempfile.TemporaryDirectory() as directory:
            with provider_slot('hardcover', directory, clock=clock) as slot:
                slot.observe({'RateLimit': '"Free";r=9;t=0, "daily";r=1;t=20000'})
            with provider_slot('hardcover', directory, clock=clock): pass
            with self.assertRaises(ProviderDeferred) as raised:
                with provider_slot('hardcover', directory, clock=clock): self.fail('Daily quota exceeded')
            self.assertEqual(raised.exception.reason, 'daily quota')
            self.assertGreater(raised.exception.retry_after, 100)

    def test_waiting_across_utc_midnight_counts_the_actual_start_day(self):
        clock = Clock(datetime(2026, 12, 22, 23, 59, 58, tzinfo=timezone.utc).timestamp())
        with tempfile.TemporaryDirectory() as directory:
            with provider_slot('hardcover', directory, clock=clock): pass
            with provider_slot('hardcover', directory, clock=clock): pass
            state = json.loads((Path(directory) / 'hardcover.pacing.json').read_text())
            self.assertEqual(state['day'], '2026-12-23')
            self.assertEqual(state['used'], 1)

    def test_corrupt_shared_state_fails_closed(self):
        clock = Clock()
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / 'musicbrainz.pacing.json').write_text('{broken')
            with self.assertRaises(ProviderDeferred):
                with provider_slot('musicbrainz', directory, clock=clock): self.fail('Corrupt state was ignored')


class HardcoverClientTests(unittest.TestCase):
    def test_client_uses_explicit_vpn_proxy_scoped_token_and_updates_quota(self):
        from app.hardcover import HardcoverAPI
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'token').write_text('fixture-private-token')
            (root / 'proxy.json').write_text(json.dumps({'host': '127.0.0.1', 'port': 8890, 'username': 'proxy-user', 'password': 'proxy-password'}))

            class CatalogResponse(Response):
                headers = {'X-RateLimit-Daily-Remaining': '4998'}
                def read(self, *args): return b'{"data":{"books":[{"id":1,"title":"Fixture"}]}}'

            with patch.dict(os.environ, {}, clear=True):
                client = HardcoverAPI(root / 'token', root / 'proxy.json', root / 'state')
                with patch.object(client.opener, 'open', return_value=CatalogResponse()) as opened:
                    result = client.query('query Catalog { books(limit:1) { id title } }', cost=1)
                self.assertEqual(result['books'][0]['id'], 1)
                request = opened.call_args.args[0]
                self.assertEqual(request.full_url, HardcoverAPI.endpoint)
                self.assertEqual(request.get_header('Authorization'), 'Bearer fixture-private-token')
                proxy_handlers = [handler for handler in client.opener.handlers if hasattr(handler, 'proxies')]
                self.assertEqual(len(proxy_handlers), 1)
                self.assertTrue(proxy_handlers[0].proxies['https'].endswith('@127.0.0.1:8890'))
                state = json.loads((root / 'state/hardcover.pacing.json').read_text())
                self.assertEqual(state['used'], 2)
                with self.assertRaises(ValueError): client.query('mutation { changeSomething }', cost=1)
                with patch.dict(os.environ, {'NO_PROXY': '*', 'no_proxy': '*'}), patch.object(client.opener, 'open') as bypassed:
                    with self.assertRaisesRegex(ValueError, 'VPN proxy'):
                        client.query('query Catalog { books(limit:1) { id title } }', cost=1)
                    bypassed.assert_not_called()


if __name__ == '__main__':
    unittest.main()
