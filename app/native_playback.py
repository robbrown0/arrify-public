"""Small native DTOs over the existing authoritative listening state machine."""
from .native_auth import NativeError
from .library import PlaybackConflict


def snapshot(result: dict) -> dict:
    state = result['listening']
    partial = result.get('_partial', False)
    return {'partial': partial, 'current_track_id': result['current'],
            'position_seconds': result['position'], 'server_time': result['server_time'],
            'queue_revision': state['revision'], 'owner_device_id': state['owner'],
            'owner_epoch': state['epoch'], 'intent': state['intent'],
            'context': None if partial else result.get('playback_context'),
            'shuffle': None if partial else result.get('shuffle', False),
            'repeat_mode': None if partial else result.get('repeat', 'off'),
            'queue_controls_available': None if partial else not (result.get('channel') or result.get('party_id') or (result.get('station') and result['station'].get('mode') != 'mix')),
            'playing': state['playing'], 'observed': state['observed'],
            'owner_active': bool(state.get('online') and state['playing'] and state['observed'] not in ('failed','needs-gesture')),
            'duration_seconds': state.get('duration', 0), 'output': state.get('output', ''),
            'seek_target_seconds': state['seek_target'], 'seek_intent': state['seek_intent'],
            'play_id': state['play_id'],
            'last_transition_id': None if partial else result.get('last_transition'),
            'upcoming_track_ids': None if partial else [t['id'] for t in result.get('queue', [])[:3]]}


def playback(listening, uid: int, data: dict | None) -> dict:
    if data is None:
        return snapshot(listening.state(uid))
    if data.get('action') not in ('play', 'pause', 'resume', 'seek', 'next', 'previous', 'heartbeat', 'takeover', 'reattach', 'shuffle', 'repeat', 'queue_jump', 'queue_edit', 'queue', 'remove', 'reorder'):
        raise NativeError(400, 'invalid_request', 'Unsupported native playback action.')
    if data.get('action') == 'play':
        ids = data.get('ids')
        if not data.get('channel') and (not isinstance(ids, list) or not 1 <= len(ids) <= 1000 or any(type(i) is not int or i < 1 for i in ids)):
            raise NativeError(400, 'invalid_request', 'Choose 1–1000 track IDs or a channel.')
    if data.get('action') == 'next' and (not isinstance(data.get('transition_id'), str) or not 1 <= len(data['transition_id']) <= 128):
        raise NativeError(400, 'invalid_request', 'Provide a unique transition ID.')
    try:
        return snapshot(listening.command(uid, data))
    except PlaybackConflict as exc:
        raise NativeError(409, 'playback_changed', str(exc)) from None
    except (ValueError, TypeError, KeyError) as exc:
        raise NativeError(400, 'invalid_request', 'Invalid playback command.') from None


