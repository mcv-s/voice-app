#!/usr/bin/env python3
"""Keep the native Mac target isolated from UIKit and the iPhone app extensions."""
from pathlib import Path
import hashlib

def ident(value): return hashlib.sha1(value.encode()).hexdigest()[:24].upper()
shared=['LiveHealth','GapDecoder','CaptionTimeline','ProgressiveRecognizer','SpeechDecoding','CachedSpeechStream','IndexedArchive','ArchiveCommit','InferencePolicy','InferenceRuntime','InferenceCalibration','AppStoragePaths','TranscriptModels','ExportBuilder','ZIPArchive','TranscriptDocument','SubtitleAlignment','SubtitleQualityReview','ModelLibrary','ModelStatusIcon','GGUFSpeechRecognizer','LinkedModelView','UploadTypes','ICloudSync','FileTranscriber','FileCheckpoint','TranscriptRefiner','CaptionEngine','CaptionError','StreamingRecognizer','MoonshineRecognizer','ParakeetEOURecognizer','SenseVoiceNeuralRecognizer','GraniteFeatures','GraniteEncoder','TrelisRecognizer','OfflineRecognizer','CaptionFormatter','TranscriptionProgressView','PlaybackGain','MediaPlayback','Vendor/FluidAudio/AudioMelSpectrogram','Vendor/FluidAudio/RnntDecoder','Vendor/FluidAudio/Tokenizer']
sources=['iScribr/'+p+'.swift' for p in shared]
resources=['iScribr/GraniteEncoder.graph','iScribr/ModelCatalog.json','iScribr/Licenses']
frameworks=['Frameworks/whisper.xcframework','Frameworks/crispasr.xcframework','Frameworks/MacRuntime/Moonshine.framework']
objects=[]
def obj(name,body):
 key=ident(name); objects.append(f'{key} = {{ {body} }};'); return key
refs=[]; builds={'sources':[],'resources':[],'frameworks':[],'embed':[]}
for kind,paths in [('sources',sources),('resources',resources),('frameworks',frameworks)]:
 for path in paths:
  typ='sourcecode.swift' if kind=='sources' else 'wrapper.xcframework' if path.endswith('.xcframework') else 'wrapper.framework' if path.endswith('.framework') else 'folder' if path.endswith('Licenses') else 'file' if path.endswith('.graph') else 'text.json'
  ref=obj(path,f'isa = PBXFileReference; lastKnownFileType = {typ}; path = "{path}"; sourceTree = SOURCE_ROOT;'); refs.append(ref)
  builds[kind].append(obj('build:'+path,f'isa = PBXBuildFile; fileRef = {ref};'))
  if kind=='frameworks': builds['embed'].append(obj('embed:'+path,f'isa = PBXBuildFile; fileRef = {ref}; settings = {{ ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy); }};'))
