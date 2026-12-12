#!/usr/bin/env python3
"""Check the real built/exported app, not only the Swift shortcut declarations."""
import argparse
import json
import plistlib
from pathlib import Path

EXPECTED = frozenset({
    "ResumeMusicIntent", "ResumeAudiobookIntent", "ControlArrifyPlaybackIntent",
    "SetArrifySleepTimerIntent", "CancelArrifySleepTimerIntent",
    "SetArrifyNarrationSpeedIntent", "BookmarkArrifyAudiobookIntent",
    "PlayNamedContentIntent",
})


def verify(app: Path) -> dict:
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if (info.get("CFBundleIdentifier") != "com.robnets.arrify"
            or info.get("CFBundleDevelopmentRegion") != "en"
            or info.get("CFBundleDisplayName") != "Arrify"
            or "en" not in info.get("CFBundleLocalizations", [])):
        raise ValueError("Siri requires the expected app identity and declared English language")
    root = app / "Metadata.appintents"
    metadata = json.loads((root / "extract.actionsdata").read_text())
    shortcuts = metadata.get("autoShortcuts", [])
    if (len(shortcuts) != len(EXPECTED)
            or {item.get("actionIdentifier") for item in shortcuts} != EXPECTED
            or not EXPECTED <= metadata.get("actions", {}).keys()):
        raise ValueError("The packaged app does not contain all eight expected shortcuts")
    for shortcut in shortcuts:
        phrases = shortcut.get("phraseTemplates", [])
        if not phrases or any("${applicationName}" not in phrase.get("key", "") for phrase in phrases):
            raise ValueError("A shortcut is missing its app-specific trigger phrases")
    # Apple's processor can log an SSU error while xcodebuild still succeeds.
    # Definitions/YAML alone must never be mistaken for compiled voice assets.
    assets = sorted(path for path in root.rglob("*")
                    if path.is_file() and path.stat().st_size > 0
                    and ("nlu" in path.relative_to(root).parts or path.name == "nlu.appintents"))
    if not assets:
        raise ValueError("Compiled Siri voice assets are missing; inspect AppIntentsSSUTraining")
    return {"shortcuts": len(shortcuts), "language": "en",
            "voiceAssets": [str(path.relative_to(root)) for path in assets]}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    print("Verified packaged Siri shortcuts: " + json.dumps(verify(args.app), sort_keys=True))
