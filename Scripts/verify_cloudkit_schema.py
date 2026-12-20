"""Read-only preflight for the actual yaHerd CloudKit schema.

On a Mac with Xcode, authenticate once: xcrun cktool save-token --type management
Then run: python3 Scripts/verify_cloudkit_schema.py
The app's existing Debug initializer creates the custom types; a successful
Development share creates Apple's system type. This tool never writes records,
imports schemas, resets environments, or deploys schema changes.
"""

import argparse
import hashlib
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TRANSPORT = "yaHerd/Data/Persistence/CoreData/CoreDataPersistentContainer.swift"

# Reviewed against main de1a5dbc6cbff9ef3bff4b537c91d46f504642d2:
# recordToSend/acceptRemote: all entity attributes and links travel in payload.
# makeDeletionRecord: account-private marker; deletedAt is a Date.
# prepareShare/manageShare: zone-wide CKShare; title is the only explicit field.
# CKSyncEngine and record-ID fetches do not require custom query/sort indexes.
# Private/shared databases use native permissions, not public-schema grants.
# Invitation delivery change 5bd93810: only the owner roster URL projection
# changed; record types, fields, participant permissions and storage are unchanged.
# Fail closed on transport changes: audit the new code before updating this pin
# and the requirements below, even when the change leaves the schema unchanged.
AUDITED_SOURCE = {
    TRANSPORT: "fefbfbef59cb5d3966e2d151a51e58cffcbb9d527126d1fac6fbf3fd1369c51e",
}
CONTAINER = "iCloud.ltd.yaherd"
REQUIRED = {
    "YaHerdRecordV1": {"payload": "BYTES"},
    "YaHerdDeletionV1": {"deletedAt": "TIMESTAMP"},
    "cloudkit.share": {"cloudkit.title": "STRING"},
}
# Catch new direct CloudKit integration paths as well as edits to the transport.
CLOUDKIT_API = re.compile(
    r"\b(?:import\s+(?:\w+\s+)?CloudKit|CKRecord|CKShare|CKContainer|CKDatabase|"
    r"CKSyncEngine|CKQuery|CK\w*Subscription|CKAsset|CKModifyRecordsOperation|"
    r"NSPersistentCloudKitContainer|cloudKitContainerOptions)\b"
)


def source_errors(root):
    errors = []
    for relative, expected in AUDITED_SOURCE.items():
        path = root / relative
        if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            errors.append(f"{relative}: CloudKit source changed; review schema requirements.")
    for path in (root / "yaHerd").rglob("*.swift"):
        relative = path.relative_to(root).as_posix()
        if relative in AUDITED_SOURCE:
            continue
        code = re.sub(r"/\*.*?\*/|//[^\n]*", "", path.read_text(), flags=re.S)
        if CLOUDKIT_API.search(code):
            errors.append(f"{relative}: new CloudKit API path; review schema requirements.")
    return errors


def team_id(root):
    project = (root / "yaHerd.xcodeproj/project.pbxproj").read_text()
    teams = set(re.findall(r"\bDEVELOPMENT_TEAM\s*=\s*([A-Z0-9]+)\s*;", project))
    if len(teams) != 1:
        raise ValueError("Cannot determine a single developer team from the Xcode project.")
    for environment in ("Development", "Production"):
        path = root / f"yaHerd/yaHerd-iCloud{environment}.entitlements"
        with path.open("rb") as file:
            entitlements = plistlib.load(file)
        if (
            entitlements.get("com.apple.developer.icloud-container-identifiers") != [CONTAINER]
            or entitlements.get("com.apple.developer.icloud-container-environment") != environment
        ):
            raise ValueError(f"{path.name}: unexpected CloudKit container or environment.")
    return teams.pop()


