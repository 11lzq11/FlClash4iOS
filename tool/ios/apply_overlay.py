#!/usr/bin/env python3
"""Apply the FlClash iOS overlay to a flutter-create generated ios/ tree.

Copies the overlay sources in, pins the deployment target and bundle ids,
adds the PacketTunnel app-extension target (statically linking
Frameworks/libconcord.a into both targets), and registers IosChannels in
the generated AppDelegate. Idempotent: a tree that already has the
PacketTunnel target is left alone.
"""
import hashlib
import plistlib
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "ios"
OVERLAY = ROOT / "ios_overlay"
PBX = IOS / "Runner.xcodeproj" / "project.pbxproj"

BUNDLE_ID = "com.follow.clash"
EXT_BUNDLE_ID = "com.follow.clash.PacketTunnel"
DEPLOYMENT_TARGET = "16.0"

# Dart dlsyms part of the C ABI, unreferenced at link time, so
# dead-strip drops it despite -force_load; export the whole ABI.
CONCORD_ABI = (
    "concord_start", "concord_set_platform_host", "concord_init_dart_api",
    "concord_open", "concord_open_callback", "concord_send",
    "concord_close", "concord_adopt_fd",
)
EXPORTED_FLAGS = "".join(
    f'"-Wl,-exported_symbol,_{name}", ' for name in CONCORD_ABI
)
LDFLAGS = (
    '("$(inherited)", "-force_load", "$(SRCROOT)/Frameworks/libconcord.a", '
    + EXPORTED_FLAGS
    + '"-lc++", "-lresolv", "-lsqlite3", "-framework", "Security", '
    '"-framework", "SystemConfiguration", "-framework", "NetworkExtension", '
    '"-framework", "Network")'
)


def oid(name: str) -> str:
    return hashlib.md5(("flclash-ios-" + name).encode()).hexdigest()[:24].upper()


IDS = {
    name: oid(name)
    for name in [
        "bf-ioschannels", "bf-concord-runner", "bf-provider", "bf-concord-ext",
        "bf-appex-embed", "bf-networkextension",
        "fr-ioschannels", "fr-concord-runner", "fr-provider", "fr-concord-ext",
        "fr-appex", "fr-runner-entitlements", "fr-ext-entitlements",
        "fr-ext-infoplist", "fr-networkextension",
        "group-packettunnel", "target-packettunnel", "phase-ext-sources",
        "phase-ext-frameworks", "phase-ext-resources", "phase-embed",
        "proxy-packettunnel", "dep-packettunnel",
        "cfg-ext-debug", "cfg-ext-release", "cfg-ext-profile", "cfglist-ext",
    ]
}


def block_span(text: str, object_id: str) -> tuple[int, int]:
    match = re.search(rf"\b{object_id}\b[^=]*=\s*{{", text)
    if not match:
        raise SystemExit(f"object {object_id} not found in project.pbxproj")
    start = match.start()
    depth = 0
    for index in range(match.end() - 1, len(text)):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                end = index + 1
                if end < len(text) and text[end] == ";":
                    end += 1
                return start, end
    raise SystemExit(f"unbalanced block for {object_id}")


def get_block(text: str, object_id: str) -> str:
    start, end = block_span(text, object_id)
    return text[start:end]


def replace_block(text: str, object_id: str, new_block: str) -> str:
    start, end = block_span(text, object_id)
    return text[:start] + new_block + text[end:]


def insert_after_section(text: str, section: str, addition: str) -> str:
    marker = f"/* Begin {section} section */"
    if marker not in text:
        # A section the template does not have yet: add it before the
        # project object section.
        anchor = "/* Begin PBXProject section */"
        addition = f"{marker}\n{addition}\t\t/* End {section} section */\n\n\t\t"
        return text.replace(anchor, addition + anchor, 1)
    return text.replace(marker, marker + "\n" + addition, 1)


def list_items(block: str, key: str) -> list[str]:
    match = re.search(rf"{key} = \((.*?)\);", block, re.S)
    if not match:
        return []
    return re.findall(r"\b([0-9A-F]{24})\b", match.group(1))


def add_to_list(block: str, key: str, entry: str) -> str:
    match = re.search(rf"({key} = \(\n)", block)
    if not match:
        raise SystemExit(f"list {key} not found in block:\n{block}")
    return block[: match.end()] + f"\t\t\t\t{entry},\n" + block[match.end():]


