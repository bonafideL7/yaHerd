#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

python3 - <<'PYTHON'
from pathlib import Path
import plistlib
import re
import sys
import json

root = Path("yaHerd/Domain")
allowed_imports = {"Foundation"}
failures: list[str] = []

# Swift imports may carry attributes such as @_spi(Internal), access-level
# modifiers such as 'private' and 'package' (Swift 6), or both. Extract the
# imported module once for the Domain and persistence boundaries; typed imports
# (for example, private import struct CloudKit.CKDatabase) use that same module.
swift_import = re.compile(
    r"^\s*(?:@[_A-Za-z]\w*(?:\s*\([^()\r\n]*\))?\s+|"
    r"(?:private|fileprivate|internal|package|public|open)\s+)*"
    r"import\s+(?:(?:class|struct|enum|protocol|func|var|typealias|operator|precedencegroup|macro)\s+)?"
    r"(?P<module>[_A-Za-z]\w*)\b"
)

# Match native persistence APIs and generated CD* model types independently of
# imports. A Swift file could otherwise leak these through transitive imports or
# a fully-qualified CoreData.NSManagedObjectContext type annotation.
core_data_native_type = re.compile(
    r"\b(?:NSManaged[A-Z][A-Za-z0-9_]*|NSPersistent[A-Z][A-Za-z0-9_]*|"
    r"NSFetchRequest|NSFetchedResultsController|NSEntityDescription|"
    r"NSAttributeDescription|NSRelationshipDescription|NSPropertyDescription|"
    r"NSBatch(?:Insert|Update|Delete)Request|"
    r"CD[A-Z][A-Za-z0-9_]*|CoreData[A-Z][A-Za-z0-9_]*)\b"
)
# SwiftUI exposes its Core Data environment and fetch wrappers without a
# CoreData import or any NSManagedObject type in the caller.
swiftui_core_data_accessor = re.compile(
    r"\b(?:managedObjectContext|FetchRequest|SectionedFetchRequest|"
    r"FetchedResults|SectionedFetchResults)\b"
)
# Deliberate production import allowlist. Adding a framework requires a
# review of whether it introduces remote/shared persistence; a package product
# must also be approved in the Xcode build graph below. Keep tests excluded.
approved_production_imports = {
    "Foundation", "SwiftUI", "CoreData", "Combine", "Dispatch", "OSLog", "os",
    "UIKit", "Observation", "Synchronization", "UniformTypeIdentifiers",
    "Charts", "LucideIcons", "CloudKit",
}

for path in root.rglob("*.swift"):
    for line_number, line in enumerate(path.read_text().splitlines(), start=1):
        code = line.split("//", 1)[0]
        imported = swift_import.match(code)
        if imported and imported.group("module") not in allowed_imports:
            failures.append(
                f'{path}:{line_number}: Domain imports platform framework {imported.group("module")}'
            )

        for match in re.finditer(
            r"\b(?:CK[A-Z][A-Za-z0-9_]*|ModelContext|SwiftUI\.View|UIViewController)\b",
            code,
        ):
            failures.append(
                f"{path}:{line_number}: Domain references platform type {match.group(0)}"
            )
        for match in core_data_native_type.finditer(code):
            failures.append(
                f"{path}:{line_number}: Domain references Core Data persistence type {match.group(0)}"
            )

# Presentation must not acquire managed-object dependencies even by using a
# generated model class without explicitly importing the CoreData module.
presentation_root = Path("yaHerd/Presentation")
for path in presentation_root.rglob("*.swift"):
    for line_number, line in enumerate(path.read_text().splitlines(), start=1):
        code = line.split("//", 1)[0]
        imported = swift_import.match(code)
        if imported and imported.group("module") == "CoreData":
            failures.append(
                f"{path}:{line_number}: Presentation must not import CoreData"
            )
        for match in core_data_native_type.finditer(code):
            failures.append(
                f"{path}:{line_number}: Presentation must use Domain snapshots instead of {match.group(0)}"
            )
        for match in swiftui_core_data_accessor.finditer(code):
            failures.append(
                f"{path}:{line_number}: Presentation must not use SwiftUI Core Data accessor {match.group(0)}"
            )

# App may compose the persistence assembly without importing or exchanging
# managed contexts. The Core Data recovery probe is the one existing exception:
# it inspects the local store read-only for recovery diagnostics.
app_persistence_root = Path("yaHerd/App/Persistence")
recovery_probe_path = Path("yaHerd/App/Recovery/RecoveryModeController.swift")
for path in Path("yaHerd/App").rglob("*.swift"):
    if path.is_relative_to(app_persistence_root) or path == recovery_probe_path:
        continue
    for line_number, line in enumerate(path.read_text().splitlines(), start=1):
        code = line.split("//", 1)[0]
        imported = swift_import.match(code)
        if imported and imported.group("module") == "CoreData":
            failures.append(
                f"{path}:{line_number}: direct CoreData import belongs in App/Persistence or RecoveryModeController"
            )
        for match in core_data_native_type.finditer(code):
            # App composition may reference CoreData* assembly wrappers, but not
            # NSManaged*/NSPersistent*/CD* native persistence objects.
            if match.group(0).startswith("CoreData"):
                continue
            failures.append(
                f"{path}:{line_number}: App must not use {match.group(0)} outside persistence/recovery"
            )
        for match in swiftui_core_data_accessor.finditer(code):
            failures.append(
                f"{path}:{line_number}: App must not use SwiftUI Core Data accessor {match.group(0)} outside persistence/recovery"
            )


