"""Music playback metadata only. Never change the catalog title or media file."""
import datetime as dt
import re


def _year(value):
    # Only accept a year or a date, never guess from free text or a filename.
    if type(value) is int:
        return value if 1900 <= value <= dt.date.today().year else None
    if not isinstance(value, str) or not value:
        return None
    match = re.fullmatch(r'([0-9]{4})(?:-[0-9]{2}(?:-[0-9]{2})?)?', value.strip())
    if not match:
        return None
    parts = [int(part) for part in match[0].split('-')]
    try:
        date = dt.date(*(parts + [1] * (3 - len(parts))))
    except ValueError:
        return None
    return date.year if 1900 <= date.year <= dt.date.today().year else None


def recording_year(track, tags):
    """Prefer recording-level dates over the release date of this edition."""
    if track.get('catalog_date_source') in ('researched', 'recording-original'):
        return _year(track.get('catalog_year'))
    if tags.get('date_source') == 'original':
        return _year(tags.get('year'))
    # A reissue year alone says nothing about the original recording.
    if re.search(r'\b(?:complete|compilation|greatest|best of|anthology|collection|anniversary|remaster(?:ed)?|deluxe|live (?:at|in|from))\b',
                 track.get('album') or '', re.I) or re.search(r'\bremaster(?:ed)?\b', track.get('title') or '', re.I):
        return None
    return (_year(track.get('catalog_year')) or _year(track.get('year'))
            or _year(tags.get('year')))


def display_title(track, *, max_length=None):
    """Format only at a display boundary, keeping bounded metadata intact."""
    title = str(track.get('title') or '')
    year = track.get('release_year')
    if type(year) is int and 1900 <= year <= dt.date.today().year:
        suffix = f'({year})'
        name = title.strip()
        if name and not name.endswith(suffix):
            result = f'{name} {suffix}'
            if max_length is None or len(result) <= max_length:
                return result
    return title[:max_length]