def cached_playback(listening, library, uid, data, *, authorize=None):
    """Commit an immutable, owner-fenced cached selection once.

    Local audio does not await this request. A receipt check precedes dynamic
    source work; a second check and the mutation/receipt share one transaction.
    The receipt never grants access to files or renews extension authorization.
    """
    import hashlib
    import json
    import re
    allowed = {'action', 'device_id', 'device_name', 'cached_transition_id', 'cached_prefix_ids',
               'source', 'ids', 'track_id', 'shuffle', 'owner_epoch', 'expected_revision', 'cached_history_ids',
               'expected_current', 'expected_current_empty', 'expected_intent', 'expected_play_id',
               'takeover_if_inactive'}
    if not isinstance(data, dict) or set(data) - allowed or data.get('action') != 'play':
        raise NativeError(400, 'invalid_request', 'Invalid cached selection.')
    operation = data.get('cached_transition_id')
    prefix = data.get('cached_prefix_ids')
    if (not isinstance(operation, str) or not re.fullmatch(r'[a-f0-9-]{36}', operation)
            or not isinstance(prefix, list) or not 1 <= len(prefix) <= 64
            or any(type(tid) is not int or tid <= 0 for tid in prefix)
            or data.get('takeover_if_inactive') not in (None, False)
            or type(data.get('shuffle', False)) is not bool
            or not isinstance(data.get('device_name', ''), str) or len(data.get('device_name', '')) > 60):
        raise NativeError(400, 'invalid_request', 'Invalid cached selection.')
    history = data.get('cached_history_ids', [])
    if (not isinstance(history, list) or len(history) > 250
            or any(type(tid) is not int or not 0 < tid < 2**53 for tid in history)):
        raise NativeError(400, 'invalid_request', 'Invalid cached playback history.')
    for field in ('owner_epoch', 'expected_revision', 'expected_intent', 'expected_play_id'):
        if type(data.get(field)) is not int or not 0 <= data[field] < 2**53:
            raise NativeError(400, 'invalid_request', 'Invalid cached selection fence.')
    if 'expected_current_empty' in data and type(data['expected_current_empty']) is not bool:
        raise NativeError(400, 'invalid_request', 'Invalid cached current song.')
    if data.get('expected_current_empty') is True and 'expected_current' in data:
        raise NativeError(400, 'invalid_request', 'Invalid cached current song.')
    if data.get('expected_current_empty') is True:
        expected_current = None
    elif type(data.get('expected_current')) is int and data['expected_current'] > 0:
        expected_current = data['expected_current']
    else:
        raise NativeError(400, 'invalid_request', 'Invalid cached current song.')
    if 'track_id' in data and (type(data['track_id']) is not int or data['track_id'] != prefix[0]):
        raise NativeError(400, 'invalid_request', 'Invalid cached starting song.')
    device = listening.device(data)
    encoded = json.dumps(data, sort_keys=True, separators=(',', ':'), ensure_ascii=True).encode()
    if len(encoded) > 24 * 1024:
        raise NativeError(400, 'invalid_request', 'Cached selection is too large.')
    fingerprint = hashlib.sha256(encoded).hexdigest()

    def inspect():
        # load/public do not preview, reserve songs, write, or consume RNG.
        if authorize is not None:
            authorize()
        state = listening.load(uid)
        owner = listening.session(state)
        if owner['owner'] != device or owner['epoch'] != data['owner_epoch']:
            raise PlaybackConflict('Playback moved to another device.')
        receipt = state.get('_cached_playback_receipt')
        if receipt and receipt.get('id') == operation:
            if receipt.get('fingerprint') != fingerprint:
                raise PlaybackConflict('Cached request changed. Choose Play again.')
            return state, receipt
        if (owner['revision'] != data['expected_revision'] or owner['intent'] != data['expected_intent']
                or owner['play_id'] != data['expected_play_id'] or state['current'] != expected_current):
            raise PlaybackConflict('Playback changed before the cached selection was synchronized.')
        return state, None

    def result(state, receipt):
        value = snapshot(listening.public(state))
        value['cached_playback_receipt'] = {key: receipt[key] for key in
            ('id', 'prefix_ids', 'owner_epoch', 'queue_revision', 'current_track_id', 'intent', 'play_id')}
        return value

    with listening.a.lock:
        state, receipt = inspect()
        if receipt is not None:
            return result(state, receipt)
    prepared, command = _prepare_cached_selection(library, listening.a, uid, data, prefix)
    available_history = []
    for tid in history:
        try: library.track(tid)
        except (ValueError, LookupError): continue
        available_history.append(tid)
    with listening.a.lock:
        with listening.a.transaction():
            state, receipt = inspect()
            if receipt is not None:
                return result(state, receipt)
            # The public wrapper publishes after its own transaction. Use the
            # internal mutation here so no event escapes before this commit.
            listening._command(uid, command, cached_selection=prepared)
            state = listening.p.load(uid)
            owner = listening.session(state)
            if [state['current']] + state['upcoming'][:len(prefix) - 1] != prefix:
                raise PlaybackConflict('Cached queue changed before it could be synchronized.')
            receipt = {'id': operation, 'fingerprint': fingerprint, 'prefix_ids': list(prefix),
                       'owner_epoch': owner['epoch'], 'queue_revision': owner['revision'],
                       'current_track_id': state['current'], 'intent': owner['intent'], 'play_id': owner['play_id']}
            # Coalesced unsent transitions retain the bounded Previous stack.
            # This is not a claim of timed playback and writes no listening stats.
            state['history'] = (state['history'] + available_history)[-250:]
            state['_cached_playback_receipt'] = receipt
            state['last_transition'] = operation
            listening.a.db.execute('UPDATE player SET state=? WHERE user_id=?', (json.dumps(state), uid))
            value = result(state, receipt)
        if listening.events:
            listening.events.publish(uid)
        return value


