#!/usr/bin/env python3
"""Only offer Core ML EP calibration if both sides of the Sherpa link support it."""
import hashlib, pathlib, plistlib, subprocess, sys, shutil

root = pathlib.Path("Frameworks")
symbol = "_OrtSessionOptionsAppendExecutionProvider_CoreML"

def symbols(path):
    return subprocess.check_output(["xcrun","nm","-arch","arm64","-g",str(path)],
                                   text=True, stderr=subprocess.DEVNULL).splitlines()

def probe(sdk, sherpa, ort):
    directory = root/"Capabilities"/sdk
    directory.mkdir(parents=True, exist_ok=True)
    # Pin the stable v18 C ABI. Both platforms already link a newer ORT.
    bridge = directory/"TrelisRuntime"
    bridge.mkdir(exist_ok=True)
    shutil.copyfile(pathlib.Path(__file__).with_name("TrelisRuntime.h"), bridge/"TrelisRuntime.h")
    (bridge/"module.modulemap").write_text('module TrelisRuntime { header "TrelisRuntime.h" export * }\n')
    module = directory/"WaveformRuntime"
    module.mkdir(exist_ok=True)
    header = module/"onnxruntime_c_api.h"
    digest = "1e12ca259f96f6311bc7a4f66d8c61a7c158eeb1c341dd39be9dd1ebf1ef5b75"
    if not header.exists() or hashlib.sha256(header.read_bytes()).hexdigest() != digest:
        subprocess.run(["curl","-fsSL","--retry","3",
            "https://raw.githubusercontent.com/microsoft/onnxruntime/v1.18.1/include/onnxruntime/core/session/onnxruntime_c_api.h",
            "-o",str(header)],check=True)
        if hashlib.sha256(header.read_bytes()).hexdigest() != digest:
            raise RuntimeError("Unexpected ONNX Runtime header")
    shutil.copyfile(pathlib.Path(__file__).with_name("WaveformRuntime.h"),module/"WaveformRuntime.h")
    (module/"module.modulemap").write_text('module WaveformRuntime [system] { header "WaveformRuntime.h" export * }\n')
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
