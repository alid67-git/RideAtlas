#!/usr/bin/env python3
"""Turn on CarPlay for this build when the signing profile allows it.

Apple grants the CarPlay entitlement per developer account. Signing with
the entitlement before that grant fails the whole iOS build, so CarPlay
stays off until a downloaded provisioning profile for BUNDLE_ID contains
`com.apple.developer.carplay-driving-task`.

Usage: python3 ios/enable_carplay.py BUNDLE_ID [--force]
"""
import plistlib
import re
import sys
from pathlib import Path

ENTITLEMENT = "com.apple.developer.carplay-driving-task"
IOS = Path(__file__).resolve().parent
PROFILE_DIRS = [
    Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
    Path.home() / "Library/MobileDevice/Provisioning Profiles",
]


def read_profile(path):
    data = path.read_bytes()
    start = data.find(b"<?xml")
    end = data.rfind(b"</plist>")
    if start < 0 or end < 0:
        return {}
    return plistlib.loads(data[start : end + len(b"</plist>")])


def profile_allows_carplay(bundle_id, dirs=PROFILE_DIRS):
    for folder in dirs:
        for path in Path(folder).glob("*.mobileprovision"):
            try:
                ents = read_profile(path).get("Entitlements", {})
            except Exception:
                continue
            app_id = ents.get("application-identifier", "")
            if app_id.split(".", 1)[-1] == bundle_id and ents.get(ENTITLEMENT):
                return True
    return False


def enable(ios=IOS):
    project = ios / "Runner.xcodeproj/project.pbxproj"
    text = project.read_text()
    if "CODE_SIGN_ENTITLEMENTS" not in text:
        text, count = re.subn(
            r"(\n(\s*)INFOPLIST_FILE = Runner/Info.plist;)",
            r"\n\2CODE_SIGN_ENTITLEMENTS = Runner/Runner-CarPlay.entitlements;\1",
            text,
        )
        if count == 0:
            sys.exit("Runner build settings not found in project.pbxproj")
        project.write_text(text)

    info_path = ios / "Runner/Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    configs = info["UIApplicationSceneManifest"]["UISceneConfigurations"]
    # The storyboard would create a second Flutter engine; SceneDelegate
    # attaches the shared one instead.
    for config in configs["UIWindowSceneSessionRoleApplication"]:
        config.pop("UISceneStoryboardFile", None)
    info.pop("UIMainStoryboardFile", None)
    configs["CPTemplateApplicationSceneSessionRoleApplication"] = [
        {
            "UISceneClassName": "CPTemplateApplicationScene",
            "UISceneConfigurationName": "CarPlay",
            "UISceneDelegateClassName": "RideAtlasCarPlaySceneDelegate",
        }
    ]
    info["RideAtlasCarPlayEnabled"] = True
    info_path.write_bytes(plistlib.dumps(info, sort_keys=False))


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__)
    if "--force" in argv or profile_allows_carplay(argv[1]):
        enable()
        print("CarPlay enabled for this build.")
    else:
        print(f"CarPlay skipped: no profile for {argv[1]} has {ENTITLEMENT}.")


if __name__ == "__main__":
    main(sys.argv)