# Prelaunch Core Data-only policy: retired SwiftData sources must not return.
# No historical schema files, SHA pins, upgrade files, or conversion path remain.
if Path("LegacySwiftData").exists():
    failures.append("LegacySwiftData: retired prelaunch SwiftData source archive must not be restored")

# All attached app-target exceptions together must exclude only Info.plist;
# another set cannot silently exclude active Core Data/Domain code.
project_path = Path("yaHerd.xcodeproj/project.pbxproj")
project_text = project_path.read_text()
# The retired SwiftData archive must not be reattached through Xcode references.
if "LegacySwiftData" in project_text:
    failures.append("yaHerd.xcodeproj: frozen SwiftData archive must not be an Xcode target source")
app_exception_id = "8D2190483009470D00DE8E34"
app_target_id = "8D40A2892EDAA29E00C89DD2"
app_root_group_id = "8D40A28C2EDAA29E00C89DD2"
expected_app_exclusions = {"Info.plist"}

def pbx_object_body(identifier: str) -> str | None:
    found = re.search(
        rf"(?ms)^\s*{identifier}\b[^\n]*=\s*\{{(?P<body>.*?)^\s*\}};",
        project_text,
    )
    return found.group("body") if found else None

# A synchronized source root may attach more than one target-specific
# exception set. Validate the aggregate that Xcode will apply, not just
# the original set: an additional app-target set could otherwise silently
# remove a live Domain/Core Data source from compilation.
app_group_body = pbx_object_body(app_root_group_id)
app_target_body = pbx_object_body(app_target_id)
attached_exception_ids: list[str] = []

if app_group_body is None or (
    "isa = PBXFileSystemSynchronizedRootGroup;" not in app_group_body
):
    failures.append("yaHerd.xcodeproj: missing synchronized app source root")
else:
    attached = re.search(r"\bexceptions\s*=\s*\((.*?)\);", app_group_body, re.S)
    if attached is None:
        failures.append("yaHerd.xcodeproj: app source root has no exception list")
    else:
        # Remove descriptive PBX comments before reading reference IDs.
        references = re.sub(r"/\*.*?\*/", "", attached.group(1), flags=re.S)
        reference_entries = references.split(",")
        if reference_entries[-1].strip() == "":
            reference_entries.pop()
        for entry in reference_entries:
            reference = entry.strip()
            if not re.fullmatch(r"[0-9A-F]{24}", reference):
                failures.append(
                    f"yaHerd.xcodeproj: malformed app source exception reference {reference!r}"
                )
            else:
                attached_exception_ids.append(reference)

if app_exception_id not in attached_exception_ids:
    failures.append("yaHerd.xcodeproj: original app-source exception set is detached")
if len(attached_exception_ids) != len(set(attached_exception_ids)):
    failures.append("yaHerd.xcodeproj: duplicate attached source exception-set reference")

if app_target_body is None:
    failures.append("yaHerd.xcodeproj: app target is missing")
else:
    roots = re.search(
        r"\bfileSystemSynchronizedGroups\s*=\s*\((.*?)\);",
        app_target_body,
        re.S,
    )
    if roots is None or app_root_group_id not in roots.group(1):
        failures.append("yaHerd.xcodeproj: app target no longer includes its source root")

app_exclusions: list[str] = []
app_exception_set_count = 0
for exception_id in attached_exception_ids:
    exception_body = pbx_object_body(exception_id)
    if exception_body is None:
        failures.append(
            f"yaHerd.xcodeproj: referenced source exception set {exception_id} is missing"
        )
        continue
    if "isa = PBXFileSystemSynchronizedBuildFileExceptionSet;" not in exception_body:
        failures.append(
            f"yaHerd.xcodeproj: attached source exception {exception_id} has wrong object type"
        )
        continue
    target = re.search(r"\btarget\s*=\s*([0-9A-F]{24})\b", exception_body)
    if target is None:
        failures.append(
            f"yaHerd.xcodeproj: attached source exception {exception_id} has no target"
        )
        continue
    if target.group(1) != app_target_id:
        continue  # An attached exception for a different target cannot omit app sources.
    app_exception_set_count += 1
    membership = re.search(r"\bmembershipExceptions\s*=\s*\((.*?)\);", exception_body, re.S)
    if membership is None:
        failures.append(
            f"yaHerd.xcodeproj: app source exception {exception_id} has no membership paths"
        )
        continue
    for entry in membership.group(1).splitlines():
        entry = entry.strip()
        if not entry:
            continue
        parsed = re.fullmatch(r'(?:"([^"]+)"|([A-Za-z0-9_./-]+)),', entry)
        if parsed is None:
            failures.append(
                f"yaHerd.xcodeproj: unrecognized app exclusion entry {entry!r}"
            )
            continue
        app_exclusions.append(parsed.group(1) or parsed.group(2))

