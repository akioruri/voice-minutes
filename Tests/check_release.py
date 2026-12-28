"""Inspect unsigned or signed Release products. Pass the Xcode Build/Products folder."""
import plistlib
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
products = Path(sys.argv[1])
ios = products / "Release-iphoneos/Voice Minutes.app"
mac = products / "Release/Voice Minutes.app/Contents"
extension = ios / "PlugIns/RecordingActivityExtension.appex"


def plist(path):
    return plistlib.loads(path.read_bytes())


def strings(path):
    return plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", path]))


info = [plist(bundle / "Info.plist") for bundle in (ios, mac, extension)]
versions = {(p["CFBundleShortVersionString"], p["CFBundleVersion"]) for p in info}
assert len(versions) == 1, versions
assert info[0]["UIDeviceFamily"] == [1]
assert set(info[0]["UIBackgroundModes"]) == {"audio", "remote-notification"}
assert info[0]["NSSupportsLiveActivities"]
assert info[0]["CFBundleIdentifier"] == info[1]["CFBundleIdentifier"]
assert info[2]["CFBundleIdentifier"] == info[0]["CFBundleIdentifier"] + ".RecordingActivity"
policy = (root / "PRIVACY.md").read_text()
for bundle, data, resources in [(ios, info[0], ios), (mac, info[1], mac / "Resources")]:
    assert data["CFBundleDisplayName"] == "Voice Minutes"
    assert data["ITSAppUsesNonExemptEncryption"] is False
    manifest = plist(resources / "PrivacyInfo.xcprivacy")
    assert manifest["NSPrivacyTracking"] is False
    reasons = {item["NSPrivacyAccessedAPIType"]: item["NSPrivacyAccessedAPITypeReasons"]
               for item in manifest["NSPrivacyAccessedAPITypes"]}
    for category, reason in (("UserDefaults", "CA92.1"), ("FileTimestamp", "C617.1")):
        assert reason in reasons["NSPrivacyAccessedAPICategory" + category]
    for language in ("en", "zh-Hans", "ja"):
        folder = resources / (language + ".lproj")
        usage = strings(folder / "InfoPlist.strings")
        assert usage["NSMicrophoneUsageDescription"] and usage["NSSpeechRecognitionUsageDescription"]
        copy = strings(folder / "Localizable.strings")
        assert "## " + copy["privacy.title"] + "\n\n" + copy["privacy.body"] in policy
        for purpose in ("liveAudio", "audio", "meetingText", "prompt"):
            assert copy["consent." + purpose].count("%@") == 1
    print(bundle, versions, "privacy, localization and bundle checks passed")
