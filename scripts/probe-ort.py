#!/usr/bin/env python3
"""Only offer Core ML EP calibration if both sides of the Sherpa link support it."""
import pathlib, plistlib, subprocess, sys

root = pathlib.Path("Frameworks")
symbol = "_OrtSessionOptionsAppendExecutionProvider_CoreML"

def symbols(path):
    return subprocess.check_output(["xcrun","nm","-arch","arm64","-g",str(path)],
                                   text=True, stderr=subprocess.DEVNULL).splitlines()

def probe(sdk, sherpa, ort):
    directory = root/"Capabilities"/sdk
    directory.mkdir(parents=True, exist_ok=True)
    marker = directory/"module.modulemap"
    marker.unlink(missing_ok=True)
    try:
        if not any(s.endswith(" U "+symbol) for s in symbols(sherpa)):
            print(sdk, "Sherpa lacks the Core ML EP entry point. Keeping CPU execution.")
            return
        if not any(s.endswith(" T "+symbol) for s in symbols(ort)):
            print(sdk, "ONNX Runtime lacks the Core ML EP implementation. Keeping CPU execution.")
            return
    except (OSError, subprocess.CalledProcessError) as error:
        print(sdk, "Cannot inspect provider linkage",error)
        return
    (directory/"capability.h").write_text("#define ISCRIBR_COREML_LINKED 1\n")
    marker.write_text('module VerifiedSherpaCoreML { header "capability.h" export * }\n')
    print(sdk, "Verified Sherpa and ORT Core ML linkage. Enable calibration.")

def library(package, simulator):
    path = root/(package+".xcframework")
    for item in plistlib.loads((path/"Info.plist").read_bytes())["AvailableLibraries"]:
        if (item["SupportedPlatform"] == "ios" and "arm64" in item["SupportedArchitectures"]
            and (item.get("SupportedPlatformVariant") == "simulator") == simulator):
            binary = path/item["LibraryIdentifier"]/item.get("BinaryPath", item["LibraryPath"])
            if binary.suffix == ".framework":
                return binary/binary.stem
            return binary
    raise ValueError("Missing iOS slice in "+package)

if sys.argv[1] == "macosx":
    libs = root/"MacRuntime/lib"
    probe("macosx",libs/"libsherpa-onnx-c-api.dylib",libs/"libonnxruntime.dylib")
else:
    for simulator in [False, True]:
        probe("iphonesimulator" if simulator else "iphoneos",
              library("sherpa-onnx", simulator), library("onnxruntime", simulator))