if app_exception_set_count == 0:
    failures.append("yaHerd.xcodeproj: no source exception set targets the app")
missing = expected_app_exclusions - set(app_exclusions)
extra = set(app_exclusions) - expected_app_exclusions
if missing or extra or len(app_exclusions) != len(expected_app_exclusions):
    failures.append(
        "yaHerd.xcodeproj: aggregate app target exclusions must equal the "
        "Info.plist only (missing: "
        + ", ".join(sorted(missing))
        + "; unexpected: "
        + ", ".join(sorted(extra))
        + "; duplicates: "
        + str(len(app_exclusions) != len(set(app_exclusions)))
        + ")"
    )


swiftdata_declaration = re.compile(r"^\s*@(Model|Query|ModelActor)\b")
swiftdata_runtime_api = re.compile(
    r"\b(?:ModelContext|ModelContainer|ModelConfiguration|SchemaMigrationPlan|VersionedSchema)\b"
)
# These are cloud transport / remote-store primitives, not generic local
# history, file export, or domain sharing concepts.
cloudkit_api = re.compile(
    r"\b(?:CloudKit|CK[A-Z][A-Za-z0-9_]*|"
    r"NSPersistentCloudKitContainer|NSPersistentStoreRemoteChangeNotification|"
    r"NSPersistentStoreRemoteChangeNotificationPostOptionKey|"
    r"NSUbiquitousKeyValueStore|UICloudSharingController|"
    r"cloudKitContainerOptions)\b"
)
legacy_schema_reference = re.compile(r"\bYaHerdSchemaV1\b")
# Reject recognizable reintroductions of the retired cloud/sync bridge, even
# before a new transport type is referenced in the body.
cloud_bridge_filename = re.compile(
    r"(?:CloudKit|CloudSync|SyncBridge|SyncScheduler|ShareBridge|"
    r"SharedStore|MirrorStore|CollaborationBridge)",
    re.IGNORECASE,
)

for path in Path("yaHerd").rglob("*.swift"):
    if cloud_bridge_filename.search(path.stem):
        failures.append(
            f"{path}: cloud/sync/shared persistence bridge source is forbidden"
        )
    # The check covers every production source folder, not only Data/CoreData.
    # Ignore // comment-only lines so descriptions of deprecated APIs are safe.
    for line_number, line in enumerate(path.read_text().splitlines(), start=1):
        code = line.split("//", 1)[0]
        if not code.strip():
            continue
        imported = swift_import.match(code)
        module = imported.group("module") if imported else None
        # Account binding uses Apple's local SHA-256 implementation to avoid
        # persisting the raw CloudKit user record name. CryptoKit is not a
        # transport or persistence framework; permit it only in this adapter.
        account_binding_crypto = (
            module == "CryptoKit"
            and path == Path("yaHerd/Data/Persistence/CoreData/CoreDataPersistentContainer.swift")
        )
        if module and module not in approved_production_imports and not account_binding_crypto:
            failures.append(
                f"{path}:{line_number}: unapproved production import {module}; "
                "review local-only persistence boundary before approving this module"
            )
        if module == "SwiftData":
            failures.append(
                f"{path}:{line_number}: SwiftData import is forbidden in production code"
            )
        declaration = swiftdata_declaration.search(code)
        if declaration:
            failures.append(
                f"{path}:{line_number}: SwiftData macro is forbidden in production code"
            )
        for runtime_api in swiftdata_runtime_api.finditer(code):
            failures.append(
                f"{path}:{line_number}: SwiftData runtime API {runtime_api.group(0)} is forbidden"
            )
        if legacy_schema_reference.search(code):
            failures.append(
                f"{path}:{line_number}: active production code must not reference the retired SwiftData schema"
            )
        if module == "CloudKit" or cloudkit_api.search(code):
            # Stage 2 prepares store descriptions in the existing persistence
            # boundary but does not activate CloudKit before write routing is safe.
            if path != Path("yaHerd/Data/Persistence/CoreData/CoreDataPersistentContainer.swift"):
                failures.append(
                    f"{path}:{line_number}: CloudKit APIs must remain in the reviewed persistence boundary"
                )

# Capability configuration is intentionally limited to this app target and the
# same container identifier used by the Core Data persistence boundary.
entitlements_path = Path("yaHerd/yaHerd.entitlements")
try:
    entitlements = plistlib.loads(entitlements_path.read_bytes())
except (OSError, ValueError, plistlib.InvalidFileException) as error:
    failures.append(f"{entitlements_path}: cannot parse CloudKit entitlements: {error}")
    entitlements = {}

container_source = Path("yaHerd/Data/Persistence/CoreData/CoreDataPersistentContainer.swift").read_text()
container_match = re.search(r'static let cloudKitContainerIdentifier = "([^"]+)"', container_source)
if not container_match:
    failures.append("CoreDataPersistentContainer: missing stable CloudKit container identifier")
    container_id = ""
else:
    container_id = container_match.group(1)

expected_entitlements = {
    "com.apple.developer.icloud-container-identifiers": [container_id],
    "com.apple.developer.icloud-services": ["CloudKit"],
}
if entitlements != expected_entitlements:
    failures.append(
        f"{entitlements_path}: expected only CloudKit container and service entitlements; "
        "Xcode must select the APNs environment from the signing provisioning profile"
    )

