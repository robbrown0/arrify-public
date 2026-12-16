"""Client addresses for rate-limit fairness behind explicitly trusted proxies.

Forwarded addresses are never evidence of LAN presence or authorization. Owner
setup and recovery must continue checking the actual TCP peer independently.
"""
from functools import lru_cache
import ipaddress
import os
import ssl


def address(value):
    parsed = ipaddress.ip_address(value)
    return getattr(parsed, 'ipv4_mapped', None) or parsed


@lru_cache(maxsize=8)
def trusted_networks(config):
    try:
        return tuple(ipaddress.ip_network(value.strip(), strict=False)
                     for value in config.split(',') if value.strip())
    except ValueError:
        # An invalid operator configuration must not trust client input.
        return ()


def rate_limit_client(handler):
    peer = handler.client_address[0]
    try:
        current = address(peer)
    except ValueError:
        return peer
    networks = trusted_networks(os.environ.get('ARRIFY_TRUSTED_PROXIES', ''))
    if not any(current in network for network in networks):
        return str(current)
    headers = getattr(handler, 'headers', {})
    if hasattr(headers, 'get_all') and len(headers.get_all('X-Forwarded-For', [])) > 1:
        return str(current)
    forwarded = headers.get('X-Forwarded-For', '')
    if not isinstance(forwarded, str) or not forwarded or len(forwarded) > 1024:
        return str(current)
    values = forwarded.split(',')
    if len(values) > 16:
        return str(current)
    try:
        chain = [address(value.strip()) for value in values]
    except ValueError:
        return str(current)
    # Walk from the TCP peer toward the client. A client-supplied prefix cannot
    # override the first untrusted address observed by the trusted proxy chain.
    for candidate in reversed(chain):
        if not any(current in network for network in networks):
            break
        current = candidate
    return str(current)


def secure_transport(handler):
    if isinstance(getattr(handler, 'connection', None), ssl.SSLSocket):
        return True
    try:
        peer = address(handler.client_address[0])
    except (AttributeError, IndexError, TypeError, ValueError):
        return False
    networks = trusted_networks(os.environ.get('ARRIFY_TRUSTED_PROXIES', ''))
    if not any(peer in network for network in networks):
        return False
    headers = getattr(handler, 'headers', {})
    if hasattr(headers, 'get_all') and len(headers.get_all('X-Forwarded-Proto', [])) != 1:
        return False
    return headers.get('X-Forwarded-Proto') == 'https'
