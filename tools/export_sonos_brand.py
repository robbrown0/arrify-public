"""Export Arrify's native SVG master for the app and Sonos.

Development-only dependencies are pinned in requirements-brand.txt. Curves come
directly from the SVG master; monochrome marks never trace a raster boundary.
"""
from copy import deepcopy
from io import BytesIO
from pathlib import Path
import hashlib
import json
import xml.etree.ElementTree as E

import cairosvg
from fontTools.pens.boundsPen import BoundsPen
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
from fontTools.svgLib.path import parse_path
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / 'web/assets'
OUT = ASSETS / 'sonos'
SOURCE = ASSETS / 'arrify-mark.svg'
NS = 'http://www.w3.org/2000/svg'
BACKGROUND = '#091F2E'
SILHOUETTES = ('note-a', 'knuckle-guard', 'handle', 'blade', 'hand-guard')
E.register_namespace('', NS)


def number(value):
    return format(value, '.9g')


def outline(text):
    font = instantiateVariableFont(TTFont(ASSETS / 'fonts/outfit-latin-wght-normal.woff2'),
                                   {'wght': 600}, inplace=False)
    glyphs = font.getGlyphSet()
    cmap = font.getBestCmap()
    pen, bounds = SVGPathPen(glyphs), BoundsPen(glyphs)
    x = 0
    for char in text:
        glyph = glyphs[cmap[ord(char)]]
        transform = (1, 0, 0, -1, x, 0)
        glyph.draw(TransformPen(pen, transform))
        glyph.draw(TransformPen(bounds, transform))
        x += glyph.width
    return pen.getCommands(), bounds.bounds


def document(width, height, viewbox=None, basic=False):
    attrs = {'width': number(width), 'height': number(height),
             'viewBox': viewbox or f'0 0 {number(width)} {number(height)}'}
    if basic:
        attrs.update(version='1.1', baseProfile='basic')
    return E.Element('{' + NS + '}svg', attrs)


def path(parent, data, transform=None):
    attrs = {'fill': '#FFFFFF', 'd': data}
    if transform:
        attrs['transform'] = transform
    return E.SubElement(parent, '{' + NS + '}path', attrs)


def matrix(scale, x, y):
    return 'matrix(' + ' '.join(number(v) for v in (scale, 0, 0, scale, x, y)) + ')'


def write_svg(filename, node):
    filename.write_bytes(E.tostring(node, encoding='utf-8') + b'\n')