mac=obj('MacApp','isa = PBXFileSystemSynchronizedRootGroup; path = MacApp; sourceTree = SOURCE_ROOT; explicitFileTypes = {}; explicitFolders = ();')
product=obj('product','isa = PBXFileReference; explicitFileType = wrapper.application; path = iScribr.app; sourceTree = BUILT_PRODUCTS_DIR;')
products=obj('products',f'isa = PBXGroup; children = ({product}); name = Products; sourceTree = "<group>";')
root=obj('root',f'isa = PBXGroup; children = ({mac},{",".join(refs)},{products}); sourceTree = "<group>";')
phases=[]
for kind,isa in [('sources','PBXSourcesBuildPhase'),('resources','PBXResourcesBuildPhase'),('frameworks','PBXFrameworksBuildPhase')]: phases.append(obj(kind,f'isa = {isa}; buildActionMask = 2147483647; files = ({",".join(builds[kind])}); runOnlyForDeploymentPostprocessing = 0;'))
phases.append(obj('embedFrameworks',f'isa = PBXCopyFilesBuildPhase; name = "Embed Frameworks"; buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 10; files = ({",".join(builds["embed"])}); runOnlyForDeploymentPostprocessing = 0;'))
script='set -eu\nmkdir -p "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"\nfor library in libsherpa-onnx-c-api libonnxruntime; do\n  cp "$SRCROOT/Frameworks/MacRuntime/lib/$library.dylib" "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/"\n  if [ "$CODE_SIGNING_ALLOWED" != NO ]; then /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/$library.dylib"; fi\ndone\n'
import json
phases.append(obj('embedLibraries',f'isa = PBXShellScriptBuildPhase; name = "Embed Mac Speech Runtimes"; buildActionMask = 2147483647; files = (); inputPaths = (); outputPaths = (); shellPath = /bin/sh; shellScript = {json.dumps(script)}; runOnlyForDeploymentPostprocessing = 0;'))
settings='''SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 14.0; ARCHS = arm64; SUPPORTED_PLATFORMS = macosx; SWIFT_VERSION = 5.0; CLANG_ENABLE_MODULES = YES; ENABLE_USER_SCRIPT_SANDBOXING = NO; PRODUCT_NAME = iScribr; PRODUCT_BUNDLE_IDENTIFIER = "$(ISCRIBR_MAC_BUNDLE_ID)"; ISCRIBR_MAC_BUNDLE_ID = com.iscribr.app; MARKETING_VERSION = 0.7.0; CURRENT_PROJECT_VERSION = 18; INFOPLIST_FILE = Configuration/Mac/Info.plist; GENERATE_INFOPLIST_FILE = YES; ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon; CODE_SIGN_STYLE = Automatic; DEVELOPMENT_TEAM = R55CY7T4H5; CODE_SIGN_ENTITLEMENTS = Configuration/Mac/iScribr.entitlements; ENABLE_APP_SANDBOX = YES; ENABLE_HARDENED_RUNTIME = YES; LD_RUNPATH_SEARCH_PATHS = ("$(inherited)","@executable_path/../Frameworks"); FRAMEWORK_SEARCH_PATHS = ("$(inherited)","$(PROJECT_DIR)/Frameworks/MacRuntime"); LIBRARY_SEARCH_PATHS = ("$(inherited)","$(PROJECT_DIR)/Frameworks/MacRuntime/lib"); SWIFT_INCLUDE_PATHS = ("$(PROJECT_DIR)/Frameworks/MacRuntime/include","$(PROJECT_DIR)/Frameworks/Capabilities/macosx"); OTHER_LDFLAGS = ("$(inherited)","-lsherpa-onnx-c-api","-lonnxruntime","-liscribrtrelis","-lc++","-framework","Metal","-framework","MetalKit","-framework","Accelerate");'''
config=[]
for name in ['Debug','Release']:
 extra='SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG; SWIFT_OPTIMIZATION_LEVEL = "-Onone";' if name=='Debug' else 'SWIFT_OPTIMIZATION_LEVEL = "-O";'
 config.append(obj('config'+name,f'isa = XCBuildConfiguration; name = {name}; buildSettings = {{ {settings} {extra} }};'))
configs=obj('configs',f'isa = XCConfigurationList; buildConfigurations = ({",".join(config)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
target=obj('target',f'isa = PBXNativeTarget; name = iScribrMac; productName = iScribr; productType = "com.apple.product-type.application"; productReference = {product}; buildConfigurationList = {configs}; buildPhases = ({",".join(phases)}); fileSystemSynchronizedGroups = ({mac}); buildRules = (); dependencies = ();')
project=obj('project',f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 2700; }}; buildConfigurationList = {configs}; compatibilityVersion = "Xcode 16.0"; developmentRegion = en; knownRegions = (en,Base); mainGroup = {root}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({target}); preferredProjectObjectVersion = 77;')
p=Path('iScribrMac.xcodeproj'); (p/'xcshareddata/xcschemes').mkdir(parents=True,exist_ok=True)
(p/'project.pbxproj').write_text('// !$*UTF8*$!\n{archiveVersion = 1; classes = {}; objectVersion = 77; objects = {\n'+'\n'.join(objects)+f'\n}}; rootObject = {project};\n}}\n')
reference=f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="iScribr.app" BlueprintName="iScribrMac" ReferencedContainer="container:iScribrMac.xcodeproj"/>'
(p/'xcshareddata/xcschemes/iScribrMac.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?><Scheme version="1.3"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForRunning="YES" buildForTesting="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{reference}</BuildActionEntry></BuildActionEntries></BuildAction><LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></LaunchAction><ProfileAction buildConfiguration="Release"/><AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/></Scheme>''')
workspace=Path('iScribr.xcworkspace'); workspace.mkdir(exist_ok=True)
(workspace/'contents.xcworkspacedata').write_text('<?xml version="1.0" encoding="UTF-8"?><Workspace version="1.0"><FileRef location="group:iScribr.xcodeproj"/><FileRef location="group:iScribrMac.xcodeproj"/></Workspace>')
