"""Render the source-backed Arrify overview as editable SVG and a PNG preview.

Run from any directory with Python and Pillow. No runtime data is read.
"""
from pathlib import Path
from html import escape
from math import atan2, cos, sin, pi
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent
WIDTH, HEIGHT = 2000, 1510
image = Image.new("RGB", (WIDTH, HEIGHT), "#f3f6fb")
draw = ImageDraw.Draw(image)
svg = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{WIDTH}" height="{HEIGHT}" viewBox="0 0 {WIDTH} {HEIGHT}">',
       '<title>Arrify implemented application architecture</title>',
       '<desc>Native iPhone and iPad playback, web client, Apple system integration, verified network routes, Python backend, storage, optional integrations, and release operations.</desc>',
       '<rect width="100%" height="100%" fill="#f3f6fb"/>']
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"


def text(x, y, value, size=19, color="#334155", bold=False):
    font = ImageFont.truetype(BOLD if bold else FONT, size)
    draw.text((x, y), value, fill=color, font=font, anchor="lt")
    svg.append(f'<text x="{x}" y="{y}" dominant-baseline="text-before-edge" font-family="DejaVu Sans, sans-serif" font-size="{size}" font-weight="{"700" if bold else "400"}" fill="{color}">{escape(value)}</text>')


def rect(x, y, w, h, fill="#ffffff", stroke="#d6deeb", radius=15):
    draw.rounded_rectangle((x, y, x+w, y+h), radius, fill, stroke, 2)
    svg.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{radius}" fill="{fill}" stroke="{stroke}" stroke-width="2"/>')


def panel(x, y, w, h, title, subtitle, tint="#e9f0fc"):
    rect(x, y, w, h, tint)
    text(x+24, y+17, title, 23, "#172a48", True)
    text(x+24, y+49, subtitle, 17, "#52637c")


def box(x, y, w, h, title, lines, accent="#2563eb", size=18):
    rect(x, y, w, h)
    draw.rounded_rectangle((x, y, x+6, y+h), 3, accent)
    svg.append(f'<rect x="{x}" y="{y}" width="6" height="{h}" rx="3" fill="{accent}"/>')
    text(x+18, y+14, title, 21, "#172a48", True)
    for index, line in enumerate(lines):
        text(x+18, y+46+index*25, line, size)


def arrow(points, color="#2563eb", width=3, dashed=False):
    if dashed:
        # Segments are orthogonal in this drawing.
        for first, last in zip(points, points[1:]):
            length = abs(last[0]-first[0]) + abs(last[1]-first[1])
            for offset in range(0, int(length), 14):
                a, b = offset/length, min(offset+8, length)/length
                draw.line([(first[0]+(last[0]-first[0])*a, first[1]+(last[1]-first[1])*a),
                           (first[0]+(last[0]-first[0])*b, first[1]+(last[1]-first[1])*b)], fill=color, width=width)
    else:
        draw.line(points, fill=color, width=width, joint="curve")
    x, y = points[-1]
    px, py = points[-2]
    angle = atan2(y-py, x-px)
    head = [(x, y), (x-11*cos(angle-pi/6), y-11*sin(angle-pi/6)),
            (x-11*cos(angle+pi/6), y-11*sin(angle+pi/6))]
    draw.polygon(head, fill=color)
    coords = " ".join(f"{a},{b}" for a, b in points)
    svg.append(f'<polyline points="{coords}" fill="none" stroke="{color}" stroke-width="{width}" stroke-linejoin="round"' + (' stroke-dasharray="8 6"' if dashed else '') + '/>')
    svg.append('<polygon points="' + " ".join(f"{a},{b}" for a, b in head) + f'" fill="{color}"/>')


text(40, 30, "ARRIFY", 41, "#11233e", True)
text(250, 42, "Implemented application architecture", 29, "#11233e", True)
text(42, 94, "One account listening state • one playback owner • local audio first • remote controls never start controller audio", 21)

panel(40, 140, 1120, 530, "NATIVE APP  |  iPhone + iPad", "Swift / SwiftUI • iOS 18+ • one shared app model for phone, tablet and CarPlay")
box(65, 220, 690, 90, "AppModel + SwiftUI screens", ["Browse, search, library, playlists, channels, settings and player"])
box(785, 220, 350, 90, "Shared app stores", ["Library • favorites • artwork"])
box(65, 340, 330, 130, "Music playback", ["PlaybackCoordinator", "AVQueuePlayer + recovery", "Ownership + pending transitions"])
box(425, 340, 330, 130, "Audiobook playback", ["AudiobookStore + AVPlayer", "Chapters, speed, progress", "Durable local progress + sync"])
box(785, 340, 350, 130, "Two separate audio stores", ["Music: temporary predictive cache", "Off / 256 MiB / 512 MiB / 1 GiB", "Books: persistent offline downloads"], "#0f938b", 17)
box(65, 510, 330, 130, "APIClient + ServerRouter", ["Keychain auth + refresh", "Verified enrolled endpoints", "Revisions, epochs + cancellation"])
box(425, 510, 330, 130, "Network resilience", ["NWPathMonitor + task metrics", "Wireless Insights: advisory input", "Selective Multipath + cache policy"], "#b77811", 17)
box(785, 510, 350, 130, "Local diagnostics", ["Bounded events + MetricKit", "Remote ring + immutable export", "Explicit sharing; no auto-upload"], "#64748b", 17)
arrow([(230,310),(230,340)])
arrow([(590,310),(590,340)])
arrow([(755,404),(785,404)], "#0f938b")
arrow([(590,510),(590,482),(960,482),(960,470)], "#b77811", dashed=True)