def find_target(text: str, name: str) -> str:
    for match in re.finditer(r"\b([0-9A-F]{24}) /\* ([^*]+) \*/ = \{\n\t\t\tisa = PBXNativeTarget;", text):
        if match.group(2).strip() == name:
            return match.group(1)
    raise SystemExit(f"target {name} not found")


def config_ids(text: str, target_id: str) -> list[str]:
    target = get_block(text, target_id)
    match = re.search(r"buildConfigurationList = ([0-9A-F]{24})", target)
    if not match:
        raise SystemExit("target has no buildConfigurationList")
    return list_items(get_block(text, match.group(1)), "buildConfigurations")


def set_setting(block: str, key: str, value: str) -> str:
    pattern = re.compile(rf"(?m)^(\t+){key} = .*;$")
    if pattern.search(block):
        return pattern.sub(rf"\g<1>{key} = {value};", block, count=1)
    match = re.search(r"buildSettings = \{\n", block)
    if not match:
        raise SystemExit(f"no buildSettings in block:\n{block}")
    indent = "\t\t\t\t"
    return block[: match.end()] + f"{indent}{key} = {value};\n" + block[match.end():]


def copy_overlay() -> None:
    copies = [
        ("Runner/IosChannels.swift", "Runner/IosChannels.swift"),
        ("Shared/ConcordCore.swift", "Runner/ConcordCore.swift"),
        ("Runner/Runner.entitlements", "Runner/Runner.entitlements"),
        ("PacketTunnel/PacketTunnelProvider.swift", "PacketTunnel/PacketTunnelProvider.swift"),
        ("Shared/ConcordCore.swift", "PacketTunnel/ConcordCore.swift"),
        ("PacketTunnel/Info.plist", "PacketTunnel/Info.plist"),
        ("PacketTunnel/PacketTunnel.entitlements", "PacketTunnel/PacketTunnel.entitlements"),
    ]
    for source, dest in copies:
        target = IOS / dest
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(OVERLAY / source, target)


def patch_podfile() -> None:
    podfile = IOS / "Podfile"
    if not podfile.exists():
        return
    text = podfile.read_text()
    text = re.sub(
        r"#?\s*platform :ios, '[^']*'",
        f"platform :ios, '{DEPLOYMENT_TARGET}'",
        text,
        count=1,
    )
    if "IPHONEOS_DEPLOYMENT_TARGET" not in text:
        hook = (
            "\npost_install do |installer|\n"
            "  installer.pods_project.targets.each do |target|\n"
            "    target.build_configurations.each do |config|\n"
            f"      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '{DEPLOYMENT_TARGET}'\n"
            "    end\n"
            "  end\n"
            "end\n"
        )
        text += hook
    podfile.write_text(text)


def patch_info_plist() -> None:
    path = IOS / "Runner" / "Info.plist"
    with path.open("rb") as handle:
        info = plistlib.load(handle)
    info["CFBundleDisplayName"] = "FlClash"
    info["ITSAppUsesNonExemptEncryption"] = False
    info.setdefault(
        "NSLocalNetworkUsageDescription",
        "FlClash uses the local network to reach proxies and devices on your LAN.",
    )
    info.setdefault(
        "NSCameraUsageDescription",
        "FlClash uses the camera to scan subscription QR codes.",
    )
    info.setdefault(
        "NSPhotoLibraryUsageDescription",
        "FlClash reads QR codes and profile files from your photo library.",
    )
    with path.open("wb") as handle:
        plistlib.dump(info, handle)


def patch_app_delegate() -> None:
    path = IOS / "Runner" / "AppDelegate.swift"
    text = path.read_text()
    if "IosChannels.register" in text:
        return
    # The implicit engine exists only in didInitializeImplicitFlutterEngine;
    # a registrar taken in didFinishLaunchingWithOptions is nil there.
    registration = (
        "    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: \"IosChannels\") {\n"
        "      IosChannels.register(with: registrar)\n"
        "    }\n"
    )
    anchor = re.search(
        r"(?m)^(\s*)GeneratedPluginRegistrant\.register\(with: engineBridge\.pluginRegistry\)\n",
        text,
    )
    if anchor:
        text = text[: anchor.end()] + registration + text[anchor.end():]
    else:
        fallback = (
            "    if let registrar = self.registrar(forPlugin: \"IosChannels\") {\n"
            "      IosChannels.register(with: registrar)\n"
            "    }\n"
        )
        anchor = re.search(r"(?m)^(\s*)return super\.application\(", text)
        if not anchor:
            raise SystemExit("AppDelegate.swift has no registration anchor to patch")
        text = text[: anchor.start()] + fallback + text[anchor.start():]
    path.write_text(text)