# The dedicated development configuration explicitly pins the CloudKit and
# APNs environments so a manually initiated schema initialization cannot target
# production. Distribution selects Production separately below.
development_entitlements_path = Path("yaHerd/yaHerd-iCloudDevelopment.entitlements")
try:
    development_entitlements = plistlib.loads(development_entitlements_path.read_bytes())
except (OSError, ValueError, plistlib.InvalidFileException) as error:
    failures.append(f"{development_entitlements_path}: cannot parse development entitlements: {error}")
else:
    if development_entitlements != {
        **expected_entitlements,
        "aps-environment": "development",
        "com.apple.developer.icloud-container-environment": "Development",
    }:
        failures.append(f"{development_entitlements_path}: incorrect development-only capability configuration")

# The distribution build explicitly selects Production. APNs still comes
# from the signing profile so a development identity is never forced for Release.
production_entitlements_path = Path("yaHerd/yaHerd-iCloudProduction.entitlements")
try:
    production_entitlements = plistlib.loads(production_entitlements_path.read_bytes())
except (OSError, ValueError, plistlib.InvalidFileException) as error:
    failures.append(f"{production_entitlements_path}: cannot parse production entitlements: {error}")
else:
    if production_entitlements != {
        **expected_entitlements,
        "com.apple.developer.icloud-container-environment": "Production",
    }:
        failures.append(f"{production_entitlements_path}: incorrect production capability configuration")

# No other entitlement files may enable CloudKit.
icloud_configuration = re.compile(
    r"\b(?:com\.apple\.developer\.(?:icloud|ubiquity)[A-Za-z0-9_.-]*|"
    r"com\.apple\.iCloud|iCloud\.[A-Za-z0-9_.-]+|CloudKit)\b",
    re.IGNORECASE,
)
for other_entitlements in Path(".").rglob("*.entitlements"):
    if other_entitlements in (entitlements_path, development_entitlements_path, production_entitlements_path):
        continue
    for line_number, line in enumerate(other_entitlements.read_text().splitlines(), start=1):
        if icloud_configuration.search(line):
            failures.append(
                f"{other_entitlements}:{line_number}: unapproved iCloud/CloudKit capability"
            )

# Automatic signing must choose a development or distribution identity for
# Release. Pinning Apple Development in Release risks packaging an incorrect
# APNs environment for a distribution build.
release_settings = re.search(
    r"8D40A2992EDAA2A200C89DD2 /\* Release \*/ = \{.*?buildSettings = \{(.*?)\};",
    project_text,
    re.S,
)
if not release_settings or 'CODE_SIGN_IDENTITY = "Apple Development";' in release_settings.group(1):
    failures.append(
        "yaHerd.xcodeproj: Release must not force an Apple Development signing identity"
    )

if project_text.count("CODE_SIGN_ENTITLEMENTS = yaHerd/yaHerd.entitlements;") != 1:
    failures.append("yaHerd.xcodeproj: only normal Debug must use standard iCloud entitlements")
if (
    project_text.count("CODE_SIGN_ENTITLEMENTS = yaHerd/yaHerd-iCloudProduction.entitlements;") != 1
    or project_text.count("YAHERD_ICLOUD_PRODUCTION") != 1
    or not release_settings
    or "CODE_SIGN_ENTITLEMENTS = yaHerd/yaHerd-iCloudProduction.entitlements;" not in release_settings.group(1)
    or 'SWIFT_ACTIVE_COMPILATION_CONDITIONS = "YAHERD_ICLOUD_PRODUCTION $(inherited)";' not in release_settings.group(1)
):
    failures.append("yaHerd.xcodeproj: only Release must select production mirroring and entitlements")

development_app_settings = re.search(
    r"F00000000000000000000002 /[*] iCloudDevelopment [*]/ = [{].*?buildSettings = [{](.*?)[\r\n][ \t]*[}];",
    project_text,
    re.S,
)
if (
    project_text.count("CODE_SIGN_ENTITLEMENTS = yaHerd/yaHerd-iCloudDevelopment.entitlements;") != 1
    or not development_app_settings
    or "CODE_SIGN_ENTITLEMENTS = yaHerd/yaHerd-iCloudDevelopment.entitlements;" not in development_app_settings.group(1)
):
    failures.append("yaHerd.xcodeproj: only iCloudDevelopment must use development-only entitlements")

# Stage 2 iCloud verification must be selected through an explicit Xcode
# build configuration, never an invisible scheme environment variable or
# presentation toggle. Ordinary Debug and unsigned CI remain local-only.
icloud_configuration = re.search(
    r"F00000000000000000000001 /[*] iCloudDevelopment [*]/ = [{].*?buildSettings = [{](.*?)[\r\n][ \t]*[}];",
    project_text,
    re.S,
)
debug_configuration = re.search(
    r"8D40A2952EDAA2A200C89DD2 /[*] Debug [*]/ = [{].*?buildSettings = [{](.*?)[\r\n][ \t]*[}];",
    project_text,
    re.S,
)
if not icloud_configuration or 'YAHERD_ICLOUD_DEVELOPMENT' not in icloud_configuration.group(1):
    failures.append("yaHerd.xcodeproj: iCloudDevelopment configuration must enable compilation flag")