panel(1190, 140, 770, 530, "APPLE SYSTEM + DEVICE INTEGRATION", "System presentation and audio routing remain owned by Apple", "#e9f5f2")
box(1215, 220, 335, 130, "Local system controls", ["MediaPlayer Now Playing", "Lock Screen + remote commands", "CarPlay shares the app model"], "#0f938b", 17)
box(1580, 220, 355, 130, "Audio session + outputs", ["AVAudioSession lifecycle", "Speaker • Bluetooth • AirPlay", "Native route picker + volume"], "#0f938b", 17)
box(1215, 395, 335, 145, "Remote-media extension", ["NowPlaying framework • iOS 27+", "Scoped grant in shared Keychain", "Fresh local proof for commands", "Represents the other device"], "#0f938b", 17)
box(1580, 395, 355, 145, "Legacy remote controls", ["ActivityKit + App Intents", "Older supported systems", "Also guarded native fallback", "No controller audio / keepalive"], "#0f938b", 17)
box(1215, 575, 720, 65, "APNs: server → Apple → remote system presentation", [], "#0f938b")
arrow([(1382,575),(1382,540)], "#0f938b")
arrow([(1757,575),(1757,540)], "#0f938b")
arrow([(1550,285),(1580,285)], "#0f938b")
arrow([(1160,270),(1215,270)], "#0f938b")

panel(40, 720, 1920, 165, "NETWORK ACCESS", "Control requests and media bytes use authorized routes; local cached audio does not wait for the server", "#edf1f7")
box(65, 795, 270, 65, "Web / PWA client", [], "#64748b")
box(400, 795, 380, 65, "Verified direct home / LAN", [])
box(840, 795, 350, 65, "Public HTTPS / VPS Caddy", [])
box(1250, 795, 250, 65, "WireGuard tunnel", [])
box(1560, 795, 375, 65, "Arrify backend HTTP API", [])
arrow([(230,640),(230,696),(590,696),(590,795)])
arrow([(590,696),(1015,696),(1015,795)])
text(650, 674, "Configured route policy", 17, "#2563eb")
arrow([(1190,827),(1250,827)])
arrow([(1500,827),(1560,827)])
arrow([(780,827),(810,827),(810,876),(1747,876),(1747,860)])
arrow([(335,827),(365,827),(365,895),(1015,895),(1015,860)], "#64748b")

panel(40, 935, 1120, 365, "ARRIFY BACKEND  |  Python services", "One authoritative account/ownership model; bounded workers for expensive media work", "#eef0fc")
box(65, 1015, 330, 105, "Accounts + native auth", ["Sessions, refresh families, grants", "Authorization + revocation"], "#6554c0", 17)
box(425, 1015, 330, 105, "Listening + queue state", ["Playback owner, epoch, revision", "Ordered commands + heartbeats"], "#6554c0", 17)
box(785, 1015, 350, 105, "Catalog + library", ["Search, channels, playlists, history", "Artwork + collection metadata"], "#6554c0", 17)
box(65, 1160, 330, 105, "Remote coordination", ["LAN discovery proofs + sessions", "Scoped commands + APNs updates"], "#6554c0", 17)
box(425, 1160, 330, 105, "Audiobook service", ["Catalog, leases + progress sync", "Remote owner command mailbox"], "#6554c0", 17)
box(785, 1160, 350, 105, "Media delivery + workers", ["Manifests, grants + HTTP ranges", "Bounded render / artwork workers"], "#6554c0", 17)
arrow([(1747,885),(1747,910),(590,910),(590,935)])

panel(1190, 935, 770, 365, "STORAGE + EXTERNAL CONTENT", "Server data and device downloads have distinct lifetimes", "#f6f0e6")
box(1215, 1015, 720, 65, "SQLite: accounts, sessions, queue, library and progress", [], "#b77811")
box(1215, 1105, 720, 65, "Read-only NAS media + collection manifests", [], "#b77811")
box(1215, 1195, 720, 65, "Audiobook provider + bounded server media caches", [], "#b77811")
arrow([(1160,1047),(1215,1047)], "#b77811")
arrow([(1160,1137),(1215,1137)], "#b77811")
arrow([(1160,1227),(1215,1227)], "#b77811")

panel(40, 1335, 1120, 130, "OPTIONAL INTEGRATIONS", "Independent of local-first music playback", "#edf1f7")
text(65, 1415, "Apple Music / Spotify parties   •   private request/acquisition companion   •   external metadata", 19)
panel(1190, 1335, 770, 130, "BUILD + RELEASE OPERATIONS", "Ephemeral GitHub-hosted macOS runners", "#edf1f7")
text(1215, 1415, "Qualification → signing → TestFlight / App Store", 19)
text(1215, 1443, "Exact release symbols + UUIDs retained privately", 17)

text(42, 1484, "Source snapshot: stability candidate 338c131 • 2026-12-05 • implemented code ≠ physical qualification or production deployment", 16, "#52637c")
svg.append("</svg>")
ROOT.mkdir(parents=True, exist_ok=True)
(ROOT / "arrify-application-architecture.svg").write_text("\n".join(svg)+"\n")
image.save(ROOT / "arrify-application-architecture.png", optimize=True)