def patch_project() -> None:
    text = PBX.read_text()
    if IDS["target-packettunnel"] in text:
        # Already patched tree: still refresh OTHER_LDFLAGS so flag
        # changes here reach the committed project.
        text, count = re.subn(
            r"OTHER_LDFLAGS = \([^;]*libconcord\.a[^;]*\);",
            f"OTHER_LDFLAGS = {LDFLAGS};",
            text,
        )
        # The committed project ships a fixed deployment target; keep it in
        # step with DEPLOYMENT_TARGET so a lower floor reaches the build.
        text = re.sub(
            r"IPHONEOS_DEPLOYMENT_TARGET = [0-9.]+;",
            f"IPHONEOS_DEPLOYMENT_TARGET = {DEPLOYMENT_TARGET};",
            text,
        )
        PBX.write_text(text)
        print(f"PacketTunnel target already present; refreshed {count} OTHER_LDFLAGS")
        return

    runner_id = find_target(text, "Runner")
    runner = get_block(text, runner_id)
    phase_ids = list_items(runner, "buildPhases")
    sources_id = None
    for phase_id in phase_ids:
        phase = get_block(text, phase_id)
        if "isa = PBXSourcesBuildPhase" in phase:
            sources_id = phase_id
    if sources_id is None:
        raise SystemExit("Runner has no sources phase")

    # Build files and file references.
    build_files = (
        f"\t\t{IDS['bf-ioschannels']} /* IosChannels.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {IDS['fr-ioschannels']} /* IosChannels.swift */; }};\n"
        f"\t\t{IDS['bf-concord-runner']} /* ConcordCore.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {IDS['fr-concord-runner']} /* ConcordCore.swift */; }};\n"
        f"\t\t{IDS['bf-provider']} /* PacketTunnelProvider.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {IDS['fr-provider']} /* PacketTunnelProvider.swift */; }};\n"
        f"\t\t{IDS['bf-concord-ext']} /* ConcordCore.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {IDS['fr-concord-ext']} /* ConcordCore.swift */; }};\n"
        f"\t\t{IDS['bf-appex-embed']} /* PacketTunnel.appex in Embed App Extensions */ = {{isa = PBXBuildFile; fileRef = {IDS['fr-appex']} /* PacketTunnel.appex */; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};\n"
        f"\t\t{IDS['bf-networkextension']} /* NetworkExtension.framework in Frameworks */ = {{isa = PBXBuildFile; fileRef = {IDS['fr-networkextension']} /* NetworkExtension.framework */; }};\n"
    )
    text = insert_after_section(text, "PBXBuildFile", build_files)

    file_refs = (
        f"\t\t{IDS['fr-ioschannels']} /* IosChannels.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = IosChannels.swift; sourceTree = \"<group>\"; }};\n"
        f"\t\t{IDS['fr-concord-runner']} /* ConcordCore.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = ConcordCore.swift; sourceTree = \"<group>\"; }};\n"
        f"\t\t{IDS['fr-runner-entitlements']} /* Runner.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = Runner.entitlements; sourceTree = \"<group>\"; }};\n"
        f"\t\t{IDS['fr-provider']} /* PacketTunnelProvider.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = PacketTunnelProvider.swift; sourceTree = \"<group>\"; }};\n"
        f"\t\t{IDS['fr-concord-ext']} /* ConcordCore.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = ConcordCore.swift; sourceTree = \"<group>\"; }};\n"
        f"\t\t{IDS['fr-ext-infoplist']} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};\n"
        f"\t\t{IDS['fr-ext-entitlements']} /* PacketTunnel.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = PacketTunnel.entitlements; sourceTree = \"<group>\"; }};\n"
        f"\t\t{IDS['fr-appex']} /* PacketTunnel.appex */ = {{isa = PBXFileReference; explicitFileType = \"wrapper.app-extension\"; includeInIndex = 0; path = PacketTunnel.appex; sourceTree = BUILT_PRODUCTS_DIR; }};\n"
        f"\t\t{IDS['fr-networkextension']} /* NetworkExtension.framework */ = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; name = NetworkExtension.framework; path = System/Library/Frameworks/NetworkExtension.framework; sourceTree = SDKROOT; }};\n"
    )
    text = insert_after_section(text, "PBXFileReference", file_refs)

    # Groups: PacketTunnel group, Runner group children, Products, main group.
    ext_group = (
        f"\t\t{IDS['group-packettunnel']} /* PacketTunnel */ = {{\n"
        "\t\t\tisa = PBXGroup;\n"
        "\t\t\tchildren = (\n"
        f"\t\t\t\t{IDS['fr-provider']} /* PacketTunnelProvider.swift */,\n"
        f"\t\t\t\t{IDS['fr-concord-ext']} /* ConcordCore.swift */,\n"
        f"\t\t\t\t{IDS['fr-ext-infoplist']} /* Info.plist */,\n"
        f"\t\t\t\t{IDS['fr-ext-entitlements']} /* PacketTunnel.entitlements */,\n"
        "\t\t\t);\n"
        "\t\t\tpath = PacketTunnel;\n"
        "\t\t\tsourceTree = \"<group>\";\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXGroup", ext_group)

    for match in re.finditer(r"\b([0-9A-F]{24}) /\* ([^*]+) \*/ = \{\n\t\t\tisa = PBXGroup;", text):
        group_id, name = match.group(1), match.group(2).strip()
        block = get_block(text, group_id)
        if name == "Runner" and "path = Runner;" in block:
            for entry in [
                f"{IDS['fr-ioschannels']} /* IosChannels.swift */",
                f"{IDS['fr-concord-runner']} /* ConcordCore.swift */",
                f"{IDS['fr-runner-entitlements']} /* Runner.entitlements */",
            ]:
                block = add_to_list(block, "children", entry)
            text = replace_block(text, group_id, block)
        elif name == "Products":
            block = add_to_list(block, "children", f"{IDS['fr-appex']} /* PacketTunnel.appex */")
            text = replace_block(text, group_id, block)

    project_match = re.search(r"mainGroup = ([0-9A-F]{24})", text)
    if project_match:
        main_group = get_block(text, project_match.group(1))
        main_group = add_to_list(
            main_group, "children", f"{IDS['group-packettunnel']} /* PacketTunnel */")
        text = replace_block(text, project_match.group(1), main_group)

    # Extension build phases.
    phases = (
        f"\t\t{IDS['phase-ext-sources']} /* Sources */ = {{\n"
        "\t\t\tisa = PBXSourcesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        f"\t\t\t\t{IDS['bf-provider']} /* PacketTunnelProvider.swift in Sources */,\n"
        f"\t\t\t\t{IDS['bf-concord-ext']} /* ConcordCore.swift in Sources */,\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXSourcesBuildPhase", phases)
    frameworks_phase = (
        f"\t\t{IDS['phase-ext-frameworks']} /* Frameworks */ = {{\n"
        "\t\t\tisa = PBXFrameworksBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        f"\t\t\t\t{IDS['bf-networkextension']} /* NetworkExtension.framework in Frameworks */,\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXFrameworksBuildPhase", frameworks_phase)
    resources_phase = (
        f"\t\t{IDS['phase-ext-resources']} /* Resources */ = {{\n"
        "\t\t\tisa = PBXResourcesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXResourcesBuildPhase", resources_phase)
    embed_phase = (
        f"\t\t{IDS['phase-embed']} /* Embed App Extensions */ = {{\n"
        "\t\t\tisa = PBXCopyFilesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tdstPath = \"\";\n"
        "\t\t\tdstSubfolderSpec = 13;\n"
        "\t\t\tfiles = (\n"
        f"\t\t\t\t{IDS['bf-appex-embed']} /* PacketTunnel.appex in Embed App Extensions */,\n"
        "\t\t\t);\n"
        "\t\t\tname = \"Embed App Extensions\";\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXCopyFilesBuildPhase", embed_phase)

    # Runner sources gain the channel and core bridge files.
    sources = get_block(text, sources_id)
    for entry in [
        f"{IDS['bf-ioschannels']} /* IosChannels.swift in Sources */",
        f"{IDS['bf-concord-runner']} /* ConcordCore.swift in Sources */",
    ]:
        sources = add_to_list(sources, "files", entry)
    text = replace_block(text, sources_id, sources)

    # Target dependency Runner -> PacketTunnel.
    project_id_match = re.search(
        r"\b([0-9A-F]{24}) /\* Project object \*/ = \{", text)
    project_id = project_id_match.group(1) if project_id_match else runner_id
    proxy = (
        f"\t\t{IDS['proxy-packettunnel']} /* PBXContainerItemProxy */ = {{\n"
        "\t\t\tisa = PBXContainerItemProxy;\n"
        f"\t\t\tcontainerPortal = {project_id} /* Project object */;\n"
        "\t\t\tproxyType = 1;\n"
        f"\t\t\tremoteGlobalIDString = {IDS['target-packettunnel']};\n"
        "\t\t\tremoteInfo = PacketTunnel;\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXContainerItemProxy", proxy)
    dependency = (
        f"\t\t{IDS['dep-packettunnel']} /* PBXTargetDependency */ = {{\n"
        "\t\t\tisa = PBXTargetDependency;\n"
        f"\t\t\ttarget = {IDS['target-packettunnel']} /* PacketTunnel */;\n"
        f"\t\t\ttargetProxy = {IDS['proxy-packettunnel']} /* PBXContainerItemProxy */;\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXTargetDependency", dependency)

    # Extension target.
    ext_target = (
        f"\t\t{IDS['target-packettunnel']} /* PacketTunnel */ = {{\n"
        "\t\t\tisa = PBXNativeTarget;\n"
        f"\t\t\tbuildConfigurationList = {IDS['cfglist-ext']} /* Build configuration list for PBXNativeTarget \"PacketTunnel\" */;\n"
        "\t\t\tbuildPhases = (\n"
        f"\t\t\t\t{IDS['phase-ext-sources']} /* Sources */,\n"
        f"\t\t\t\t{IDS['phase-ext-frameworks']} /* Frameworks */,\n"
        f"\t\t\t\t{IDS['phase-ext-resources']} /* Resources */,\n"
        "\t\t\t);\n"
        "\t\t\tbuildRules = (\n"
        "\t\t\t);\n"
        "\t\t\tdependencies = (\n"
        "\t\t\t);\n"
        "\t\t\tname = PacketTunnel;\n"
        "\t\t\tproductName = PacketTunnel;\n"
        f"\t\t\tproductReference = {IDS['fr-appex']} /* PacketTunnel.appex */;\n"
        "\t\t\tproductType = \"com.apple.product-type.app-extension\";\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "PBXNativeTarget", ext_target)

    # Runner target: embed phase + dependency.
    runner = get_block(text, runner_id)
    runner = add_to_list(runner, "buildPhases", f"{IDS['phase-embed']} /* Embed App Extensions */")
    if "dependencies = (\n\t\t\t);" in runner:
        runner = runner.replace(
            "dependencies = (\n\t\t\t);",
            f"dependencies = (\n\t\t\t\t{IDS['dep-packettunnel']} /* PBXTargetDependency */,\n\t\t\t);",
            1,
        )
    else:
        runner = add_to_list(runner, "dependencies", f"{IDS['dep-packettunnel']} /* PBXTargetDependency */")
    text = replace_block(text, runner_id, runner)

    # Project targets list.
    project = get_block(text, project_id)
    project = add_to_list(project, "targets", f"{IDS['target-packettunnel']} /* PacketTunnel */")
    text = replace_block(text, project_id, project)

    # Extension build configurations.
    ldflags = LDFLAGS
    ext_configs = ""
    for key, name in [("cfg-ext-debug", "Debug"), ("cfg-ext-release", "Release"),
                      ("cfg-ext-profile", "Profile")]:
        ext_configs += (
            f"\t\t{IDS[key]} /* {name} */ = {{\n"
            "\t\t\tisa = XCBuildConfiguration;\n"
            "\t\t\tbuildSettings = {\n"
            "\t\t\t\tCLANG_ENABLE_MODULES = YES;\n"
            "\t\t\t\tCODE_SIGN_ENTITLEMENTS = PacketTunnel/PacketTunnel.entitlements;\n"
            "\t\t\t\tCODE_SIGNING_ALLOWED = NO;\n"
            "\t\t\t\tCODE_SIGNING_REQUIRED = NO;\n"
            "\t\t\t\tCURRENT_PROJECT_VERSION = 1;\n"
            "\t\t\t\tGENERATE_INFOPLIST_FILE = NO;\n"
            "\t\t\t\tINFOPLIST_FILE = PacketTunnel/Info.plist;\n"
            f"\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = {DEPLOYMENT_TARGET};\n"
            "\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (\n"
            "\t\t\t\t\t\"$(inherited)\",\n"
            "\t\t\t\t\t\"@executable_path/Frameworks\",\n"
            "\t\t\t\t\t\"@executable_path/../../Frameworks\",\n"
            "\t\t\t\t);\n"
            f"\t\t\t\tLIBRARY_SEARCH_PATHS = (\"$(inherited)\", \"$(SRCROOT)/Frameworks\");\n"
            "\t\t\t\tMARKETING_VERSION = 1.0;\n"
            f"\t\t\t\tOTHER_LDFLAGS = {ldflags};\n"
            f"\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = {EXT_BUNDLE_ID};\n"
            "\t\t\t\tPRODUCT_NAME = \"$(TARGET_NAME)\";\n"
            "\t\t\t\tSKIP_INSTALL = YES;\n"
            "\t\t\t\tSWIFT_VERSION = 5.0;\n"
            "\t\t\t\tTARGETED_DEVICE_FAMILY = \"1,2\";\n"
            "\t\t\t};\n"
            f"\t\t\tname = {name};\n"
            "\t\t};\n"
        )
    text = insert_after_section(text, "XCBuildConfiguration", ext_configs)
    cfglist = (
        f"\t\t{IDS['cfglist-ext']} /* Build configuration list for PBXNativeTarget \"PacketTunnel\" */ = {{\n"
        "\t\t\tisa = XCConfigurationList;\n"
        "\t\t\tbuildConfigurations = (\n"
        f"\t\t\t\t{IDS['cfg-ext-debug']} /* Debug */,\n"
        f"\t\t\t\t{IDS['cfg-ext-release']} /* Release */,\n"
        f"\t\t\t\t{IDS['cfg-ext-profile']} /* Profile */,\n"
        "\t\t\t);\n"
        "\t\t\tdefaultConfigurationIsVisible = 0;\n"
        "\t\t\tdefaultConfigurationName = Release;\n"
        "\t\t};\n"
    )
    text = insert_after_section(text, "XCConfigurationList", cfglist)

    # Runner configurations: bundle id, entitlements, deployment target, core.
    for cfg_id in config_ids(text, runner_id):
        block = get_block(text, cfg_id)
        block = set_setting(block, "PRODUCT_BUNDLE_IDENTIFIER", BUNDLE_ID)
        block = set_setting(block, "IPHONEOS_DEPLOYMENT_TARGET", DEPLOYMENT_TARGET)
        block = set_setting(block, "CODE_SIGN_ENTITLEMENTS", "Runner/Runner.entitlements")
        block = set_setting(block, "CODE_SIGNING_ALLOWED", "NO")
        block = set_setting(block, "CODE_SIGNING_REQUIRED", "NO")
        block = set_setting(block, "OTHER_LDFLAGS", ldflags)
        block = set_setting(
            block, "LIBRARY_SEARCH_PATHS",
            '("$(inherited)", "$(SRCROOT)/Frameworks")')
        text = replace_block(text, cfg_id, block)

    # Every other configuration (project level, tests): deployment target.
    text = re.sub(
        r"IPHONEOS_DEPLOYMENT_TARGET = [0-9.]+;",
        f"IPHONEOS_DEPLOYMENT_TARGET = {DEPLOYMENT_TARGET};",
        text,
    )
    PBX.write_text(text)
    print("project.pbxproj patched")


def main() -> int:
    if not IOS.exists():
        print("ios/ does not exist; run flutter create --platforms=ios first", file=sys.stderr)
        return 1
    copy_overlay()
    patch_podfile()
    patch_info_plist()
    patch_app_delegate()
    patch_project()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
