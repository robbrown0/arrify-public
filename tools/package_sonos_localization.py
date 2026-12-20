#!/usr/bin/env python3
"""Package the canonical Sonos localization as a distinct, one-file download."""
import json
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


def main():
    root = Path(__file__).resolve().parents[1]
    source = root / 'web/assets/sonos/localization.json'
    raw = source.read_bytes()
    locales = json.loads(raw)
    for locale in locales.values():
        assert 1 <= len(locale['common']['service-summary']) <= 160
        for key in ('Error5Message', 'Error6Message'):
            assert 1 <= len(locale['integration'][key]) <= 125
    destination = root / 'docs/integrations/assets/arrify-sonos-localization-fix.zip'
    destination.parent.mkdir(parents=True, exist_ok=True)
    info = ZipInfo('arrify-sonos-localization-fix.json', (2026, 12, 20, 0, 0, 0))
    info.compress_type = ZIP_DEFLATED
    info.external_attr = 0o100644 << 16
    with ZipFile(destination, 'w') as archive:
        archive.writestr(info, raw)
    with ZipFile(destination) as archive:
        assert archive.namelist() == [info.filename]
        assert archive.read(info.filename) == raw
    print(destination.relative_to(root))


if __name__ == '__main__':
    main()