if not debug_configuration or 'YAHERD_ICLOUD_DEVELOPMENT' in debug_configuration.group(1):
    failures.append("yaHerd.xcodeproj: ordinary Debug must not activate iCloud mirroring")
icloud_scheme = Path("yaHerd.xcodeproj/xcshareddata/xcschemes/yaHerd iCloud Development.xcscheme")
default_scheme = Path("yaHerd.xcodeproj/xcshareddata/xcschemes/yaHerd.xcscheme")
for scheme, run_configuration in ((icloud_scheme, "iCloudDevelopment"), (default_scheme, "Debug")):
    if not scheme.exists():
        failures.append(f"{scheme}: missing Xcode scheme")
        continue
    content = scheme.read_text()
    run_action = re.search(r"<LaunchAction[ \t\r\n](.*?)</LaunchAction>", content, re.S)
    if not run_action or f'buildConfiguration = "{run_configuration}"' not in run_action.group(1):
        failures.append(f"{scheme}: unexpected Run build configuration")
    archive_action = re.search(r"<ArchiveAction[ \t\r\n](.*?)</ArchiveAction>", content, re.S)
    archive_configuration = "iCloudDevelopment" if scheme == icloud_scheme else "Release"
    if not archive_action or f'buildConfiguration = "{archive_configuration}"' not in archive_action.group(1):
        failures.append(f"{scheme}: unexpected Archive build configuration")
    if scheme == icloud_scheme and 'buildForArchiving = "YES"' in content:
        failures.append(f"{scheme}: development schema scheme must not archive a distribution build")
    if run_action and "<EnvironmentVariables>" in run_action.group(1):
        variables = re.findall(
            r'<EnvironmentVariable\s+key\s*=\s*"([^"]+)"\s+value\s*=\s*"([^"]+)"\s+isEnabled\s*=\s*"([^"]+)"\s*>',
            run_action.group(1),
        )
        allowed = {
            ("YAHERD_VALIDATE_ICLOUD_SCHEMA", "1", "NO"),
            ("YAHERD_CREATE_ICLOUD_DEV_SCHEMA", "1", "NO"),
            ("YAHERD_ICLOUD_SCHEMA_VALIDATED", "1", "NO"),
        }
        if scheme != icloud_scheme or len(variables) != len(allowed) or set(variables) != allowed:
            failures.append(f"{scheme}: only disabled, explicit development schema controls are permitted in Run")

for capability in ("com.apple.iCloud", "com.apple.Push", "com.apple.BackgroundModes"):
    enabled = re.findall(rf"\b{re.escape(capability)}\s*=\s*\{{\s*enabled\s*=\s*1;", project_text)
    if len(enabled) != 1:
        failures.append(f"yaHerd.xcodeproj: expected one enabled {capability} app capability")

try:
    info_plist = plistlib.loads(Path("yaHerd/Info.plist").read_bytes())
except (OSError, ValueError, plistlib.InvalidFileException) as error:
    failures.append(f"yaHerd/Info.plist: cannot parse remote notification mode: {error}")
else:
    if info_plist.get("UIBackgroundModes") != ["remote-notification"]:
        failures.append("yaHerd/Info.plist: only the Remote notifications background mode is approved")

# An unapproved remote persistence SDK can enter via Swift Package Manager
# without using CloudKit APIs. Review both compiled package products and
# repository references: a product/URL rename must fail closed.
approved_package_urls = {"https://github.com/JakubMazur/lucide-icons-swift.git"}
approved_package_products = {"LucideIcons"}
package_project = project_text
remote_package_section = re.search(
    r"/\* Begin XCRemoteSwiftPackageReference section \*/(.*?)"
    r"/\* End XCRemoteSwiftPackageReference section \*/",
    package_project, re.S,
)
package_product_section = re.search(
    r"/\* Begin XCSwiftPackageProductDependency section \*/(.*?)"
    r"/\* End XCSwiftPackageProductDependency section \*/",
    package_project, re.S,
)
remote_package_urls = (
    re.findall(r'\brepositoryURL\s*=\s*"([^"]+)"', remote_package_section.group(1))
    if remote_package_section else []
)
package_products = (
    re.findall(r'\bproductName\s*=\s*"?([A-Za-z_][A-Za-z0-9_]*)"?\s*;',
               package_product_section.group(1))
    if package_product_section else []
)
# Count the actual package reference/product objects, not just matched names:
# a malformed or new local package must not evade the approved remote URL list.
if (package_project.count("isa = XCRemoteSwiftPackageReference;") != len(remote_package_urls)
        or "isa = XCLocalSwiftPackageReference;" in package_project
        or package_project.count("isa = XCSwiftPackageProductDependency;") != len(package_products)
        or set(remote_package_urls) != approved_package_urls
        or set(package_products) != approved_package_products
        or len(remote_package_urls) != len(approved_package_urls)
        or len(package_products) != len(approved_package_products)):
    failures.append(
        "yaHerd.xcodeproj: production Swift package references/products must "
        "remain the approved LucideIcons dependency only"
    )

