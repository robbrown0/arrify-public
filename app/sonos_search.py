"""Local, normalized SMAPI search; presentation grants only for returned rows."""
from itertools import islice, zip_longest

from .search import RankedIndex

CATEGORIES = (('all', 'All'), ('artists', 'Artists'), ('albums', 'Albums'),
              ('tracks', 'Songs'), ('playlists', 'Playlists'), ('stations', 'Stations'))


def hits(service, user, category, term, index, count):
    if category == 'tracks':
        with service.s.library.index_lock:
            search = getattr(service.s.library, 'search', None)
        # Current servers share their immutable native/web index. The fallback
        # supports older library adapters without introducing external lookups.
        ranked = search.tracks if search is not None else RankedIndex(
            service.rows(), ('title', 'artist', 'album', 'album_artist'))
        return ranked.search(term, index, count)
    if category in ('artists', 'albums'):
        kind = category[:-1]
        groups = {}
        for row in service.rows():
            groups.setdefault(service.group_id(row, kind), row)
        entries = [service.collection(user, kind, key, row.get(kind) or 'Unknown ' + kind, tid=row['id'])
                   for key, row in groups.items()]
    elif category == 'playlists':
        entries = [service.curated_entry(user, row) for row in service.curated_collections()]
        entries += [service.collection(user, 'playlist', row['id'], row['name'],
                    tid=row['track_ids'][0] if row['track_ids'] else None)
                    for row in service.visible_playlists(user).values()]
    elif category == 'stations':
        entries = [service.radio.program(user, row) for row in service.radio.channels(user)]
    else:
        raise LookupError('Unknown Sonos search category.')
    return RankedIndex(entries, ('title',)).search(term, index, count)


def page(service, user, category, term, index, count):
    """Filter/rank before paging, including a deterministic mixed All result."""
    if category == 'all':
        # Only row references are gathered here. Formatting, media metadata and
        # scoped artwork are deferred until after the single combined page.
        pages = [(key, hits(service, user, key, term, 0, index + count))
                 for key, _ in CATEGORIES if key != 'all']
        streams = [[(key, row) for row in found['items']] for key, found in pages]
        interleaved = (item for cycle in zip_longest(*streams) for item in cycle if item is not None)
        selected = list(islice(interleaved, index, index + count))
        total = sum(found['total'] for _, found in pages)
    else:
        found = hits(service, user, category, term, index, count)
        selected = [(category, row) for row in found['items']]
        total = found['total']
    metadata, collections, ordered = [], [], []
    for kind, row in selected:
        if kind == 'tracks':
            row = service.track(user, row['id'])
            metadata.append(row)
            ordered.append(('mediaMetadata', row))
        elif kind == 'stations':
            metadata.append(row)
            ordered.append(('mediaMetadata', row))
        else:
            row = service.present_collections(user, [row])[0]
            collections.append(row)
            ordered.append(('mediaCollection', row))
    result = {'index': index, 'count': len(selected), 'total': total}
    if metadata or category in ('tracks', 'stations'):
        result['mediaMetadata'] = metadata
    if collections or category not in ('tracks', 'stations'):
        result['mediaCollection'] = collections
    if category == 'all':
        result['_search_order'] = ordered
    return result
