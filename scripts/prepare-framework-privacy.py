#!/usr/bin/env python3
"""Install reviewed manifests in the locally packaged native runtimes before building."""
from pathlib import Path
import shutil

root = Path(__file__).resolve().parent.parent
for package, name in [("MoonshineIsolated", "Moonshine"), ("whisper", "whisper"), ("llama", "llama"), ("crispasr", "crispasr")]:
    frameworks = list((root / "Frameworks" / f"{package}.xcframework").glob(f"*/{name}.framework"))
    if not frameworks:
        raise SystemExit(f"Missing {package}.xcframework; run its setup script first.")
    for framework in frameworks:
        version = framework / "Versions" / "A"
        destination = version / "Resources" / "PrivacyInfo.xcprivacy" if version.is_dir() else framework / "PrivacyInfo.xcprivacy"
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / "Configuration" / "Privacy" / f"{name}.xcprivacy", destination)
        if version.is_dir():
            (framework / "PrivacyInfo.xcprivacy").unlink(missing_ok=True)
native_moonshine = root / "Frameworks" / "MacRuntime" / "Moonshine.framework" / "Versions" / "A" / "Resources"
if native_moonshine.is_dir():
    shutil.copyfile(root / "Configuration" / "Privacy" / "Moonshine.xcprivacy", native_moonshine / "PrivacyInfo.xcprivacy")
print("Native runtime privacy manifests installed.")