def main():
    master = E.parse(SOURCE).getroot()
    defs, mark = master.find('{' + NS + '}defs'), master.find('{' + NS + '}g')
    curves = {node.get('id'): node.get('d') for node in mark
              if node.tag == '{' + NS + '}path' and node.get('id') in SILHOUETTES}
    if set(curves) != set(SILHOUETTES):
        raise ValueError('SVG master is missing an intentional silhouette.')
    bounds = BoundsPen(None)
    for data in curves.values():
        parse_path(data, bounds)
    x0, y0, x1, y1 = bounds.bounds
    width, height = x1 - x0, y1 - y0

    def fitted(size, fraction=.94):
        scale = size * fraction / max(width, height)
        return matrix(scale, (size - width * scale) / 2 - x0 * scale,
                      (size - height * scale) / 2 - y0 * scale)

    def color(size, opaque):
        node = document(size, size)
        if opaque:
            E.SubElement(node, '{' + NS + '}rect',
                         {'width': str(size), 'height': str(size), 'fill': BACKGROUND})
        node.append(deepcopy(defs))
        group = deepcopy(mark)
        group.set('transform', fitted(size))
        node.append(group)
        # Supersample the original curves, then make the normal raster export.
        raster = cairosvg.svg2png(bytestring=E.tostring(node),
                                 output_width=size * 4, output_height=size * 4)
        return Image.open(BytesIO(raster)).convert('RGBA').resize(
            (size, size), Image.Resampling.LANCZOS).convert('RGB' if opaque else 'RGBA')

    def mono(node, transform):
        for name in SILHOUETTES:
            path(node, curves[name], transform)

    OUT.mkdir(exist_ok=True)
    color(1024, False).save(ASSETS / 'arrify-logo.png', optimize=True)
    for size, name in ((512, 'icon-512.png'), (192, 'icon-192.png'),
                       (180, 'apple-touch-icon.png')):
        color(size, True).save(ASSETS / name, optimize=True)
    color(512, True).save(ASSETS / 'arrify-mark.jpg', quality=95, subsampling=0)
    color(1024, True).save(ASSETS / 'arrify-icon-source.jpg', quality=95, subsampling=0)
    app_icon = ROOT / 'ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png'
    if app_icon.parent.is_dir():
        color(1024, True).save(app_icon, optimize=True)

    badge = document(40, 40, basic=True)
    mono(badge, fitted(40, .95))
    write_svg(OUT / 'badge.svg', badge)
    for size in (40, 400):
        node = document(size, size, viewbox='0 0 40 40', basic=True)
        E.SubElement(node, '{' + NS + '}rect',
                     {'width': '40', 'height': '40', 'fill': BACKGROUND})
        mono(node, fitted(40, .95))
        write_svg(OUT / f'service-logo-{size}.svg', node)
    for size in (20, 40, 80, 112, 200, 400):
        color(size, True).save(OUT / f'service-logo-{size}.png',
                               dpi=(72, 72), optimize=True)

    name, (nx0, ny0, nx1, ny1) = outline('Arrify')
    text_scale, mark_scale = 20 / (ny1 - ny0), 20 / height
    mark_width, gap = width * mark_scale, 4
    full_width = mark_width + gap + (nx1 - nx0) * text_scale
    full = document(full_width, 20, basic=True)
    mono(full, matrix(mark_scale, -x0 * mark_scale, -y0 * mark_scale))
    path(full, name, matrix(text_scale, mark_width + gap - nx0 * text_scale,
                           -ny0 * text_scale))
    write_svg(OUT / 'full-logo.svg', full)

    # Legacy app wordmark filename remains a square, borderless brand tile.
    wordmark = document(1024, 1024)
    E.SubElement(wordmark, '{' + NS + '}rect',
                 {'width': '1024', 'height': '1024', 'fill': BACKGROUND})
    scale = 920 / full_width
    group = E.SubElement(wordmark, '{' + NS + '}g',
                         {'transform': matrix(scale, 52, (1024 - 20 * scale) / 2)})
    for child in full:
        group.append(deepcopy(child))
    Image.open(BytesIO(cairosvg.svg2png(bytestring=E.tostring(wordmark)))).convert('RGB').save(
        ASSETS / 'arrify-wordmark.jpg', quality=95, subsampling=0)

    digest = hashlib.sha256(SOURCE.read_bytes()).hexdigest()
    (OUT / 'SOURCES.txt').write_text(
        'Canonical source: ../arrify-mark.svg\nSource SHA-256: ' + digest + '\n\n'
        'Generated by tools/export_sonos_brand.py. The A/music note and cutlass\n'
        'are native Bezier curves. No raster boundary or alpha contour is traced.\n'
        'The five intentional silhouettes are shared by the white badge and full\n'
        'logo. Badge ink occupies 38 of 40 units; the full logo is 20 units high\n'
        'with a four-unit mark-to-name gap and no outside padding.\n\n'
        'Color PNGs retain silver and gold on a solid opaque dark teal square,\n'
        'with no inner rounded frame, outside outline, or corner color spill.\n'
        'Service sizes: 20/40/80/112/200/400 pixels, 72 DPI. The client applies\n'
        'its own tile shape. White Basic SVG 1.1 exports contain only paths and\n'
        'the service background rectangle, without bitmaps, text, masks, filters,\n'
        'scripts or external resources. The name uses outlined Outfit weight 600\n'
        'under the SIL Open Font License; see ../fonts/outfit-OFL.txt.\n\n'
        'Sonos logo specifications: https://docs.sonos.com/docs/add-logos\n'
        'These assets do not imply Sonos certification.\n')
    print(json.dumps({'canonicalSourceSha256': digest, 'silhouetteCount': len(curves),
                      'fullLogoWidth': full_width, 'badgeInkSize': 38,
                      'servicePngSizes': [20, 40, 80, 112, 200, 400]}))


if __name__ == '__main__':
    main()