def _prepare_cached_selection(library, accounts, uid, data, prefix):
    """Validate membership and freeze order outside the account writer lock."""
    from collections import Counter
    import secrets
    from . import native_library
    source = data.get('source')
    channel = station = context = None
    if source is not None:
        if ('ids' in data or not isinstance(source, dict) or set(source) != {'kind', 'id'}
                or not all(isinstance(v, str) for v in source.values())
                or len(source['id']) > (1024 if source['kind'] == 'catalog' else 200)):
            raise NativeError(400, 'invalid_request', 'Choose one cached playback source.')
        if source['kind'] in ('radio-track', 'radio-artist'):
            station = library.radio.describe(source['kind'].removeprefix('radio-'), source['id'])
            for tid in prefix:
                library.radio.start(station, tid)
            canonical = list(prefix)
            name = station.get('name') or 'Radio'
        else:
            item, canonical = native_library.selection(library, accounts, uid, source['kind'], source['id'])
            name = item.get('name') or item.get('title') or 'Library'
            if source['kind'] == 'channels':
                channel = source['id']
        context = {'kind': source['kind'], 'id': source['id'], 'name': str(name)[:200]}
    else:
        canonical = data.get('ids')
        if not isinstance(canonical, list) or not 1 <= len(canonical) <= 1000:
            raise NativeError(400, 'invalid_request', 'Choose 1–1000 songs.')
    if (not isinstance(canonical, list) or not canonical or len(canonical) > 50000
            or any(type(tid) is not int or tid <= 0 for tid in canonical)):
        raise NativeError(400, 'invalid_request', 'Invalid cached playback source.')
    if channel:
        members = set(canonical)
        if any(tid not in members for tid in prefix):
            raise NativeError(409, 'catalog_changed', 'A cached song is no longer in this channel.')
        ordered = list(prefix)
        ranks = list(range(len(ordered)))
    else:
        # Explicit target selection begins at that occurrence. Collection Play
        # without a target can start at a cached occurrence and retain the rest.
        if data.get('track_id') is not None and not data.get('shuffle'):
            if prefix[0] not in canonical:
                raise NativeError(409, 'catalog_changed', 'A cached song is no longer in this source.')
            canonical = canonical[canonical.index(prefix[0]):]
        remaining = Counter(canonical)
        for tid in prefix:
            if remaining[tid] <= 0:
                raise NativeError(409, 'catalog_changed', 'Cached queue membership changed.')
            remaining[tid] -= 1
        needed = Counter(prefix)
        head, tail = [], []
        positions = {}
        for rank, tid in enumerate(canonical):
            if needed[tid] > 0:
                positions.setdefault(tid, []).append(rank); needed[tid] -= 1
            else:
                tail.append((rank, tid))
        for tid in prefix:
            head.append((positions[tid].pop(0), tid))
        if data.get('shuffle'):
            secrets.SystemRandom().shuffle(tail)
        ranked = head + tail
        ordered = [tid for _, tid in ranked]; ranks = [rank for rank, _ in ranked]
    for tid in ordered:
        library.track(tid)
    command = {key: data[key] for key in ('action', 'device_id', 'device_name', 'owner_epoch', 'expected_revision') if key in data}
    command.update(expected_current=data.get('expected_current'), track_id=prefix[0],
                   shuffle=bool(data.get('shuffle')) and not channel and not station,
                   playback_context=context)
    if channel:
        command['channel'] = channel
    else:
        command['ids'] = ordered
    prepared = {'ids': ordered, 'channel': channel, 'station': station, 'ranks': ranks}
    return prepared, command


def queue_page(listening, uid, request_path):
    from urllib.parse import urlparse, parse_qs
    q = parse_qs(urlparse(request_path).query, keep_blank_values=True)
    if any(len(v) != 1 for v in q.values()):
        raise NativeError(400, 'invalid_request', 'Duplicate parameters.')
    try:
        offset = int(q.get('offset', ['0'])[0]); limit = int(q.get('limit', ['100'])[0])
        revision = q.get('revision', [None])[0]
        if not 0 <= offset <= 50000 or not 1 <= limit <= 100: raise ValueError()
    except ValueError:
        raise NativeError(400, 'invalid_request', 'Invalid queue page.') from None
    with listening.a.lock:
        state = listening.state(uid)
        current = state['listening']['revision']
        if (offset and revision is None) or (revision is not None and str(current) != revision):
            raise NativeError(409, 'playback_changed', 'Queue changed. Refresh it.')
        ids = state['upcoming']
        items = []
        for index in range(offset, min(len(ids), offset + limit)):
            try: track = listening.p.lib.track(ids[index])
            except ValueError: continue
            item = {k: track.get(k) for k in ('id','title','artist','album','artwork')}
            if 'release_year' in track:
                item['release_year'] = track['release_year']
            items.append({'index': index, 'track': item})
        return {'revision': current, 'total': len(ids), 'items': items,
                'next_offset': offset + limit if offset + limit < len(ids) else None}
