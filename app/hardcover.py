"""Optional catalog-only Hardcover client; it does not change book providers."""
import json
from pathlib import Path
from urllib.parse import quote
from urllib.request import ProxyHandler, Request, build_opener, proxy_bypass
from .provider_pacing import provider_slot, state_directory


class HardcoverAPI:
    endpoint = 'https://api.hardcover.app/v1/graphql'

    def __init__(self, token_file, proxy_file, directory):
        self.token_file = Path(token_file)
        self.directory = state_directory(directory)
        proxy = json.loads(Path(proxy_file).read_text())
        if not proxy.get('host') or not 1 <= int(proxy.get('port', 0)) <= 65535:
            raise ValueError('A metadata VPN proxy is required')
        auth = quote(proxy['username'], safe='') + ':' + quote(proxy['password'], safe='')
        url = 'http://' + auth + '@' + proxy['host'] + ':' + str(proxy['port'])
        self.opener = build_opener(ProxyHandler({'http': url, 'https': url}))

    def query(self, query, variables=None, *, cost):
        # The dedicated token also grants only read:catalog. Reserve each
        # top-level field, including aliases, against the provider's daily cap.
        if not isinstance(query, str) or not query.lstrip().startswith(('query ', 'query\n', '{')):
            raise ValueError('Only metadata queries are supported')
        if isinstance(cost, bool) or not isinstance(cost, int) or not 1 <= cost <= 10:
            raise ValueError('Provide the top-level query cost (1 to 10)')
        token = self.token_file.read_text().strip()
        if not token or any(c in token for c in '\r\n'):
            raise ValueError('A private Hardcover API token is required')
        body = json.dumps({'query': query, 'variables': variables or {}}).encode()
        if len(body) > 512 * 1024:
            raise ValueError('Metadata query is too large')
        request = Request(self.endpoint, data=body, headers={
            'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json',
            'User-Agent': 'ArrifyAudiobookMetadata/1.0 (https://arrify.robnets.com)',
        })
        # urllib still consults NO_PROXY even with an explicit ProxyHandler.
        # Refuse that configuration instead of allowing a direct connection.
        if proxy_bypass('api.hardcover.app'):
            raise ValueError('Hardcover is excluded from the required VPN proxy')
        with provider_slot('hardcover', self.directory, cost=cost) as slot:
            with self.opener.open(request, timeout=20) as response:
                slot.observe(response.headers)
                raw = response.read(8 * 1024 * 1024 + 1)
        if len(raw) > 8 * 1024 * 1024:
            raise ValueError('Metadata response is too large')
        payload = json.loads(raw)
        if not isinstance(payload, dict) or payload.get('errors') or not isinstance(payload.get('data'), dict):
            raise ValueError('Hardcover metadata response is unavailable')
        return payload['data']