# The resolved package graph can also change independently of the project.
package_lockfile = Path("yaHerd.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
try:
    pins = json.loads(package_lockfile.read_text())["pins"]
    locked_dependencies = {
        (pin["identity"], pin["location"])
        for pin in pins
    }
    if (len(pins) != 1 or locked_dependencies != {
        ("lucide-icons-swift", "https://github.com/JakubMazur/lucide-icons-swift.git")
    }):
        failures.append(
            f"{package_lockfile}: unapproved Swift package lockfile dependency"
        )
except (OSError, ValueError, KeyError, TypeError) as error:
    failures.append(f"{package_lockfile}: cannot inspect Swift package pins: {error}")


app_source = Path("yaHerd/App/yaHerdApp.swift").read_text()
allowed_root_environment_values = {
    "appDataAccessMode",
    "recoveryModeController",
    "homeFeatureDependencies",
    "animalFeatureDependencies",
    "pastureFeatureDependencies",
    "fieldCheckFeatureDependencies",
    "workingSessionFeatureDependencies",
}
root_environment_values = re.findall(r"\.environment\(\\\.([A-Za-z0-9_]+)", app_source)
for environment_value in root_environment_values:
    if environment_value not in allowed_root_environment_values:
        failures.append(
            f"yaHerd/App/yaHerdApp.swift: root injects ungrouped environment dependency {environment_value}"
        )

if len(root_environment_values) > len(allowed_root_environment_values):
    failures.append(
        "yaHerd/App/yaHerdApp.swift: root dependency injection exceeds the approved feature-boundary values"
    )

if app_source.count(".environment(applicationSettings)") != 1:
    failures.append(
        "yaHerd/App/yaHerdApp.swift: inject exactly one observable ApplicationSettings service at the app root"
    )

legacy_dependency_keys = {
    "animalListRepository", "animalEditorRepository", "animalDetailRepository",
    "animalTimelineReader", "animalParentOptionReader", "animalHealthRecordAdder",
    "animalPregnancyCheckAdder", "pastureReferenceDataReader", "sampleDataSeeder",
    "pastureListRepository", "pastureCreateRepository", "pastureDetailRepository",
    "pastureGroupListRepository", "pastureGroupDetailRepository",
    "pastureGroupEditorRepository", "pastureReferenceReader", "animalPastureMover",
    "fieldCheckPastureArchiveWriter", "fieldCheckOverviewReader",
    "fieldCheckSessionSetupRepository", "fieldCheckSessionDetailRepository",
    "fieldCheckAnimalDetailRepository", "workingSessionsRepository",
    "workingSessionDetailRepository", "newWorkingSessionRepository",
    "workingCollectAnimalsRepository", "workingQueueRepository",
    "workingQueueItemEditingRepository", "workingChuteRepository",
    "workingFinishSessionRepository", "workingProtocolTemplatesRepository",
    "workingProtocolTemplateCreator", "workingProtocolTemplateEditorRepository",
    "workingAnimalSummaryReader", "workingProtocolTemplateReader",
    "dashboardRecordReader", "herdRepository",
}
for path in Path("yaHerd").rglob("*.swift"):
    source = path.read_text()
    for match in re.finditer(r"@Environment\(\\\.([A-Za-z0-9_]+)\)", source):
        if match.group(1) in legacy_dependency_keys:
            line_number = source.count("\n", 0, match.start()) + 1
            failures.append(
                f"{path}:{line_number}: inject feature dependencies through a feature container, not {match.group(1)}"
            )

feature_environment_root = Path("yaHerd/Presentation/Support/Environment")
feature_dependency_keys = set()
for path in feature_environment_root.glob("*.swift"):
    source = path.read_text()
    feature_dependency_keys.update(
        re.findall(r"var\s+([A-Za-z0-9_]+Dependencies)\s*:", source)
    )
required_feature_dependency_keys = {
    "homeFeatureDependencies",
    "animalFeatureDependencies",
    "pastureFeatureDependencies",
    "fieldCheckFeatureDependencies",
    "workingSessionFeatureDependencies",
}
missing_feature_dependency_keys = required_feature_dependency_keys - feature_dependency_keys
if missing_feature_dependency_keys:
    failures.append(
        "Missing feature dependency environment values: "
        + ", ".join(sorted(missing_feature_dependency_keys))
    )

settings_catalog_path = Path("yaHerd/App/Preferences/ApplicationSettingCatalog.swift")
known_setting_literals = {
    "isDashboardEnabled",
    "hardDeleteAnimals",
    "targetAcresPerHeadDefault",
    "usableAcreagePercentDefault",
    "recentPastureIDs",
    "recentPastureNames",
    "homeDismissedSetupSuggestionIDs",
    "homeSetupSuggestionsExpanded",
    "settings.dashboardEnabled",
    "settings.targetAcresPerHeadDefault",
    "settings.usableAcreagePercentDefault",
    "settings.recentPastureIDs",
    "settings.homeDismissedSetupSuggestionIDs",
    "settings.homeSetupSuggestionsExpanded",
    "settings.legacy.recentPastureNames",
}
for path in Path("yaHerd").rglob("*.swift"):
    source = path.read_text()
    if "@AppStorage" in source:
        line_number = source.count("\n", 0, source.index("@AppStorage")) + 1
        failures.append(
            f"{path}:{line_number}: use the typed ApplicationSettings service instead of @AppStorage"
        )

    if path == settings_catalog_path:
        continue

    for literal in known_setting_literals:
        match = re.search(rf'"{re.escape(literal)}"', source)
        if match:
            line_number = source.count("\n", 0, match.start()) + 1
            failures.append(
                f"{path}:{line_number}: application setting key {literal} must be defined only in ApplicationSettingCatalog"
            )

required_setting_cases = {
    "dashboardEnabled",
    "targetAcresPerHeadDefault",
    "usableAcreagePercentDefault",
    "recentPastureIDs",
    "homeDismissedSetupSuggestionIDs",
    "homeSetupSuggestionsExpanded",
    "legacyRecentPastureNames",
}
catalog_source = settings_catalog_path.read_text()
catalog_cases = set(re.findall(r"^\s*case\s+(\w+)", catalog_source, re.MULTILINE))
missing_setting_cases = required_setting_cases - catalog_cases
if missing_setting_cases:
    failures.append(
        "ApplicationSettingCatalog is missing settings: " + ", ".join(sorted(missing_setting_cases))
    )


navigation_state_path = Path("yaHerd/App/Navigation/AppNavigationState.swift")
main_tab_path = Path("yaHerd/Presentation/Views/Navigation/MainTabView.swift")
app_root_path = Path("yaHerd/App/yaHerdApp.swift")

if Path("yaHerd/App/Navigation/NavigationCoordinator.swift").exists():
    failures.append(
        "NavigationCoordinator.swift must not be restored; AppNavigationState owns actual stack state"
    )

for path in Path("yaHerd").rglob("*.swift"):
    source = path.read_text()
    if "globalPath" in source or "NavigationCoordinator" in source:
        failures.append(
            f"{path}: disconnected NavigationCoordinator/globalPath navigation is not allowed"
        )

if not navigation_state_path.exists():
    failures.append("Missing AppNavigationState.swift")
else:
    navigation_source = navigation_state_path.read_text()
    required_navigation_types = {
        "AppNavigationState",
        "HerdRouter",
        "WorkflowRouter",
        "HerdRoute",
        "WorkflowRoute",
        "AppNavigationSnapshot",
        "AppNavigationRequest",
    }
    for type_name in required_navigation_types:
        if not re.search(rf"\b(?:class|final\s+class|struct|enum)\s+{type_name}\b", navigation_source):
            failures.append(f"AppNavigationState.swift is missing {type_name}")

    for route_name in ("HerdRoute", "WorkflowRoute", "AppNavigationRequest"):
        declaration = re.search(rf"enum\s+{route_name}\s*:\s*([^{{]+)", navigation_source)
        if declaration is None or "Codable" not in declaration.group(1):
            failures.append(f"{route_name} must remain a typed Codable route")

    if not re.search(r"enum\s+AppTab\b[\s\S]*?\bcase\s+search\b", navigation_source):
        failures.append("AppTab must retain the permanent Search tab")

main_tab_source = main_tab_path.read_text()
if len(main_tab_source.splitlines()) > 120:
    failures.append(
        "MainTabView.swift exceeds 120 lines; move navigation behavior into routers or feature roots"
    )
if "@State" in main_tab_source or "NavigationPath" in main_tab_source:
    failures.append(
        "MainTabView must not own navigation paths or modal/search workflow state"
    )
required_search_tab_fragments = (
    "value: AppTab.search",
    "role: .search",
    "HerdTabRootView(tab: .search)",
)
for required_fragment in required_search_tab_fragments:
    if required_fragment not in main_tab_source:
        failures.append(
            f"Search must remain available in the tab menu and reuse the herd hierarchy: missing {required_fragment}"
        )

app_root_source = app_root_path.read_text()
project_source = Path("yaHerd.xcodeproj/project.pbxproj").read_text()


def plist_registers_yaherd_url_scheme(path: Path) -> bool:
    try:
        with path.open("rb") as file:
            plist = plistlib.load(file)
    except (OSError, plistlib.InvalidFileException):
        return False

    return any(
        isinstance(scheme, str) and scheme.casefold() == "yaherd"
        for url_type in plist.get("CFBundleURLTypes", [])
        if isinstance(url_type, dict)
        for scheme in url_type.get("CFBundleURLSchemes", [])
    )


info_plist_candidates = (
    Path("Info/Info.plist"),
    Path("Info.plist"),
    Path("yaHerd/Info.plist"),
)
url_scheme_registered_in_plist = any(
    plist_registers_yaherd_url_scheme(path)
    for path in info_plist_candidates
    if path.exists()
)

# Xcode may either use a checked-in Info.plist shared by Debug and Release,
# or generate the plist from per-configuration project settings. Accept both.
url_scheme_registered_in_generated_settings = (
    project_source.count("CFBundleURLSchemes") >= 2
    and len(re.findall(r"(?m)^\s*yaherd,?\s*$", project_source)) >= 2
)

if not (
    url_scheme_registered_in_plist
    or url_scheme_registered_in_generated_settings
):
    failures.append(
        "The yaHerd URL scheme must remain registered in the app Info.plist "
        "or in both generated app build configurations"
    )

for required_fragment in (
    '@SceneStorage("navigation.restoration.v1")',
    ".environment(navigation)",
    ".onOpenURL",
):
    if required_fragment not in app_root_source:
        failures.append(
            f"yaHerdApp.swift is missing navigation restoration/routing fragment: {required_fragment}"
        )


mutation_center_path = Path("yaHerd/App/Mutation/ApplicationMutationCenter.swift")
mutation_repository_path = Path("yaHerd/App/Mutation/MutationCoordinatingRepositories.swift")
home_view_path = Path("yaHerd/Presentation/Views/Home/HomeView.swift")

for required_path in (mutation_center_path, mutation_repository_path, home_view_path):
    if not required_path.exists():
        failures.append(f"Missing automatic application mutation component: {required_path}")

manual_home_refresh_fragments = {
    "homeRefreshToken",
    "refreshHome()",
    "refreshToken:",
}
for path in Path("yaHerd").rglob("*.swift"):
    source = path.read_text()
    for fragment in manual_home_refresh_fragments:
        if fragment in source:
            failures.append(
                f"{path}: manual home refresh fragment {fragment!r} is prohibited; publish a successful mutation instead"
            )

if home_view_path.exists():
    home_view_source = home_view_path.read_text()
    if ".task(id:" in home_view_source or ".onAppear" in home_view_source:
        failures.append(
            "HomeView must subscribe to ApplicationMutationStreaming instead of task(id:) or onAppear reloads"
        )
    if "mutationStream: homeDependencies.mutationStream" not in home_view_source:
        failures.append(
            "HomeView must observe the feature mutation stream for automatic invalidation"
        )

if mutation_repository_path.exists():
    mutation_repository_source = mutation_repository_path.read_text()
    function_pattern = re.compile(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*\([^)]*\)[^{]*\{")
    for function_match in function_pattern.finditer(mutation_repository_source):
        body_start = function_match.end() - 1
        depth = 0
        body_end = None
        for index in range(body_start, len(mutation_repository_source)):
            character = mutation_repository_source[index]
            if character == "{":
                depth += 1
            elif character == "}":
                depth -= 1
                if depth == 0:
                    body_end = index
                    break
        if body_end is None:
            continue
        body = mutation_repository_source[body_start + 1:body_end]
        is_guarded_mutation = (
            "validateCanWrite" in body or "writePolicy.canWrite" in body
        )
        if not is_guarded_mutation:
            continue
        record_index = body.find("mutationRecorder.recordSuccessfulMutation")
        last_base_call_index = body.rfind("base.")
        if record_index == -1:
            line = mutation_repository_source.count("\n", 0, function_match.start()) + 1
            failures.append(
                f"{mutation_repository_path}:{line}: {function_match.group(1)} must publish a successful application mutation"
            )
        elif record_index < last_base_call_index:
            line = mutation_repository_source.count("\n", 0, function_match.start()) + 1
            failures.append(
                f"{mutation_repository_path}:{line}: {function_match.group(1)} publishes before persistence succeeds"
            )

use_case_root = Path("yaHerd/Domain/UseCases")
for path in use_case_root.rglob("*.swift"):
    source = path.read_text()
    for declaration in re.finditer(r"\bstruct\s+(\w+UseCase)\b", source):
        type_name = declaration.group(1)
        execute_match = re.search(r"\bfunc\s+execute\s*\(", source[declaration.end():])
        if execute_match is None:
            continue

        function_start = declaration.end() + execute_match.start()
        body_start = source.find("{", function_start)
        if body_start == -1:
            continue

        depth = 0
        body_end = None
        for index in range(body_start, len(source)):
            character = source[index]
            if character == "{":
                depth += 1
            elif character == "}":
                depth -= 1
                if depth == 0:
                    body_end = index
                    break

        if body_end is None:
            continue

        body = source[body_start + 1:body_end]
        compact_body = re.sub(r"\s+", " ", body).strip()
        repository_calls = re.findall(
            r"\b[A-Za-z_][A-Za-z0-9_]*repository\.[A-Za-z_][A-Za-z0-9_]*\(",
            compact_body,
            flags=re.IGNORECASE,
        )
        has_control_flow = re.search(r"\b(?:guard|if|for|while|switch|defer)\b", compact_body)
        has_domain_collaborator = re.search(
            r"\b(?:[A-Za-z_][A-Za-z0-9_]*(?:Service|Policy|Validator)|[A-Z][A-Za-z0-9_]+Input)\(",
            compact_body,
        )
        pass_through = (
            len(repository_calls) == 1
            and compact_body.count("try ") == 1
            and not has_control_flow
            and not has_domain_collaborator
        )
        if pass_through:
            failures.append(
                f"{path}: {type_name} only forwards one repository call; inject the domain repository port directly or add real policy/orchestration"
            )

if failures:
    print("Architecture boundary checks failed:", file=sys.stderr)
    print("\n".join(failures), file=sys.stderr)
    raise SystemExit(1)

print("Architecture boundary checks passed.")
PYTHON