# Apple's CKDB text format: quoted or plain names, comma-separated field
# declarations, optional type attributes, and GRANT clauses. Only the fields
# the transport actually uses are required; extra deployed fields are harmless.
IDENTIFIER = r'(?:"([^"]+)"|([A-Za-z_][\w.]*))'
RECORD = re.compile(r"\bRECORD\s+TYPE\s+" + IDENTIFIER + r"\s*\((.*?)\)\s*;", re.S)
FIELD = re.compile(IDENTIFIER + r"\s+((?:ENCRYPTED\s+)?(?:LIST\s*<\s*\w+\s*>|\w+))(?:\s+.*)?$", re.S)
GRANT = re.compile(r"\bGRANT\s+(?:\w+\s*,\s*)*\w+\s+TO\s+" + IDENTIFIER)


def schema_errors(schema):
    schema = re.sub(r"(?m)^\s*//[^\n]*", "", schema)
    if not re.match(r"\s*DEFINE\s+SCHEMA\b", schema):
        raise ValueError("Not a CloudKit CKDB schema export.")
    observed = {}
    for match in RECORD.finditer(schema):
        name = match.group(1) or match.group(2)
        if name in observed:
            raise ValueError(f"Duplicate record type: {name}")
        fields = {}
        for declaration in GRANT.sub("", match.group(3)).split(","):
            declaration = declaration.strip()
            if declaration.startswith("GRANT ") or not declaration:
                continue
            field = FIELD.fullmatch(declaration)
            if field:
                key = field.group(1) or field.group(2)
                if key in fields:
                    raise ValueError(f"Duplicate field: {name}.{key}")
                fields[key] = field.group(3)
        observed[name] = fields
    errors = []
    for name, fields in REQUIRED.items():
        if name not in observed:
            errors.append(f"Missing record type: {name}")
            continue
        for key, expected in fields.items():
            actual = observed[name].get(key)
            if actual != expected:
                errors.append(f"{name}.{key}: expected {expected}, found {actual or 'missing'}")
    return errors


def check_environment(environment, team):
    with tempfile.TemporaryDirectory(prefix="yaherd-schema-") as directory:
        export = Path(directory) / "schema.ckdb"
        subprocess.run(
            ["xcrun", "cktool", "export-schema", "--team-id", team,
             "--container-id", CONTAINER, "--environment", environment,
             "--output-file", str(export)],
            check=True, timeout=120,
        )
        return schema_errors(export.read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment", choices=("development", "production", "both"), default="both")
    parser.add_argument("--source-only", action="store_true",
                        help="Check the audited source contract without contacting CloudKit (not a live pass).")
    args = parser.parse_args()
    try:
        errors = source_errors(ROOT)
        if errors:
            print("\n".join(errors), file=sys.stderr)
            return 1
        team = team_id(ROOT)
    except (OSError, ValueError) as error:
        print(f"Source/configuration NOT VERIFIED: {error}", file=sys.stderr)
        return 1
    print("Source schema requirements: PASS", flush=True)
    if args.source_only:
        print("Live Development and Production schemas: NOT VERIFIED (--source-only).")
        return 0

    environments = ("development", "production") if args.environment == "both" else (args.environment,)
    passed = True
    for environment in environments:
        try:
            errors = check_environment(environment, team)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"{environment}: NOT VERIFIED ({error})", file=sys.stderr)
            passed = False
            continue
        if errors:
            passed = False
            print(f"{environment}: FAIL")
            for error in errors:
                print(f"  {error}")
        else:
            print(f"{environment}: PASS ({', '.join(REQUIRED)})")
    if not passed:
        print("Schema preflight FAILED. Do not release.")
        print("For missing custom types/fields in Development: Xcode > Edit Scheme > Run > Arguments;")
        print("set YAHERD_CREATE_ICLOUD_DEV_SCHEMA=1, run signed Debug, then remove the variable.")
        print("For missing cloudkit.share/title in Development: create a share on a synced test")
        print("Herd in signed Debug and complete an invitation with a separate Apple Account.")
        print("After Development passes, deploy schema changes in CloudKit Console and rerun.")
        print("For authentication failures: xcrun cktool save-token --type management")
        return 1
    print("Schema preflight PASS for selected environments; this does not verify runtime synchronization.")
    if args.environment != "both":
        print("The other environment was NOT VERIFIED.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
