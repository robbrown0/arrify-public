import json
from pathlib import Path
import plistlib
import tempfile
import unittest

from verify_siri_metadata import EXPECTED, verify


class SiriMetadataTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.app = Path(self.temp.name) / "Arrify.app"
        self.root = self.app / "Metadata.appintents"
        self.root.mkdir(parents=True)
        self.info = {"CFBundleIdentifier": "com.robnets.arrify", "CFBundleDisplayName": "Arrify",
                     "CFBundleDevelopmentRegion": "en", "CFBundleLocalizations": ["en"]}
        self.metadata = {"actions": dict.fromkeys(EXPECTED, {}),
                         "autoShortcuts": [{"actionIdentifier": name, "phraseTemplates": [{"key": "Run in ${applicationName}"}]}
                                           for name in sorted(EXPECTED)]}
        self.asset = self.root / "nlu/en/nlu.appintents"
        self.asset.parent.mkdir(parents=True)
        self.asset.write_bytes(b"fixture-compiled-voice-model")
        self.write()

    def write(self):
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.info))
        (self.root / "extract.actionsdata").write_text(json.dumps(self.metadata))

    def test_accepts_expected_packaged_shortcuts_and_nonempty_voice_assets(self):
        result = verify(self.app)
        self.assertEqual(result["shortcuts"], 7)
        self.assertEqual(result["voiceAssets"], ["nlu/en/nlu.appintents"])

    def test_requires_language_metadata_even_without_translations(self):
        for key in ("CFBundleDevelopmentRegion", "CFBundleDisplayName", "CFBundleLocalizations"):
            previous = self.info.pop(key); self.write()
            with self.subTest(key=key), self.assertRaises(ValueError):
                verify(self.app)
            self.info[key] = previous

    def test_definitions_and_empty_training_yaml_cannot_replace_voice_assets(self):
        self.asset.unlink()
        (self.root / "root.ssu.yaml").write_text("corpuses:\n  training: []\n")
        with self.assertRaisesRegex(ValueError, "voice assets"):
            verify(self.app)

    def test_empty_voice_file_is_not_valid(self):
        self.asset.write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "voice assets"):
            verify(self.app)

    def test_rejects_missing_duplicate_or_extra_shortcuts(self):
        original = self.metadata["autoShortcuts"]
        for items in (original[:-1], original[:-1] + [original[0]], original + [original[0]]):
            self.metadata["autoShortcuts"] = items; self.write()
            with self.assertRaises(ValueError):
                verify(self.app)

    def test_rejects_missing_action_or_non_app_specific_phrase(self):
        original = self.metadata["actions"]
        self.metadata["actions"] = {}; self.write()
        with self.assertRaises(ValueError):
            verify(self.app)
        self.metadata["actions"] = original
        self.metadata["autoShortcuts"][0]["phraseTemplates"] = [{"key": "Pause"}]; self.write()
        with self.assertRaisesRegex(ValueError, "app-specific"):
            verify(self.app)
