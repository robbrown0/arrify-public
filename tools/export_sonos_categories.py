"""Render the native vector library icons for Sonos' large browse tiles."""
from pathlib import Path

import cairosvg

OUT = Path(__file__).resolve().parents[1] / 'web/assets/sonos'
ICONS = {
    'tracks': '<path d="M226 320V154l132-28v165M226 197l132-28"/><ellipse cx="190" cy="327" rx="36" ry="26"/><ellipse cx="322" cy="298" rx="36" ry="26"/>',
    'artists': '<circle cx="256" cy="192" r="55"/><path d="M143 365v-27c0-50 50-88 113-88s113 38 113 88v27"/>',
    'albums': '<rect x="151" y="171" width="211" height="205" rx="11"/><path d="M175 147h163M197 122h118"/><circle cx="256" cy="273" r="59"/><circle cx="256" cy="273" r="8"/>',
    'playlists': '<path d="M142 159h228M142 223h228M142 287h105M142 351h105M328 337V270l54-12"/><ellipse cx="302" cy="344" rx="26" ry="20"/>',
    'channels': '<path d="m208 379 48-132 48 132M224 334h64M233 302h46M190 282a93 93 0 0 1 0-132M322 150a93 93 0 0 1 0 132M153 319a145 145 0 0 1 0-206M359 113a145 145 0 0 1 0 206"/><circle cx="256" cy="216" r="19"/>',
}


def main():
    for name, drawing in ICONS.items():
        svg = ('<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 512 512">'
               '<rect width="512" height="512" fill="#435C6D"/>'
               '<g fill="none" stroke="#FFFFFF" stroke-width="17" stroke-linecap="round" stroke-linejoin="round">'
               + drawing + '</g></svg>\n')
        source = OUT / ('category-' + name + '.svg')
        source.write_text(svg)
        cairosvg.svg2png(bytestring=svg.encode(), write_to=str(source.with_suffix('.png')))


if __name__ == '__main__':
    main()
