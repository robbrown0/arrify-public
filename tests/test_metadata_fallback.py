"""Metadata failover stays paced, authenticated, bounded, and independent of downloads."""
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError,URLError

SOURCE=Path(__file__).resolve().parents[1]/'request-bridge/deploy-overrides/metadata_transport.py'
spec=importlib.util.spec_from_file_location('fallback_transport_fixture',SOURCE)
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
SEARCH='https://musicbrainz.org/ws/2/artist/?query=fixture&fmt=json'
LOOKUP='https://musicbrainz.org/ws/2/artist/fixture?fmt=json'

class Response:
    def __init__(self,payload=None):self.payload=payload if payload is not None else {'id':'fixture-id'}
    def __enter__(self):return self
    def __exit__(self,*args):pass
    def read(self,*args):return json.dumps(self.payload).encode()

def busy(code=503,headers=None):return HTTPError('https://musicbrainz.org/ws/2/artist/',code,'busy',headers or {},io.BytesIO())

class FallbackTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name);self.clock=10000.0
        for p in [patch.object(m,'ROOT',self.root),patch.dict(os.environ,{'ARRIFY_METADATA_FALLBACK_CONFIG':str(self.root/'headphones.json')}),patch.object(m.time,'time',side_effect=lambda:self.clock),patch.object(m.time,'monotonic',side_effect=lambda:self.clock),patch.object(m.time,'sleep',side_effect=self.sleep)]:
            p.start();self.addCleanup(p.stop)
        self.configure()
    def sleep(self,n):self.clock+=n
    def configure(self,**changes):
        data={'username':'fixture-user','password':'fixture-password','proxy':{'host':'127.0.0.1','port':8889,'username':'proxy-user','password':'proxy-password'}}
        data.update(changes);p=self.root/'headphones.json';p.write_text(json.dumps(data));p.chmod(0o600)
    def test_primary_success_does_not_contact_mirror_or_send_credentials(self):
        with patch.object(m,'network',return_value=Response()) as net:
            self.assertEqual(m.fetch_json(SEARCH),{'id':'fixture-id'})
        self.assertEqual(net.call_count,1);req=net.call_args.args[0]
        self.assertTrue(req.full_url.startswith('https://musicbrainz.org/'))
        self.assertFalse(req.has_header('Authorization'))
        self.assertEqual(m.snapshot()['last_provider'],'musicbrainz')
    def test_503_falls_back_once_and_preserves_query_and_primary_failure(self):
        with patch.object(m,'network',side_effect=[busy(),Response({'artists':[]})]) as net:
            self.assertEqual(m.fetch_json(SEARCH),{'artists':[]})
        self.assertEqual(net.call_count,2)
        req=net.call_args.args[0];self.assertEqual(req.full_url,SEARCH.replace('musicbrainz.org','musicbrainz.codeshy.com'))
        self.assertTrue(req.get_header('Authorization').startswith('Basic '))
        s=m.snapshot();self.assertEqual(s['lanes']['search']['http_status'],503)
        self.assertEqual(s['fallback']['lanes']['search']['http_status'],200)
        self.assertEqual(s['effective_lanes']['search'],'available')
    def test_primary_cooldown_uses_mirror_then_recovers_to_primary(self):
        m.save({'search':{'failures':1,'retry_at':self.clock+60}})
        with patch.object(m,'network',return_value=Response()) as net:
            m.fetch_json(SEARCH)
            self.assertIn('codeshy.com',net.call_args.args[0].full_url)
            self.clock+=61;net.reset_mock();m.fetch_json(SEARCH)
            self.assertEqual(net.call_count,1)
            self.assertIn('musicbrainz.org',net.call_args.args[0].full_url)
        self.assertEqual(m.snapshot()['last_provider'],'musicbrainz')
        self.assertEqual(m.snapshot()['lanes']['search']['failures'],0)
    def test_empty_valid_primary_result_never_falls_back(self):
        with patch.object(m,'network',return_value=Response({'recordings':[]})) as net:
            self.assertEqual(m.fetch_json(SEARCH),{'recordings':[]})
        self.assertEqual(net.call_count,1)
    def test_404_never_falls_back(self):
        with patch.object(m,'network',side_effect=busy(404)) as net:
            with self.assertRaises(HTTPError):m.fetch_json(LOOKUP)
        self.assertEqual(net.call_count,1)
    def test_old_mirror_missing_record_does_not_claim_primary_not_found(self):
        with patch.object(m,'network',side_effect=[busy(),busy(404)]) as net:
            with self.assertRaises(m.Deferred):m.fetch_json(LOOKUP)
        self.assertEqual(net.call_count,2)
        self.assertEqual(m.snapshot()['lanes']['lookup']['http_status'],503)
        self.assertEqual(m.snapshot()['fallback']['lanes']['lookup']['http_status'],404)
    def test_timeout_uses_mirror(self):
        with patch.object(m,'network',side_effect=[TimeoutError(),Response()]) as net:m.fetch_json(SEARCH)
        self.assertEqual(net.call_count,2)
    def test_retry_after_prevents_primary_probes_during_outage(self):
        with patch.object(m,'network',side_effect=[busy(429,{'Retry-After':'120'}),Response(),Response()]) as net:
            m.fetch_json(SEARCH);m.fetch_json(SEARCH)
        self.assertEqual(net.call_count,3)
        self.assertGreater(m.snapshot()['lanes']['search']['retry_in_seconds'],110)
    def test_mirror_pacing_and_independent_lookup_lane(self):
        m.save({'search':{'failures':2,'retry_at':self.clock+100}});times=[]
        def network(req,*args):times.append((self.clock,req.full_url));return Response()
        with patch.object(m,'network',side_effect=network):
            m.fetch_json(SEARCH);m.fetch_json(SEARCH);m.fetch_json(LOOKUP)
        self.assertEqual(times[1][0]-times[0][0],4)
        self.assertIn('musicbrainz.org',times[2][1])
    def test_both_down_defer_without_retry_storm_or_stale_success(self):
        with patch.object(m,'network',side_effect=busy()) as net:
            with self.assertRaises(m.Deferred):m.fetch_json(SEARCH)
            with self.assertRaises(m.Deferred):m.fetch_json(SEARCH)
        self.assertEqual(net.call_count,2)
        self.assertNotEqual(m.snapshot()['effective_lanes']['search'],'available')
    def test_mirror_auth_failure_cools_down_without_exposing_secrets(self):
        m.save({'search':{'failures':2,'retry_at':self.clock+60}})
        with patch.object(m,'network',side_effect=busy(401)) as net:
            with self.assertRaises(m.Deferred) as error:m.fetch_json(SEARCH)
            with self.assertRaises(m.Deferred):m.fetch_json(SEARCH)
        self.assertEqual(net.call_count,1)
        snapshot=json.dumps(m.snapshot())
        for secret in ['fixture-user','fixture-password','proxy-user','proxy-password','Basic ']:
            self.assertNotIn(secret,snapshot);self.assertNotIn(secret,str(error.exception))
        self.assertEqual(m.snapshot()['fallback']['lanes']['search']['error_type'],'AuthenticationError')
        self.assertGreater(m.snapshot()['fallback']['lanes']['search']['retry_in_seconds'],3500)
    def test_fresh_cache_skips_both_providers(self):
        class Cache:
            def cached(self,*args):return {'id':'cached'}
        with patch.object(m,'network') as net:self.assertEqual(m.fetch_json(SEARCH,store=Cache()),{'id':'cached'})
        net.assert_not_called()
    def test_cache_write_occurs_outside_provider_lock(self):
        import fcntl
        class Cache:
            def cached(self,*args):return None
            def cache_response(cache,url,value):
                self.assertEqual(url,SEARCH)
                with (self.root/'provider.lock').open('a') as f:
                    fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB);fcntl.flock(f,fcntl.LOCK_UN)
        with patch.object(m,'network',side_effect=[busy(),Response()]):m.fetch_json(SEARCH,store=Cache())
    def test_untrusted_caller_authorization_never_reaches_primary_or_mirror(self):
        with patch.object(m,'network',side_effect=[busy(),Response()]) as net:
            m.fetch_json(SEARCH,headers={'Authorization':'caller-secret','Proxy-Authorization':'proxy-secret','Cookie':'cookie-secret','Host':'evil.test'})
        for call in net.call_args_list:
            text=str(call.args[0].headers)
            for secret in ['caller-secret','proxy-secret','cookie-secret','evil.test']:self.assertNotIn(secret,text)
    def test_private_config_and_required_proxy_fail_closed(self):
        (self.root/'headphones.json').chmod(0o644)
        with patch.object(m,'network') as net:
            with self.assertRaises(m.ConfigurationError):m.fetch_json(SEARCH)
        net.assert_not_called();self.configure(proxy={})
        with self.assertRaises(m.ConfigurationError):m.fetch_json(SEARCH)
    def test_symlinked_config_is_rejected(self):
        p=self.root/'headphones.json';p.rename(self.root/'secret.json');p.symlink_to(self.root/'secret.json')
        with self.assertRaises(m.ConfigurationError):m.fallback_config()
    def test_forced_proxy_no_bypass_and_no_redirects(self):
        cfg=m.fallback_config();req=m.Request('https://musicbrainz.codeshy.com/ws/2/artist/fixture')
        with patch.object(m,'proxy_bypass',return_value=True),patch.object(m,'build_opener') as build:
            with self.assertRaises(m.ConfigurationError):m.network(req,5,cfg)
            build.assert_not_called()
        with patch.object(m,'proxy_bypass',return_value=False),patch.object(m,'build_opener') as build:
            m.network(req,5,cfg)
            handlers=build.call_args.args
            self.assertTrue(any(isinstance(x,m.NoRedirect) for x in handlers))
            proxy=next(x for x in handlers if isinstance(x,m.ProxyHandler))
            self.assertEqual(set(proxy.proxies),{'http','https'})
            self.assertIsNone(m.NoRedirect().redirect_request(req,None,302,'redirect',{},'https://evil.test'))
    def test_invalid_primary_payload_uses_valid_mirror(self):
        with patch.object(m,'network',side_effect=[Response({'error':'temporary'}),Response()]):
            self.assertEqual(m.fetch_json(SEARCH),{'id':'fixture-id'})
    def test_disabled_mirror_keeps_legacy_primary_retry(self):
        self.configure(enabled=False)
        with patch.object(m,'network',side_effect=[busy(),Response()]) as net:
            self.assertEqual(m.fetch_json(SEARCH),{'id':'fixture-id'})
        self.assertEqual(net.call_count,2)
        for call in net.call_args_list:
            self.assertIn('musicbrainz.org',call.args[0].full_url)
            self.assertIsNotNone(call.args[2]['proxy_url'])
        self.assertFalse(m.snapshot()['fallback']['configured'])
    def test_missing_explicit_configuration_never_uses_direct_network(self):
        (self.root/'headphones.json').unlink()
        with patch.object(m,'network') as net,patch.object(m,'urlopen') as direct:
            with self.assertRaises(m.ConfigurationError):m.fetch_json(SEARCH)
        net.assert_not_called();direct.assert_not_called()
    def test_mirror_cooldown_does_not_prevent_primary_recovery(self):
        m.save({'headphones':{'search':{'failures':3,'retry_at':self.clock+3600}}})
        with patch.object(m,'network',return_value=Response()) as net:m.fetch_json(SEARCH)
        self.assertEqual(net.call_count,1);self.assertEqual(m.snapshot()['last_provider'],'musicbrainz')
    def test_only_canonical_https_metadata_urls_are_accepted(self):
        for url in ['http://musicbrainz.org/ws/2/a','https://musicbrainz.org:444/ws/2/a','https://user@musicbrainz.org/ws/2/a','https://musicbrainz.codeshy.com/ws/2/a','https://musicbrainz.org/ws/2/a#fragment','https://evil.test/ws/2/a']:
            with self.subTest(url=url),self.assertRaises(ValueError):m.fetch_json(url)

if __name__=='__main__':unittest.main()
