#!/usr/bin/env python3
"""Check release packaging locally; Apple server-side validation is separate."""
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import zipfile
import re
from datetime import datetime, timezone


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def read_plist(path):
    return plistlib.loads(path.read_bytes())


def os_version(value):
    parts = tuple(int(part) for part in value.split("."))
    return parts + (0,) * (3 - len(parts))


def check(app, distribution):
    info = read_plist(app / "Info.plist")
    require(info["CFBundleIdentifier"] == "com.iscribr.app", "Wrong app identifier")
    require(info["CFBundleDisplayName"] == "iScribr", "Wrong app name")
    require(os_version(info["MinimumOSVersion"]) <= (16, 4, 0), "Deployment minimum excludes the iPhone X compatibility floor")
    capabilities = info.get("UIRequiredDeviceCapabilities", [])
    if isinstance(capabilities, dict):
        capabilities = [key for key, required in capabilities.items() if required]
    require(set(capabilities) <= {"arm64"}, "Unexpected hardware requirements; review for iPhone X")
    require(info.get("ITSAppUsesNonExemptEncryption") is False, "Missing encryption declaration")
    require(info.get("NSMicrophoneUsageDescription") and info.get("NSSpeechRecognitionUsageDescription"), "Missing permission copy")
    require(set(info.get("UIBackgroundModes", [])) == {"audio", "processing"}, "Unexpected background modes")
    require(info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"], "Expected an iOS-only package")
    require(set(info.get("UIDeviceFamily", [])) == {1, 2}, "Expected iPhone/iPad support")
    require(info.get("IScribrAppGroup") == "group.com.iscribr.app", "Wrong shared import group")
    require(info.get("IScribrURLScheme") == "iscribr", "QA URL scheme in release")
    tasks = set(info.get("BGTaskSchedulerPermittedIdentifiers", []))
    require({"com.iscribr.app.transcription.queue", "com.iscribr.app.transcription.shared"} <= tasks, "Missing background transcription task")
    document_types = info.get("CFBundleDocumentTypes", [])
    media_types = {uti for entry in document_types for uti in entry.get("LSItemContentTypes", [])}
    require({"public.audio", "public.movie", "public.mpeg-4-audio"} <= media_types, "Missing media document registration")
    require(info.get("LSSupportsOpeningDocumentsInPlace") is True, "Opening media in place must be enabled")
    require(info.get("NSSupportsLiveActivities") is True, "Live Activities disabled")
    require((app / "Assets.car").exists(), "Missing app artwork")
    require(not list(app.rglob("*.onnx")) and not list(app.rglob("*.gguf")) and all(p == app / "ListeningMode.wav" for p in app.rglob("*.wav")), "Unexpected model weights or QA fixtures")
    binary = (app / info["CFBundleExecutable"]).read_bytes()
    for argument in [b"--streaming-smoke-test", b"--microphone-fixture", b"--management-test", b"--preferences-test", b"--release-readiness-test", b"--upload-feature-test", b"--upload-deletion-test", b"--import-workflow-test", b"--background-upload-test"]:
        require(argument not in binary, "Debug harness in Release binary")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    signed = plistlib.loads(subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", str(app)], stderr=subprocess.DEVNULL))
    require("iCloud.com.iscribr.app" in signed.get("com.apple.developer.icloud-container-identifiers", []), "Missing signed iCloud container")
    require("CloudDocuments" in signed.get("com.apple.developer.icloud-services", []), "Missing signed iCloud Documents capability")
    require("group.com.iscribr.app" in signed.get("com.apple.security.application-groups", []), "Missing signed import App Group")
    if distribution:
        require(signed.get("com.apple.developer.icloud-container-environment") == "Production", "iCloud distribution must use Production")
    for name in ["MOONSHINE-LICENSE", "SHERPA-ONNX-LICENSE", "ONNXRUNTIME-LICENSE", "WHISPER-LICENSE", "LLAMA-LICENSE", "CrispASR-LICENSE", "CrispASR-THIRD-PARTY-NOTICES", "FluidAudio"]:
        require((app / (name + ".txt")).exists(), f"Missing license {name}")
    expected = {
        "NSPrivacyAccessedAPICategoryUserDefaults": "CA92.1",
        "NSPrivacyAccessedAPICategoryFileTimestamp": "C617.1",
        "NSPrivacyAccessedAPICategoryDiskSpace": "E174.1",
        "NSPrivacyAccessedAPICategorySystemBootTime": "35F9.1"
    }
    manifests = [app / "PrivacyInfo.xcprivacy"]
    manifests += [app / "Frameworks" / (name + ".framework") / "PrivacyInfo.xcprivacy" for name in ["Moonshine", "whisper", "llama", "crispasr"]]
    for manifest in manifests:
        privacy = read_plist(manifest)
        require(privacy.get("NSPrivacyTracking") is False, f"Unexpected tracking: {manifest}")
        require(privacy.get("NSPrivacyCollectedDataTypes") == [], f"Unexpected collection: {manifest}")
        reasons = {x["NSPrivacyAccessedAPIType"]: x["NSPrivacyAccessedAPITypeReasons"] for x in privacy["NSPrivacyAccessedAPITypes"]}
        needed = expected if manifest.parent == app else {k: v for k, v in expected.items() if k.endswith(("FileTimestamp", "SystemBootTime"))}
        require(all(v in reasons.get(k, []) for k, v in needed.items()), f"Missing privacy reasons: {manifest}")
    extensions = list((app / "PlugIns").glob("*.appex"))
    binaries = [(app, info["CFBundleExecutable"])]
    binaries += [(bundle, read_plist(bundle / "Info.plist")["CFBundleExecutable"]) for bundle in extensions]
    binaries += [(bundle, read_plist(bundle / "Info.plist")["CFBundleExecutable"]) for bundle in (app / "Frameworks").glob("*.framework")]
    minimums = {}
    for bundle, executable in binaries:
        binary_path = bundle / executable
        architectures = subprocess.check_output(["lipo", "-archs", str(binary_path)], text=True).split()
        require(architectures == ["arm64"], f"Expected baseline arm64 device binary: {binary_path}")
        build = subprocess.check_output(["xcrun", "vtool", "-show-build", str(binary_path)], text=True)
        match = re.search(r"\bminos\s+(\d+(?:\.\d+)*)", build)
        require(match is not None and re.search(r"^\s*platform\s+IOS\s*$", build, re.MULTILINE), f"Unexpected Mach-O platform/minimum: {binary_path}")
        require(os_version(match.group(1)) <= (16, 4, 0), f"Embedded binary requires newer than iOS 16.4: {binary_path}")
        bundle_info = read_plist(bundle / "Info.plist")
        if bundle_info.get("MinimumOSVersion"):
            require(os_version(bundle_info["MinimumOSVersion"]) <= (16, 4, 0), f"Embedded bundle excludes iOS 16.4: {bundle}")
        minimums[str(bundle.relative_to(app))] = match.group(1)
    imports = subprocess.check_output(["nm", "-m", str(app / info["CFBundleExecutable"])], text=True)
    for line in imports.splitlines():
        if "_OBJC_CLASS_$_BGContinuedProcessingTask" in line:
            require("weak" in line, "New background API must be weak-linked for iOS 16")
    expected_extensions = {
        "com.iscribr.app.RecordingActivity": "com.apple.widgetkit-extension"
    }
    require(len(extensions) == len(expected_extensions), "Unexpected extension count")
    seen = set()
    for bundle in extensions:
        extension = read_plist(bundle / "Info.plist")
        identifier = extension["CFBundleIdentifier"]
        require(identifier in expected_extensions and identifier not in seen, "Unexpected or duplicate extension")
        seen.add(identifier)
        require(extension["NSExtension"]["NSExtensionPointIdentifier"] == expected_extensions[identifier], "Wrong extension point")
        require(all(extension[k] == info[k] for k in ["CFBundleVersion", "CFBundleShortVersionString"]), "App/extension versions differ")
    profiles = []
    for bundle in [app, *extensions]:
        profile = plistlib.loads(subprocess.check_output(["security", "cms", "-D", "-i", str(bundle / "embedded.mobileprovision")]))
        entitlement = profile["Entitlements"]
        require(profile["TeamIdentifier"] == ["R55CY7T4H5"], "Wrong signing team")
        require(profile["ExpirationDate"].replace(tzinfo=timezone.utc) > datetime.now(timezone.utc), "Expired provisioning profile")
        bundle_info = read_plist(bundle / "Info.plist")
        require(entitlement.get("application-identifier") == "R55CY7T4H5." + bundle_info["CFBundleIdentifier"], "Provisioning App ID mismatch")
        if bundle == app:
            require("iCloud.com.iscribr.app" in entitlement.get("com.apple.developer.icloud-container-identifiers", []), "Provisioning profile lacks iCloud container")
        if bundle == app:
            require("group.com.iscribr.app" in entitlement.get("com.apple.security.application-groups", []), "Profile lacks import App Group")
        if distribution:
            require(not entitlement.get("get-task-allow", False), "Distribution profile permits debugging")
            require("ProvisionedDevices" not in profile and not profile.get("ProvisionsAllDevices"), "Not an App Store profile")
        profiles.append(dict(bundle=bundle.name, name=profile["Name"], expires=profile["ExpirationDate"].isoformat()))
    print(json.dumps(dict(passed=True, distribution=distribution, version=info["CFBundleShortVersionString"], build=info["CFBundleVersion"], minimum_ios=info["MinimumOSVersion"], binary_minimums=minimums, profiles=profiles), indent=2))


path = Path(sys.argv[1]).resolve()
if path.suffix == ".ipa":
    with tempfile.TemporaryDirectory(prefix="iscribr-validate-") as temp:
        with zipfile.ZipFile(path) as ipa:
            ipa.extractall(temp)
        apps = list((Path(temp) / "Payload").glob("*.app"))
        require(len(apps) == 1, "Expected one app in IPA")
        check(apps[0], distribution=True)
else:
    apps = list((path / "Products" / "Applications").glob("*.app"))
    require(len(apps) == 1, "Expected one app in archive")
    check(apps[0], distribution=False)
