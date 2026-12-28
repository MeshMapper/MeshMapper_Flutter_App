#!/usr/bin/env python3
"""Inspect MeshMapper release artifacts and write their release records.

Mobile builds carry no shared App key and no locally generated radio tag
path. This tool checks that in the artifacts themselves and describes each
build in a versioned release record that the Server's release import reads.

  scan      inspect APK, AAB, IPA, xcarchive, .app or plain folders offline.
            Fails on compiled app code that names the personal build flavour,
            the retired radio tag encoder, shared-key or personal defines left
            in packaged configuration, any value from --secrets-file in raw,
            UTF-16, base64 or hex form, and (with --official) compiled app
            code without the official build flavour or an iOS app without
            production App Attest: the app's metadata and the signed App
            Attest environment entitlement in its executable. Only a local
            test build marked with --unsigned-test-build may lack the
            entitlement, when its executable provably carries no signature;
            the scan then says it is never to be released or uploaded, and
            Build.sh, record and upload_ios.sh never take the mark. A match
            is reported by rule and location only. The matched bytes are never printed. Define names do not
            survive compilation: a key compiled into code is found only by
            its value, so the scan says how many values it checked.
  project   check that the iOS project gives every official configuration the
            production App Attest environment (Build.sh runs this first).
  record    write the release record of one build: platform, publisher or App
            ID, actual signer set where the artifact proves it, channel,
            native build, stable version, API epoch, artifact digest, scan
            verdict and verification environment.
  manifest  turn reviewed release records into the Server import manifest
            (php bin/app_release_import.php releases FILE). Only delivery
            signers confirmed on the command line are included, and one build
            identity can never map to two channels.

Usage:
  tool/check_app_artifacts.py scan [--official [--build-type TYPE] [--unsigned-test-build]] [--secrets-file FILE] PATH...
  tool/check_app_artifacts.py project ios/Runner.xcodeproj/project.pbxproj
  tool/check_app_artifacts.py record --build-type TYPE --environment live|dev --channel beta|stable --version X.Y.Z \\
      --epoch SECONDS --native-build N [--apk P] [--aab P] [--ipa P] --out FILE
  tool/check_app_artifacts.py manifest --environment live|dev \\
      [--confirm apk] [--confirm aab=DIGESTS] [--confirm ipa[=APP_ID]] RECORD...
  tool/check_app_artifacts.py --self-test

Python 3 standard library only. Nothing here opens a network connection.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import io
import json
import os
import plistlib
import re
import struct
import subprocess
import sys
import tempfile
import zipfile

RECORD_FORMAT = 'meshmapper.app-release.v1'
PACKAGE = 'net.meshmapper.app'
# TestFlight uses beta for all prereleases. Only the compiled target separates them.
BUILD_TARGETS = {'dev': ('beta', 'dev'), 'alpha': ('beta', 'dev'),
                 'beta': ('beta', 'live'), 'prod': ('stable', 'live')}
CHANNELS = {'android': ('stable', 'beta', 'dev'), 'ios': ('stable', 'beta')}
ARCHIVE_SUFFIXES = ('.apk', '.aab', '.ipa', '.zip', '.jar', '.aar', '.apks')
MAX_DEPTH = 3
MIN_SECRET = 8

# A Flutter build passes each --dart-define to the native build as one
# base64 value, so a define that leaked into configuration starts with the
# encoding of its own name.
def _define_needles(name: str) -> list[bytes]:
    raw = name.encode('ascii') + b'='
    prefix = base64.b64encode(raw)[: (len(raw) * 4) // 3]
    return [raw, prefix]


# The build flavour the app compiles in (lib/utils/build_flavor.dart). The
# PERSONAL_CLIENT define itself is folded away by the compiler, so this text
# is the only trace of it in compiled code.
FLAVOR_OFFICIAL = b'MM-BUILD-FLAVOR:official'
FLAVOR_PERSONAL = b'MM-BUILD-FLAVOR:personal'

# The two define rules match configuration that was packaged by mistake;
# compiled code keeps no define names.
RULES = [
    ('shared-key-define', _define_needles('API_KEY') + [b'MESHMAPPER_API_KEY']),
    ('personal-define', [b'PERSONAL_CLIENT'] + _define_needles('PERSONAL_CLIENT')[1:]),
    ('personal-build', [FLAVOR_PERSONAL]),
    ('wire-codec', [b'WireTagCodec', b'wireTagEncode', b'wireTagDecode']),
]

# The compiled Dart code: libapp.so per Android ABI, App.framework on iOS.
COMPILED_APP = re.compile(r'(?:^|[/!])lib/[^/!]+/libapp\.so$|\.app/Frameworks/App\.framework/App$')


class ToolError(Exception):
    """A user-facing failure. main() prints it and exits 2."""


# ---------------------------------------------------------------------------
# Reading artifacts
# ---------------------------------------------------------------------------

def _is_archive(name: str) -> bool:
    return name.lower().endswith(ARCHIVE_SUFFIXES)


def iter_members(path: str):
    """(member name, bytes) for every file inside path, opening nested
    archives. Symbolic links are not followed."""
    if os.path.isdir(path):
        # An app folder keeps its own name in member names, as inside an IPA.
        base = os.path.basename(os.path.normpath(path))
        top = base if base.endswith('.app') else ''
        for root, dirs, files in os.walk(path, followlinks=False):
            dirs.sort()
            for name in sorted(files):
                full = os.path.join(root, name)
                if os.path.islink(full):
                    continue
                rel = os.path.relpath(full, path)
                if top:
                    rel = f'{top}/{rel}'
                with open(full, 'rb') as fh:
                    data = fh.read()
                yield from _expand(rel, data, 1)
        return
    with open(path, 'rb') as fh:
        data = fh.read()
    if zipfile.is_zipfile(io.BytesIO(data)):
        yield from _zip_members('', data, 1)
    else:
        yield os.path.basename(path), data


def _expand(name: str, data: bytes, depth: int):
    yield name, data
    if depth <= MAX_DEPTH and _is_archive(name) and zipfile.is_zipfile(io.BytesIO(data)):
        yield from _zip_members(name + '!', data, depth + 1)


def _zip_members(prefix: str, data: bytes, depth: int):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for info in archive.infolist():
            if info.is_dir():
                continue
            yield from _expand(prefix + info.filename, archive.read(info), depth)


def sha256_file(path: str) -> str:
    if os.path.isdir(path):
        digest = hashlib.sha256()
        for name, data in iter_members(path):
            digest.update(name.encode('utf-8') + b'\0' + hashlib.sha256(data).digest())
        return digest.hexdigest()
    digest = hashlib.sha256()
    with open(path, 'rb') as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


# ---------------------------------------------------------------------------
# Secret values
# ---------------------------------------------------------------------------

def read_secrets(path: str | None) -> list[bytes]:
    """Values to look for. The file holds one value per line and is never
    echoed. Values shorter than MIN_SECRET bytes would match by chance."""
    if not path:
        return []
    with open(path, 'rb') as fh:
        values = [line.strip() for line in fh.read().splitlines()]
    values = [v for v in values if v and not v.startswith(b'#')]
    if any(len(v) < MIN_SECRET for v in values):
        raise ToolError(f'Every value in the secrets file needs at least {MIN_SECRET} bytes.')
    return values


def secret_needles(value: bytes) -> list[tuple[str, bytes]]:
    """Encodings of value that survive any surrounding bytes."""
    needles = [('raw', value), ('utf-16', value.decode('utf-8', 'replace').encode('utf-16-le')),
               ('hex', value.hex().encode('ascii')), ('hex', value.hex().upper().encode('ascii'))]
    for shift in range(3):
        encoded = base64.b64encode(b'\0' * shift + value)
        start = -(-shift * 4 // 3)
        body = encoded[start:len(encoded) - 4]
        if len(body) >= MIN_SECRET:
            needles.append(('base64', body))
            needles.append(('base64', body.replace(b'+', b'-').replace(b'/', b'_')))
    return needles


# ---------------------------------------------------------------------------
# scan
# ---------------------------------------------------------------------------

APP_PLIST = re.compile(r'(?:^|[/!])([^/!]+)\.app/Info\.plist$')
ATTEST_ENTITLEMENT = re.compile(
    rb'<key>com\.apple\.developer\.devicecheck\.appattest-environment</key>\s*<string>([^<]*)</string>')
APP_ID_ENTITLEMENT = re.compile(
    rb'<key>application-identifier</key>\s*<string>([^<]*)</string>')


MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGICS = {0xCAFEBABE: ('>iiIII', 20), 0xCAFEBABF: ('>iiQQII', 32)}
LC_CODE_SIGNATURE = 0x1D


def _thin_unsigned(data: bytes) -> bool:
    if len(data) < 32 or struct.unpack_from('<I', data)[0] != MH_MAGIC_64:
        return False
    count, size = struct.unpack_from('<II', data, 16)
    offset, end = 32, 32 + size
    if end > len(data):
        return False
    for _ in range(count):
        if offset + 8 > end:
            return False
        command, length = struct.unpack_from('<II', data, offset)
        if command == LC_CODE_SIGNATURE:
            return False
        if length < 8:
            return False
        offset += length
    return offset <= end


def provably_unsigned(executable: bytes) -> bool:
    """True only for a readable arm64 Mach-O, thin or universal, with no code
    signature load command in any slice. Anything else may be signed."""
    try:
        if len(executable) >= 8:
            magic, count = struct.unpack_from('>II', executable)
            if magic in FAT_MAGICS:
                layout, width = FAT_MAGICS[magic]
                if not 0 < count <= 16:
                    return False
                slices = []
                for index in range(count):
                    fields = struct.unpack_from(layout, executable, 8 + index * width)
                    offset, length = fields[2], fields[3]
                    if offset + length > len(executable):
                        return False
                    slices.append(executable[offset:offset + length])
                return all(_thin_unsigned(piece) for piece in slices)
        return _thin_unsigned(executable)
    except struct.error:
        return False


def _main_app_plist(name: str, data: bytes):
    """The parsed Info.plist of the MeshMapper app itself, or None for
    extensions, the watch app and frameworks."""
    match = APP_PLIST.search(name)
    if not match:
        return None
    depth = name[:match.start(1)].count('.app/')
    if depth:
        return None
    try:
        plist = plistlib.loads(data)
    except Exception:
        return None
    if plist.get('CFBundleIdentifier') != PACKAGE:
        return None
    return plist


def scan(path: str, secrets: list[bytes], official: bool, unsigned_test_build: bool = False,
         build_type: str | None = None) -> dict:
    findings: list[tuple[str, str]] = []
    notes: list[str] = []
    unsigned: list[str] = []
    target_marked = False
    needles = [(index, kind, needle) for index, value in enumerate(secrets, 1)
               for kind, needle in secret_needles(value)]
    app_plists: dict[str, dict] = {}
    executables: dict[str, bytes] = {}
    compiled: dict[str, bool] = {}
    names = []
    for name, data in iter_members(path):
        names.append(name)
        if COMPILED_APP.search(name) and name.count('.app/') <= 1:
            compiled[name] = FLAVOR_OFFICIAL in data
            target_marked |= b'MM-BUILD-TARGET:' in data
            if build_type:
                targets = {kind for kind in BUILD_TARGETS
                           if b'MM-BUILD-TARGET:' + kind.encode('ascii') in data}
                if targets != {build_type}:
                    findings.append(('build-target: wrong or missing release type', name))
        for rule, patterns in RULES:
            if any(p in data for p in patterns):
                findings.append((rule, name))
        for index, kind, needle in needles:
            if needle in data:
                findings.append((f'secret-value #{index} ({kind})', name))
                break
        plist = _main_app_plist(name, data)
        if plist is not None:
            app_plists[name] = plist
        if name.endswith('.app/Runner'):
            executables[name] = data
    ios = bool(app_plists) or path.rstrip('/').endswith(('.ipa', '.xcarchive', '.app')) or any(
        n.startswith('Payload/') for n in names)
    if official:
        if not compiled:
            findings.append(('build-flavor: no compiled app code', os.path.basename(path.rstrip('/'))))
        for name, marked in sorted(compiled.items()):
            if not marked:
                findings.append(('build-flavor: official build marker missing', name))
    if official and ios:
        if not app_plists:
            findings.append(('app-attest: no MeshMapper Info.plist', os.path.basename(path)))
        for name, plist in sorted(app_plists.items()):
            mode = plist.get('AppAttestEnvironment')
            if mode != 'production':
                findings.append(('app-attest: AppAttestEnvironment is not production', name))
            folder = name[:-len('Info.plist')]
            runner = executables.get(folder + 'Runner', b'')
            entitlement = ATTEST_ENTITLEMENT.search(runner) if runner else None
            if entitlement is not None:
                # InstallationVault uses this exact group on a physical device.
                # Compare with the signed identifier, including its App ID prefix.
                group = plist.get('InstallationAccessGroup')
                if (not isinstance(group, str)
                        or not re.fullmatch(r'[A-Z0-9]{10}\.' + re.escape(PACKAGE), group)
                        or set(APP_ID_ENTITLEMENT.findall(runner)) != {group.encode('ascii')}):
                    findings.append(('access-group: InstallationAccessGroup must match the signed app identifier', name))
                if entitlement.group(1) != b'production':
                    findings.append(('app-attest: signed entitlement is not production', name))
                continue
            # Without the entitlement the installed app cannot attest, and the
            # Server would get an account approval request from every iPhone.
            if not unsigned_test_build:
                findings.append(('app-attest: no signed App Attest environment entitlement', name))
            elif (folder + '_CodeSignature/CodeResources' in names
                  or folder + 'embedded.mobileprovision' in names
                  or not provably_unsigned(runner)):
                findings.append(('app-attest: no App Attest environment entitlement in a build '
                                 'that is not provably unsigned', name))
            else:
                unsigned.append(name)
    if unsigned and not findings:
        notes.append('UNSIGNED LOCAL TEST BUILD without the App Attest environment entitlement: '
                     'never release or upload it')
    return {'path': path, 'sha256': sha256_file(path), 'findings': findings, 'notes': notes,
            'ios': ios, 'plists': app_plists, 'target_marked': target_marked,
            'unsigned_test_build': bool(unsigned) and not findings}


def report(result: dict, out=None) -> bool:
    out = out or sys.stdout
    verdict = 'FAIL' if result['findings'] else 'PASS-UNSIGNED' if result.get('unsigned_test_build') else 'PASS'
    print(f"{verdict} {os.path.basename(result['path'].rstrip('/'))} sha256={result['sha256']}", file=out)
    for rule, member in result['findings']:
        print(f'  rule={rule} member={member}', file=out)
    for note in sorted(set(result['notes'])):
        print(f'  note: {note}', file=out)
    return not result['findings']


def secrets_note(count: int) -> str:
    if count:
        return f'secret values checked: {count}'
    return ('note: no secret values were checked. A key compiled into the app is found only by its '
            'value: set MESHMAPPER_SCAN_SECRETS_FILE or pass --secrets-file.')


def cmd_scan(args) -> int:
    if args.build_type and not args.official:
        raise ToolError('--build-type requires --official')
    if args.unsigned_test_build and not args.official:
        raise ToolError('--unsigned-test-build applies to an --official scan only')
    secrets = read_secrets(args.secrets_file or os.environ.get('MESHMAPPER_SCAN_SECRETS_FILE'))
    ok = True
    for path in args.paths:
        if not os.path.exists(path):
            raise ToolError(f'Not found: {path}')
        ok = report(scan(path, secrets, args.official, args.unsigned_test_build, args.build_type)) and ok
    print(secrets_note(len(secrets)))
    return 0 if ok else 1


# ---------------------------------------------------------------------------
# project
# ---------------------------------------------------------------------------

def check_project(text: str) -> list[str]:
    """Problems with the official iOS configurations, empty when fine."""
    problems = []
    blocks = re.findall(r'isa = XCBuildConfiguration;.*?buildSettings = \{(.*?)\n\t\t\t\};\s*name = (\w+);',
                        text, re.S)
    runner = [(settings, name) for settings, name in blocks
              if 'INFOPLIST_FILE = Runner/Info.plist;' in settings]
    official = [(settings, name) for settings, name in runner if name in ('Release', 'Profile')]
    if not any(name == 'Release' for _, name in official):
        problems.append('no Release configuration for the Runner target')
    for settings, name in official:
        if not re.search(r'^\s*APP_ATTEST_ENVIRONMENT = production;$', settings, re.M):
            problems.append(f'Runner {name} does not set APP_ATTEST_ENVIRONMENT = production')
        if 'CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements;' not in settings:
            problems.append(f'Runner {name} does not use Runner/Runner.entitlements')
    return problems


def cmd_project(args) -> int:
    with open(args.pbxproj, encoding='utf-8') as fh:
        problems = check_project(fh.read())
    base = os.path.dirname(os.path.dirname(os.path.abspath(args.pbxproj)))
    for rel, needle in (('Runner/Info.plist', '<key>AppAttestEnvironment</key>'),
                        ('Runner/Runner.entitlements',
                         '<key>com.apple.developer.devicecheck.appattest-environment</key>')):
        path = os.path.join(base, rel)
        try:
            with open(path, encoding='utf-8') as fh:
                text = fh.read()
        except OSError:
            problems.append(f'{rel} is missing')
            continue
        if not re.search(re.escape(needle) + r'\s*<string>\$\(APP_ATTEST_ENVIRONMENT\)</string>', text):
            problems.append(f'{rel} does not take APP_ATTEST_ENVIRONMENT')
    for problem in problems:
        print(f'Error: {problem}', file=sys.stderr)
    if problems:
        print('An official iOS build without production App Attest would offer account '
              'approval to every user. Fix APP_ATTEST_ENVIRONMENT before building.', file=sys.stderr)
        return 1
    print('iOS project: Release and Profile use production App Attest.')
    return 0


# ---------------------------------------------------------------------------
# Android signer
# ---------------------------------------------------------------------------

APK_SIG_MAGIC = b'APK Sig Block 42'
SIGNATURE_SCHEMES = (0xF05368C0, 0x7109871A)  # v3 first, then v2


def _prefixed(buf: bytes, offset: int) -> tuple[bytes, int]:
    if offset + 4 > len(buf):
        raise ValueError('truncated length prefix')
    (size,) = struct.unpack_from('<I', buf, offset)
    end = offset + 4 + size
    if end > len(buf):
        raise ValueError('truncated value')
    return buf[offset + 4:end], end


def _sequence(buf: bytes) -> list[bytes]:
    items, offset = [], 0
    while offset < len(buf):
        item, offset = _prefixed(buf, offset)
        items.append(item)
    return items


def apk_signer_set(data: bytes) -> str:
    """Sorted, comma-separated SHA-256 digests of the signing certificates in
    the APK Signature Scheme v3 (or v2) block. This is what Android key
    attestation reports for the installed app. Raises ValueError without one."""
    eocd = data.rfind(b'PK\x05\x06', max(0, len(data) - 65557))
    if eocd < 0:
        raise ValueError('not a zip file')
    (cd_offset,) = struct.unpack_from('<I', data, eocd + 16)
    if data[cd_offset - 16:cd_offset] != APK_SIG_MAGIC:
        raise ValueError('no APK signing block')
    (size,) = struct.unpack_from('<Q', data, cd_offset - 24)
    start = cd_offset - size - 8
    pairs = data[start + 8:cd_offset - 24]
    blocks, offset = {}, 0
    while offset < len(pairs):
        (length,) = struct.unpack_from('<Q', pairs, offset)
        (block_id,) = struct.unpack_from('<I', pairs, offset + 8)
        blocks[block_id] = pairs[offset + 12:offset + 8 + length]
        offset += 8 + length
    for scheme in SIGNATURE_SCHEMES:
        if scheme not in blocks:
            continue
        signers, _ = _prefixed(blocks[scheme], 0)
        digests = set()
        for signer in _sequence(signers):
            signed, _ = _prefixed(signer, 0)
            _digests, offset = _prefixed(signed, 0)
            certificates, _ = _prefixed(signed, offset)
            chain = _sequence(certificates)
            if not chain:
                raise ValueError('signer without certificate')
            digests.add(hashlib.sha256(chain[0]).hexdigest())
        if digests:
            return ','.join(sorted(digests))
    raise ValueError('no v2 or v3 APK signature')


# ---------------------------------------------------------------------------
# record
# ---------------------------------------------------------------------------

def _version(value: str) -> str:
    if not re.fullmatch(r'(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){2}', value or ''):
        raise ToolError('--version must be X.Y.Z')
    return value


def _epoch(value) -> int:
    if not re.fullmatch(r'[1-9][0-9]{9}', str(value)):
        raise ToolError('The API epoch must be Unix seconds (10 digits)')
    return int(value)


def _native_build(platform: str, value) -> str:
    value = str(value)
    if platform == 'android' and not (re.fullmatch(r'[1-9][0-9]{0,9}', value) and int(value) <= 2100000000):
        raise ToolError('The Android versionCode must be a positive integer up to 2100000000')
    if platform == 'ios' and not re.fullmatch(r'[0-9]{1,16}(\.[0-9]{1,16}){0,2}', value):
        raise ToolError('The iOS build number must be one to three dot-separated numbers')
    return value


def _ios_identity(path: str) -> tuple[dict, str | None]:
    plist, team = None, None
    for name, data in iter_members(path):
        found = _main_app_plist(name, data)
        if found is not None:
            plist = found
        if name.endswith('.app/embedded.mobileprovision') and name.count('.app/') == 1:
            match = re.search(rb'<key>TeamIdentifier</key>\s*<array>\s*<string>([A-Z0-9]{10})</string>', data)
            team = match.group(1).decode('ascii') if match else None
    if plist is None:
        raise ToolError(f'{path} holds no MeshMapper Info.plist')
    return plist, team


def artifact_entry(kind: str, path: str, native_build: str, team: str | None,
                   secrets: list[bytes], build_type: str | None) -> dict:
    if not os.path.exists(path):
        raise ToolError(f'Not found: {path}')
    result = scan(path, secrets, official=True, build_type=build_type)
    if result['target_marked'] and not build_type:
        raise ToolError('Use --build-type for artifacts with a compiled release type')
    entry = {'kind': kind, 'file': os.path.basename(path.rstrip('/')), 'sha256': result['sha256'],
             'scan': 'fail' if result['findings'] else 'pass'}
    if kind in ('apk', 'aab'):
        entry.update(platform='android', publisher=PACKAGE,
                     native_build=_native_build('android', native_build))
        with open(path, 'rb') as fh:
            data = fh.read()
        if kind == 'apk':
            try:
                entry.update(signer=apk_signer_set(data), signer_source='apk_signature')
            except ValueError as exc:
                raise ToolError(f'{path}: {exc}')
        else:
            with zipfile.ZipFile(io.BytesIO(data)) as bundle:
                signed = any(re.fullmatch(r'META-INF/[^/]+\.(RSA|EC|DSA)', n) for n in bundle.namelist())
            # Play re-signs what it delivers. The upload key is the publisher's,
            # not the certificate installed phones report.
            entry.update(signer=None, signer_source='play_app_signing',
                         upload_signature='present' if signed else 'absent')
            if not signed:
                entry['scan'] = 'fail'
    else:
        plist, signed_team = _ios_identity(path)
        if str(plist.get('CFBundleVersion')) != str(native_build):
            raise ToolError(f"{path}: CFBundleVersion {plist.get('CFBundleVersion')} is not {native_build}")
        if signed_team and team and signed_team != team:
            raise ToolError(f'{path}: signed for team {signed_team}, expected {team}')
        team = signed_team or team
        mode = plist.get('AppAttestEnvironment')
        entry.update(platform='ios', native_build=_native_build('ios', native_build),
                     publisher=f'{team}.{PACKAGE}' if team else None,
                     app_id_source='provisioning_profile' if signed_team else 'build_settings',
                     signer=f'appattest:{mode}' if mode in ('production', 'development') else None,
                     signer_source='app_attest_environment',
                     app_attest_environment=mode)
    return entry


def cmd_record(args) -> int:
    if not (args.apk or args.aab or args.ipa):
        raise ToolError('Name at least one of --apk, --aab or --ipa')
    channel = args.channel
    if args.build_type and (channel, args.environment) != BUILD_TARGETS[args.build_type]:
        raise ToolError('Channel and environment must match the build type')
    if args.ipa and channel not in CHANNELS['ios']:
        raise ToolError(f'iOS has no {channel} channel')
    secrets = read_secrets(args.secrets_file)
    record = {
        'format': RECORD_FORMAT,
        'synthetic': bool(args.synthetic),
        'environment': args.environment,
        'channel': channel,
        'version': _version(args.version),
        'epoch': _epoch(args.epoch),
        'app_version': f'APP-{args.version}' if channel == 'stable' else f'APP-{args.epoch}',
        'git_commit': args.git_commit,
        'secret_values_checked': len(secrets),
        'artifacts': [artifact_entry(kind, path, args.native_build, args.ios_team, secrets, args.build_type)
                      for kind, path in (('apk', args.apk), ('aab', args.aab), ('ipa', args.ipa)) if path],
    }
    if args.build_type:
        record['build_type'] = args.build_type
    with open(args.out, 'w', encoding='utf-8') as fh:
        json.dump(record, fh, indent=2, sort_keys=True)
        fh.write('\n')
    failed = [a['file'] for a in record['artifacts'] if a['scan'] != 'pass']
    print(f'Release record: {args.out}')
    for artifact in record['artifacts']:
        signer = artifact['signer'] or f"pending ({artifact['signer_source']})"
        print(f"  {artifact['kind']} {artifact['file']} sha256={artifact['sha256']} "
              f"scan={artifact['scan']} signer={signer}")
    print(f'  {secrets_note(len(secrets))}')
    if failed:
        print(f"Error: the scan failed for {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


# ---------------------------------------------------------------------------
# manifest
# ---------------------------------------------------------------------------

def _load_record(path: str) -> dict:
    try:
        with open(path, encoding='utf-8') as fh:
            record = json.load(fh)
    except (OSError, ValueError) as exc:
        raise ToolError(f'{path}: unreadable release record ({exc.__class__.__name__})')
    if not isinstance(record, dict) or record.get('format') != RECORD_FORMAT:
        raise ToolError(f'{path}: not a {RECORD_FORMAT} record')
    if record.get('synthetic') is not False:
        raise ToolError(f'{path}: a synthetic build is never a release')
    if 'build_type' in record:
        kind = record['build_type']
        if not isinstance(kind, str) or BUILD_TARGETS.get(kind) != (record.get('channel'), record.get('environment')):
            raise ToolError(f'{path}: channel and environment must match the build type')
    return record


def _confirmations(values: list[str]) -> dict:
    confirmed = {}
    for value in values or []:
        kind, _, detail = value.partition('=')
        if kind not in ('apk', 'aab', 'ipa') or kind in confirmed:
            raise ToolError(f'Unknown or repeated --confirm {kind}')
        if kind == 'apk' and detail:
            raise ToolError('--confirm apk takes no value: the APK names its own signer')
        if kind == 'aab':
            digests = sorted({d.strip().lower().replace(':', '') for d in detail.split(',') if d.strip()})
            if not digests or not all(re.fullmatch(r'[a-f0-9]{64}', d) for d in digests):
                raise ToolError('--confirm aab=DIGESTS needs the Play app signing SHA-256 digests')
            detail = ','.join(digests)
        if kind == 'ipa' and detail and not re.fullmatch(r'[A-Z0-9]{10}\.' + re.escape(PACKAGE), detail):
            raise ToolError('--confirm ipa=APP_ID needs TEAMID.net.meshmapper.app')
        confirmed[kind] = detail
    return confirmed


def build_manifest(paths: list[str], environment: str, confirm: list[str]) -> tuple[dict, list[str], list[str]]:
    confirmed = _confirmations(confirm)
    missing = set(confirmed)
    releases: dict[tuple, dict] = {}
    channel_of_artifact: dict[str, str] = {}
    pending, notes = [], []
    for path in paths:
        record = _load_record(path)
        if not record.get('secret_values_checked'):
            notes.append(f'{path}: no secret values were checked when this build was scanned')
        if record.get('environment') != environment:
            raise ToolError(f'{path}: recorded for {record.get("environment")}, not {environment}')
        version, epoch = _version(record.get('version')), _epoch(record.get('epoch'))
        artifacts = record.get('artifacts')
        if not isinstance(artifacts, list) or not artifacts or not all(isinstance(a, dict) for a in artifacts):
            raise ToolError(f'{path}: invalid or missing artifacts')
        for artifact in artifacts:
            kind, platform, channel = artifact.get('kind'), artifact.get('platform'), record.get('channel')
            if (kind, platform) not in (('apk', 'android'), ('aab', 'android'), ('ipa', 'ios')):
                raise ToolError(f'{path}: invalid artifact kind or platform')
            if channel not in CHANNELS.get(platform, ()):
                raise ToolError(f'{path}: {platform} has no {channel} channel')
            if artifact.get('scan') != 'pass':
                raise ToolError(f"{path}: {artifact.get('file')} did not pass the artifact scan")
            sha = artifact.get('sha256')
            if not isinstance(sha, str) or not re.fullmatch(r'[0-9a-f]{64}', sha):
                raise ToolError(f'{path}: invalid {kind} SHA-256')
            if channel_of_artifact.setdefault(sha, channel) != channel:
                raise ToolError(f"{artifact.get('file')} is recorded for two channels. Build a separate "
                                'stable release, or register only the exact artifact being promoted.')
            if kind not in confirmed:
                pending.append(f"{artifact.get('file')} ({kind}): delivery not confirmed")
                continue
            signer, publisher = artifact.get('signer'), artifact.get('publisher')
            missing.discard(kind)
            if kind == 'aab':
                if artifact.get('upload_signature') != 'present':
                    raise ToolError(f'{path}: missing bundle upload signature')
                signer = confirmed['aab']
            if kind == 'ipa' and confirmed['ipa']:
                if publisher and publisher != confirmed['ipa']:
                    raise ToolError(f"{artifact.get('file')}: App ID {publisher} is not {confirmed['ipa']}")
                publisher = confirmed['ipa']
            if not signer or not publisher:
                raise ToolError(f"{artifact.get('file')}: signer or App ID unknown")
            row = {'platform': platform, 'publisher': publisher, 'signer': signer,
                   'native_build': _native_build(platform, artifact.get('native_build')),
                   'channel': channel, 'version': version, 'epoch': epoch}
            identity = (platform, publisher, signer, row['native_build'])
            if releases.setdefault(identity, row) != row:
                raise ToolError(f'{platform} build {row["native_build"]} maps to two releases. One signed '
                                'build identity needs exactly one channel, version and epoch.')
    if missing:
        raise ToolError('No artifact for confirmed delivery: ' + ', '.join(sorted(missing)))
    if not releases:
        raise ToolError('No confirmed release to import')
    rows = [releases[key] for key in sorted(releases)]
    return {'environment': environment, 'releases': rows}, pending, notes


def android_apk_identity(apk: str, build_tools: str) -> tuple[str, dict]:
    """Verify the complete signature and read the installed Android identity."""
    def run(tool, *args):
        try:
            return subprocess.run([os.path.join(build_tools, tool), *args, os.path.abspath(apk)],
                                  check=True, capture_output=True, text=True, timeout=90).stdout
        except (OSError, subprocess.SubprocessError) as exc:
            raise ToolError(f'Android {tool} failed. Check the APK, JDK and --build-tools.') from exc

    certs = run('apksigner', 'verify', '--print-certs')
    signers = re.findall(r'^Signer #\d+ certificate SHA-256 digest: ([a-f0-9]{64})$', certs, re.M)
    if len(signers) != 1:
        raise ToolError('Expected exactly one verified Android signing certificate')
    badging = run('aapt2', 'dump', 'badging')
    if not badging.startswith('package: '):
        raise ToolError('Missing Android package identity')
    return signers[0], dict(re.findall(r"(\w+)='([^']*)'", badging.splitlines()[0]))


def cmd_verify_alpha_apk(args) -> int:
    """Check the exact bytes to distribute before preparing a Dev-only import."""
    record = _load_record(args.record)
    if record.get('build_type') != 'alpha':
        raise ToolError('Expected an Alpha build recorded for Dev')
    if not re.fullmatch('[a-f0-9]{40}', args.git_commit) or record.get('git_commit') != args.git_commit:
        raise ToolError('Expected the reviewed Git commit')
    epoch = str(_epoch(record.get('epoch')))
    if record.get('app_version') != f'APP-{epoch}':
        raise ToolError('Release tag does not match the API epoch')
    try:
        with open(args.trust, encoding='utf-8') as fh:
            trusted = json.load(fh)['apk_signer']
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise ToolError('Could not read apk_signer from the local release trust file') from exc

    signer, package = android_apk_identity(args.apk, args.build_tools)
    if signer != trusted:
        raise ToolError('APK certificate does not match the trusted release certificate')
    if (package.get('name'), package.get('versionCode'), package.get('versionName')) != (
            PACKAGE, epoch, _version(record.get('version'))):
        raise ToolError('APK package, version or build number does not match the release')
    entry = artifact_entry('apk', args.apk, epoch, None, [], 'alpha')
    if entry['scan'] != 'pass' or entry['signer'] != signer:
        raise ToolError('APK must pass the compiled Alpha target and signer checks')
    if not isinstance(record.get('artifacts'), list) or [
            a for a in record['artifacts'] if isinstance(a, dict) and a.get('kind') == 'apk'] != [entry]:
        raise ToolError('APK bytes or metadata differ from the recorded artifact')
    if args.out:
        # Prepare an import only. This command never contacts a server.
        row = {key: entry[key] for key in ('platform', 'publisher', 'signer', 'native_build')}
        row.update(channel=record['channel'], version=record['version'], epoch=int(epoch))
        with open(args.out, 'x', encoding='utf-8') as fh:
            json.dump({'environment': 'dev', 'releases': [row]}, fh, indent=2)
            fh.write('\n')
    print(f"Verified Alpha APK {record['version']} ({epoch}), SHA-256 {entry['sha256']}")
    return 0


def cmd_manifest(args) -> int:
    manifest, pending, notes = build_manifest(args.records, args.environment, args.confirm)
    text = json.dumps(manifest, indent=2) + '\n'
    if args.out:
        with open(args.out, 'w', encoding='utf-8') as fh:
            fh.write(text)
    else:
        sys.stdout.write(text)
    for line in pending:
        print(f'Not included: {line}', file=sys.stderr)
    for line in notes:
        print(f'Note: {line}', file=sys.stderr)
    return 0


# ---------------------------------------------------------------------------
# self-test
# ---------------------------------------------------------------------------

def _zip(path: str, members: dict[str, bytes]) -> str:
    with zipfile.ZipFile(path, 'w') as archive:
        for name, data in members.items():
            archive.writestr(name, data)
    return path


def _signed_apk(path: str, certificates: list[bytes], target: bytes = b'') -> str:
    """A zip with an APK Signature Scheme v2 block naming the certificates."""
    def prefixed(item: bytes) -> bytes:
        return struct.pack('<I', len(item)) + item

    signers = b''
    for cert in certificates:
        signed = prefixed(b'') + prefixed(prefixed(cert)) + prefixed(b'')
        signers += prefixed(prefixed(signed) + prefixed(b'') + prefixed(b''))
    value = prefixed(signers)
    pair = struct.pack('<QI', len(value) + 4, 0x7109871A) + value
    size = len(pair) + 24
    block = struct.pack('<Q', size) + pair + struct.pack('<Q', size) + APK_SIG_MAGIC
    raw = io.BytesIO()
    with zipfile.ZipFile(raw, 'w') as archive:
        archive.writestr('AndroidManifest.xml', b'\x03\x00\x08\x00synthetic')
        archive.writestr('lib/arm64-v8a/libapp.so',
                         b'\x7fELF synthetic snapshot X-API-Key MM-BUILD-FLAVOR:official' + target)
    data = raw.getvalue()
    eocd = data.rfind(b'PK\x05\x06')
    (cd_offset,) = struct.unpack_from('<I', data, eocd + 16)
    out = data[:cd_offset] + block + data[cd_offset:eocd + 16] + struct.pack(
        '<I', cd_offset + len(block)) + data[eocd + 20:]
    with open(path, 'wb') as fh:
        fh.write(out)
    return path


def _plist(environment: str | None, build: str = '1797000001') -> bytes:
    values = {'CFBundleIdentifier': PACKAGE, 'CFBundleVersion': build,
              'InstallationAccessGroup': 'ABCDE12345.' + PACKAGE}
    if environment is not None:
        values['AppAttestEnvironment'] = environment
    return plistlib.dumps(values, fmt=plistlib.FMT_BINARY)


def _macho(signed: bool, entitlement: str | None = None) -> bytes:
    """A minimal arm64 Mach-O executable. A signed one carries a code
    signature load command and a signature blob holding the App Attest
    environment entitlement when one is given."""
    commands = [struct.pack('<II16s', 0x1B, 24, bytes(16))]  # LC_UUID
    blob = b''
    if signed:
        blob = b'\xfa\xde\x0c\xc0'
        blob += b'<key>application-identifier</key><string>ABCDE12345.net.meshmapper.app</string>'
        if entitlement is not None:
            blob += (b'<key>com.apple.developer.devicecheck.appattest-environment</key>\n'
                     b'\t<string>' + entitlement.encode('ascii') + b'</string>')
        size = 24 + 16
        commands.append(struct.pack('<IIII', 0x1D, 16, 32 + size, len(blob)))  # LC_CODE_SIGNATURE
    size = sum(len(c) for c in commands)
    header = struct.pack('<IiiIIIII', 0xFEEDFACF, 0x0100000C, 0, 2, len(commands), size, 0, 0)
    return header + b''.join(commands) + blob


def _fat(*slices: bytes) -> bytes:
    """A universal binary holding the given thin slices."""
    offset = 8 + 20 * len(slices)
    table, body = b'', b''
    for data in slices:
        table += struct.pack('>iiIII', 0x0100000C, 0, offset + len(body), len(data), 0)
        body += data
    return struct.pack('>II', 0xCAFEBABE, len(slices)) + table + body


def _captured(fn, *args) -> tuple[int, str]:
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            code = fn(*args)
        except ToolError as exc:
            print(f'Error: {exc}', file=err)
            code = 2
    return code, out.getvalue() + err.getvalue()


def self_test() -> int:
    checks = []

    def check(name: str, condition: bool) -> None:
        checks.append((name, bool(condition)))

    parser = build_parser()
    marker = ('MM-SCANNER-FIXTURE-NOT-A-SECRET-' + os.urandom(6).hex()).encode('ascii')
    with tempfile.TemporaryDirectory(prefix='artifact-selftest-') as tmp:
        def path(name: str) -> str:
            return os.path.join(tmp, name)

        secrets = path('secrets.txt')
        with open(secrets, 'wb') as fh:
            fh.write(b'# synthetic values only\n' + marker + b'\n')

        def run(*argv: str) -> tuple[int, str]:
            err = io.StringIO()
            try:
                with contextlib.redirect_stderr(err):
                    args = parser.parse_args(list(argv))
            except SystemExit as exc:
                return int(exc.code or 0), err.getvalue()
            return _captured(args.handler, args)

        clean = _signed_apk(path('clean.apk'), [b'synthetic-certificate-one'])
        code, out = run('scan', '--secrets-file', secrets, clean)
        check('clean APK passes', code == 0 and out.startswith('PASS clean.apk'))
        check('the scan says how many values it checked', 'secret values checked: 1' in out)
        code, out = run('scan', clean)
        check('a scan without values says so', code == 0 and 'no secret values were checked' in out)
        comments = path('comments.txt')
        with open(comments, 'wb') as fh:
            fh.write(b'# nothing but a comment\n\n')
        code, out = run('scan', '--secrets-file', comments, clean)
        check('a comment-only secrets file checks nothing', 'no secret values were checked' in out)

        official_code = b'\x7fELF MM-BUILD-FLAVOR:official'
        code, out = run('scan', '--official', clean)
        check('an official build with the compiled marker passes', code == 0)
        unmarked = _zip(path('unmarked.apk'), {'lib/arm64-v8a/libapp.so': b'\x7fELF no flavour'})
        code, out = run('scan', '--official', unmarked)
        check('an official build without the compiled marker fails', code == 1 and 'rule=build-flavor' in out)
        code, out = run('scan', unmarked)
        check('the compiled marker is required only for official builds', code == 0)
        half = _zip(path('half.apk'), {'lib/arm64-v8a/libapp.so': official_code,
                                       'lib/x86_64/libapp.so': b'\x7fELF no flavour'})
        code, out = run('scan', '--official', half)
        check('every ABI carries the compiled marker', code == 1 and 'lib/x86_64/libapp.so' in out)
        nocode = _zip(path('nocode.aab'), {'base/manifest/AndroidManifest.xml': b'x'})
        code, out = run('scan', '--official', nocode)
        check('an official build with no compiled app fails', code == 1 and 'rule=build-flavor' in out)
        personal_code = _zip(path('personal-code.apk'), {
            'lib/arm64-v8a/libapp.so': b'\x7fELF MM-BUILD-FLAVOR:personal ' + official_code})
        code, out = run('scan', personal_code)
        check('a compiled personal build fails any scan', code == 1 and 'rule=personal-build' in out)

        define = base64.b64encode(b'API_KEY=' + marker)
        fixture = _zip(path('scanner-fixture-NOT-A-SECRET.apk'), {
            'assets/flutter_assets/fixture.txt': b'DART_DEFINES=' + define,
            'lib/arm64-v8a/libapp.so': b'\x7fELF ' + marker,
        })
        code, out = run('scan', '--secrets-file', secrets, fixture)
        check('marked fixture fails', code == 1 and 'FAIL scanner-fixture' in out)
        check('marked fixture names the define rule', 'rule=shared-key-define' in out)
        check('marked fixture names the secret value', 'rule=secret-value #1 (raw)' in out)
        leaked = [marker, define, marker.hex().encode('ascii'), base64.b64encode(marker)[:-4]]
        check('a match is never printed', not any(n.decode('ascii') in out for n in leaked))

        app = 'Payload/Runner.app/'
        nested = _zip(path('nested.zip'), {})
        inner = io.BytesIO()
        with zipfile.ZipFile(inner, 'w') as archive:
            archive.writestr(app + 'Info.plist', _plist('production'))
            archive.writestr(app + 'Frameworks/App.framework/App',
                             b'\xcf\xfa' + marker.decode('ascii').encode('utf-16-le'))
        _zip(nested, {'MeshMapper.ipa': inner.getvalue()})
        code, out = run('scan', '--secrets-file', secrets, nested)
        check('a UTF-16 value inside a nested IPA fails', code == 1 and '(utf-16)' in out)
        check('the nested member is named', 'MeshMapper.ipa!Payload/Runner.app/Frameworks' in out)
        check('the UTF-16 match is never printed',
              marker.decode('ascii').encode('utf-16-le').decode('latin-1') not in out)

        signed_production = _macho(True, 'production')
        unsigned = _macho(False)

        def ios_app(name: str, mode: str | None, runner: bytes, extra: dict | None = None) -> str:
            return _zip(path(name), {app + 'Info.plist': _plist(mode),
                                     'Payload/Runner.app/PlugIns/Intents.appex/Info.plist': _plist(None),
                                     app + 'Frameworks/App.framework/App': official_code,
                                     app + 'Runner': runner, **(extra or {})})

        for index, group in enumerate((None, PACKAGE, '$(AppIdentifierPrefix)' + PACKAGE, 'OTHER12345.' + PACKAGE)):
            info = plistlib.loads(_plist('production'))
            if group is None:
                del info['InstallationAccessGroup']
            else:
                info['InstallationAccessGroup'] = group
            ipa = ios_app(f'group-{index}.ipa', 'production', signed_production,
                          {app + 'Info.plist': plistlib.dumps(info)})
            code, out = run('scan', '--official', ipa)
            check(f'official IPA rejects invalid access group {index}', code == 1 and 'rule=access-group' in out)

        for name, mode, runner, expected in (
                ('attest-missing.ipa', None, signed_production, 1),
                ('attest-dev.ipa', 'development', signed_production, 1),
                ('attest-unexpanded.ipa', '$(APP_ATTEST_ENVIRONMENT)', signed_production, 1),
                ('attest-unsigned.ipa', 'production', unsigned, 1),
                ('attest-signed-none.ipa', 'production', _macho(True), 1),
                ('attest-production.ipa', 'production', signed_production, 0)):
            ipa = ios_app(name, mode, runner)
            code, out = run('scan', '--official', ipa)
            check(f'official {name} exits {expected}', code == expected)
            if expected:
                check(f'official {name} names App Attest', 'rule=app-attest' in out)
        check('an unsigned official iOS build fails without the entitlement',
              'no signed App Attest environment entitlement' in
              run('scan', '--official', path('attest-unsigned.ipa'))[1])
        signed = ios_app('attest-signed-dev.ipa', 'production', _macho(True, 'development'))
        code, out = run('scan', '--official', signed)
        check('a signed development entitlement fails', code == 1 and 'signed entitlement' in out)
        code, out = run('scan', path('attest-missing.ipa'))
        check('App Attest is checked only for official builds', code == 0)

        # A local test build without a signature passes only when it is
        # marked unsigned, and says so; anything signed, or not provably
        # unsigned, still needs the entitlement.
        code, out = run('scan', '--official', '--unsigned-test-build', path('attest-unsigned.ipa'))
        check('a marked unsigned test build passes', code == 0)
        check('a marked unsigned test build says it is not for release',
              out.startswith('PASS-UNSIGNED attest-unsigned.ipa') and 'never release or upload' in out)
        code, out = run('scan', '--official', '--unsigned-test-build', path('attest-production.ipa'))
        check('a signed production build is no unsigned test build',
              code == 0 and out.startswith('PASS attest-production.ipa') and 'never release' not in out)
        for name, runner, extra in (
                ('marked-signed-none.ipa', _macho(True), None),
                ('marked-code-resources.ipa', unsigned, {app + '_CodeSignature/CodeResources': b'<plist/>'}),
                ('marked-profile.ipa', unsigned, {app + 'embedded.mobileprovision': b'synthetic'}),
                ('marked-unreadable.ipa', b'\xcf\xfa not a Mach-O', None),
                ('marked-fat-one-signed.ipa', _fat(unsigned, _macho(True)), None)):
            code, out = run('scan', '--official', '--unsigned-test-build', ios_app(name, 'production', runner, extra))
            check(f'marked {name} still needs the entitlement', code == 1 and 'rule=app-attest' in out)
        code, out = run('scan', '--official', '--unsigned-test-build',
                        ios_app('marked-fat-unsigned.ipa', 'production', _fat(unsigned, unsigned)))
        check('a marked unsigned universal build passes', code == 0)
        code, out = run('scan', '--official', '--unsigned-test-build',
                        ios_app('marked-dev.ipa', 'development', unsigned))
        check('a marked unsigned build still needs production metadata', code == 1)
        code, out = run('scan', '--unsigned-test-build', path('attest-unsigned.ipa'))
        check('the unsigned mark needs an official scan', code == 2)
        folder = path('local/Runner.app')
        for rel, data in (('Info.plist', _plist('production')), ('Runner', unsigned),
                          ('Frameworks/App.framework/App', official_code)):
            os.makedirs(os.path.dirname(os.path.join(folder, rel)), exist_ok=True)
            with open(os.path.join(folder, rel), 'wb') as fh:
                fh.write(data)
        code, out = run('scan', '--official', folder)
        check('a .app folder is scanned as the app',
              code == 1 and 'no signed App Attest environment entitlement' in out
              and 'no MeshMapper Info.plist' not in out)
        code, out = run('scan', '--official', '--unsigned-test-build', folder + '/')
        check('a marked unsigned .app folder passes', code == 0 and out.startswith('PASS-UNSIGNED Runner.app'))

        personal = _zip(path('personal.apk'), {
            'res/raw/config': b'DART_DEFINES=' + base64.b64encode(b'PERSONAL_CLIENT=true')})
        code, out = run('scan', personal)
        check('a personal signing define fails', code == 1 and 'rule=personal-define' in out)
        codec = _zip(path('codec.apk'), {'lib/arm64-v8a/libapp.so': b'\x7fELF WireTagCodec'})
        code, out = run('scan', codec)
        check('the retired radio tag encoder fails', code == 1 and 'rule=wire-codec' in out)

        short = path('short.txt')
        with open(short, 'w', encoding='utf-8') as fh:
            fh.write('abc\n')
        code, out = run('scan', '--secrets-file', short, clean)
        check('a short secret is refused', code == 2)

        certs = [b'synthetic-certificate-two', b'synthetic-certificate-one']
        multi = _signed_apk(path('multi.apk'), certs)
        with open(multi, 'rb') as fh:
            signer = apk_signer_set(fh.read())
        expected_signer = ','.join(sorted(hashlib.sha256(c).hexdigest() for c in certs))
        check('the APK signer set is sorted SHA-256 digests', signer == expected_signer)

        ipa = _zip(path('MeshMapper-1797000001.ipa'), {app + 'Info.plist': _plist('production'),
                                                       app + 'Frameworks/App.framework/App': official_code,
                                                       app + 'Runner': signed_production})
        aab = _zip(path('MeshMapper-1797000001.aab'), {'base/manifest/AndroidManifest.xml': b'x',
                                                       'base/lib/arm64-v8a/libapp.so': official_code,
                                                       'META-INF/UPLOAD.RSA': b'synthetic'})
        record = path('beta.json')
        code, out = run('record', '--channel', 'beta', '--version', '1.5.0', '--epoch', '1797000001',
                        '--native-build', '1797000001', '--ios-team', 'ABCDE12345', '--apk', clean,
                        '--aab', aab, '--ipa', ipa, '--secrets-file', secrets, '--synthetic', '--out', record)
        check('record succeeds', code == 0)
        for build_type in ('dev', 'alpha', 'beta', 'prod'):
            env = 'dev' if build_type in ('dev', 'alpha') else 'live'
            channel = 'stable' if build_type == 'prod' else 'beta'
            target = f' MM-BUILD-TARGET:{build_type}'.encode('ascii')
            apk_target = _signed_apk(path('target.apk'), certs, target)
            aab_target = _zip(path('target.aab'), {
                'base/lib/arm64-v8a/libapp.so': official_code + target, 'META-INF/UPLOAD.RSA': b'synthetic'})
            ipa_target = _zip(path('target.ipa'), {
                app + 'Info.plist': _plist('production'), app + 'Runner': signed_production,
                app + 'Frameworks/App.framework/App': official_code + target})
            output = path(f'{build_type}-build.json')
            options = ['--build-type', build_type, '--environment', env, '--channel', channel,
                       '--version', '1.5.0', '--epoch', '1797000001', '--native-build', '1797000001',
                       '--ios-team', 'ABCDE12345', '--apk', apk_target, '--aab', aab_target,
                       '--ipa', ipa_target, '--synthetic', '--out', output]
            code, out = run('record', *options)
            check(f'{build_type} registration record', code == 0)
            if code == 0:
                with open(output, encoding='utf-8') as fh:
                    primary = json.load(fh)
                check(f'{build_type} registers on {env} only',
                      primary.get('build_type') == build_type and primary['environment'] == env)
            other = 'live' if env == 'dev' else 'dev'
            if code == 0:
                with open(output, 'w', encoding='utf-8') as fh:
                    json.dump(dict(primary, synthetic=False, environment=other), fh)
                code, out = run('manifest', '--environment', other, '--confirm', 'apk', output)
                check(f'{build_type} manifest rejects an altered environment', code == 2 and 'build type' in out)
            code, out = run('record', *options[2:])
            check(f'{build_type} record needs an explicit type', code == 2 and '--build-type' in out)
            code, out = run('record', *options, '--environment', other)
            check(f'{build_type} cannot target {other}', code == 2 and 'build type' in out)
            code, out = run('record', *options, '--apk', clean)
            check(f'{build_type} refuses a stale unmarked APK', code == 1 and 'scan=fail' in out)
            wrong = 'beta' if env == 'dev' else 'alpha'
            for artifact in (apk_target, aab_target, ipa_target):
                code, out = run('scan', '--official', artifact, '--build-type', wrong)
                check(f'{build_type} refuses wrong {wrong} target for {artifact[-3:]}',
                      code == 1 and 'rule=build-target' in out)
        mixed = _zip(path('mixed.apk'), {
            'lib/arm64-v8a/libapp.so': official_code + b' MM-BUILD-TARGET:alpha',
            'lib/x86_64/libapp.so': official_code + b' MM-BUILD-TARGET:beta'})
        code, out = run('scan', '--official', '--build-type', 'alpha', mixed)
        check('each architecture must target Alpha', code == 1 and 'rule=build-target' in out)
        unsigned_bundle = _zip(path('unsigned.aab'), {'base/manifest/AndroidManifest.xml': b'x',
                                                       'base/lib/arm64-v8a/libapp.so': official_code})
        code, out = run('record', '--channel', 'beta', '--version', '1.5.0', '--epoch', '1797000001',
                        '--native-build', '1797000001', '--aab', unsigned_bundle,
                        '--synthetic', '--out', path('unsigned-bundle.json'))
        check('record refuses an unsigned bundle', code == 1 and 'scan=fail' in out)
        unsigned_ipa = _zip(path('MeshMapper-1797000002.ipa'), {
            app + 'Info.plist': _plist('production', '1797000002'),
            app + 'Frameworks/App.framework/App': official_code, app + 'Runner': unsigned})
        code, out = run('record', '--channel', 'beta', '--version', '1.5.0', '--epoch', '1797000002',
                        '--native-build', '1797000002', '--ios-team', 'ABCDE12345', '--ipa', unsigned_ipa,
                        '--synthetic', '--out', path('unsigned.json'))
        check('record refuses an unsigned IPA', code == 1 and 'scan=fail' in out)
        with open(record, encoding='utf-8') as fh:
            beta = json.load(fh)
        check('record counts the secret values checked', beta.get('secret_values_checked') == 1)
        unchecked = path('unchecked.json')
        code, out = run('record', '--channel', 'beta', '--version', '1.5.0', '--epoch', '1797000003',
                        '--native-build', '1797000003', '--apk', clean, '--out', unchecked)
        with open(unchecked, encoding='utf-8') as fh:
            unchecked_record = json.load(fh)
        check('a record without values says so', code == 0 and unchecked_record.get('secret_values_checked') == 0
              and 'no secret values were checked' in out)
        kinds = {a['kind']: a for a in beta['artifacts']}
        check('record keeps the API epoch in seconds', beta['epoch'] == 1797000001
              and beta['app_version'] == 'APP-1797000001')
        check('record has the APK signer', kinds['apk']['signer'] == hashlib.sha256(
            b'synthetic-certificate-one').hexdigest())
        check('record leaves the Play delivery signer pending', kinds['aab']['signer'] is None
              and kinds['aab']['upload_signature'] == 'present')
        check('record has the App ID and App Attest signer', kinds['ipa']['publisher'] ==
              'ABCDE12345.net.meshmapper.app' and kinds['ipa']['signer'] == 'appattest:production')
        code, out = run('manifest', '--environment', 'live', '--confirm', 'apk', record)
        check('a test build record is refused', code == 2 and 'never a release' in out)

        beta['synthetic'] = False
        with open(record, 'w', encoding='utf-8') as fh:
            json.dump(beta, fh)
        play = 'b' * 64
        code, out = run('manifest', '--environment', 'live', '--confirm', 'apk',
                        '--confirm', f'aab={play}', '--confirm', 'ipa', record)
        check('a record that checked values has no warning', 'no secret values' not in out)
        rows = json.loads(out[:out.rindex('}') + 1])['releases'] if code == 0 else []
        check('manifest has one row per delivered identity', len(rows) == 3)
        check('manifest uses the confirmed Play signer', any(r['signer'] == play for r in rows))
        check('manifest rows have the import fields', all(sorted(r) == sorted(
            ['platform', 'publisher', 'signer', 'native_build', 'channel', 'version', 'epoch'])
            for r in rows))
        code, out = run('manifest', '--environment', 'live', record)
        check('nothing unconfirmed is imported', code == 2)
        unchecked_record['synthetic'] = False
        with open(unchecked, 'w', encoding='utf-8') as fh:
            json.dump(unchecked_record, fh)
        code, out = run('manifest', '--environment', 'live', '--confirm', 'apk', unchecked)
        check('manifest names a record that checked no values',
              code == 0 and 'no secret values were checked' in out and 'unchecked.json' in out)
        code, out = run('manifest', '--environment', 'live', '--confirm', 'apk', '--confirm', 'ipa', unchecked)
        check('a missing confirmed platform stops import', code == 2 and 'ipa' in out)
        for field, value in (('sha256', None), ('sha256', 'invalid'), ('platform', 'ios')):
            artifact = dict(unchecked_record['artifacts'][0], **{field: value})
            with open(path('bad.json'), 'w', encoding='utf-8') as fh:
                json.dump(dict(unchecked_record, artifacts=[artifact]), fh)
            code, out = run('manifest', '--environment', 'live', '--confirm', 'apk', path('bad.json'))
            check(f'invalid {field} {value} stops import', code == 2)
        with open(path('old-bundle.json'), 'w', encoding='utf-8') as fh:
            json.dump(dict(beta, artifacts=[dict(kinds['aab'], upload_signature='absent')]), fh)
        code, out = run('manifest', '--environment', 'live', '--confirm', f'aab={play}', path('old-bundle.json'))
        check('an old unsigned bundle record stops import', code == 2)
        code, out = run('manifest', '--environment', 'dev', '--confirm', 'apk', record)
        check('another environment is refused', code == 2)

        promoted = dict(beta, channel='stable', app_version='APP-1.5.0')
        with open(path('promoted.json'), 'w', encoding='utf-8') as fh:
            json.dump(promoted, fh)
        code, out = run('manifest', '--environment', 'live', '--confirm', 'apk', record, path('promoted.json'))
        check('one artifact in two channels is refused', code == 2 and 'two channels' in out)

        project = ('isa = XCBuildConfiguration;\n\t\t\tbuildSettings = {\n'
                   '\t\t\t\tAPP_ATTEST_ENVIRONMENT = production;\n'
                   '\t\t\t\tCODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements;\n'
                   '\t\t\t\tINFOPLIST_FILE = Runner/Info.plist;\n\t\t\t};\n\t\t\tname = Release;\n')
        check('a production Release passes the project check', check_project(project) == [])
        check('a Release without App Attest fails the project check',
              len(check_project(project.replace('APP_ATTEST_ENVIRONMENT = production;\n', ''))) == 1)

    failed = [name for name, ok in checks if not ok]
    for name in failed:
        print(f'FAILED: {name}')
    print(f'self-test: {len(checks) - len(failed)} of {len(checks)} checks passed')
    return 1 if failed else 0


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog='check_app_artifacts.py',
                                     description='Inspect release artifacts and write release records.')
    parser.add_argument('--self-test', action='store_true', help='run the built-in checks and exit')
    sub = parser.add_subparsers(dest='command')

    sc = sub.add_parser('scan', help='inspect artifacts offline')
    sc.add_argument('--official', action='store_true',
                    help='also require production App Attest in iOS artifacts')
    sc.add_argument('--build-type', choices=BUILD_TARGETS, help='require the compiled release type')
    sc.add_argument('--unsigned-test-build', action='store_true',
                    help='a local iOS test build without a code signature may lack the App Attest '
                         'entitlement; it is reported as never to be released or uploaded')
    sc.add_argument('--secrets-file', help='file with values that must not appear (never printed)')
    sc.add_argument('paths', nargs='+')
    sc.set_defaults(handler=cmd_scan)

    pj = sub.add_parser('project', help='check the official iOS configurations')
    pj.add_argument('pbxproj')
    pj.set_defaults(handler=cmd_project)

    rc = sub.add_parser('record', help='write the release record of one build')
    rc.add_argument('--build-type', choices=BUILD_TARGETS)
    rc.add_argument('--channel', required=True, choices=['stable', 'beta', 'dev'])
    rc.add_argument('--version', required=True, help='stable version X.Y.Z (the build name)')
    rc.add_argument('--epoch', required=True, help='API epoch, Unix seconds')
    rc.add_argument('--native-build', required=True, help='versionCode and CFBundleVersion')
    rc.add_argument('--environment', default='live', choices=['live', 'dev'],
                    help='server environment whose verifier reviews this build (default live)')
    rc.add_argument('--ios-team', help='Apple team ID of the App ID when the IPA is not signed')
    rc.add_argument('--git-commit')
    rc.add_argument('--secrets-file')
    rc.add_argument('--synthetic', action='store_true',
                    help='mark a build signed with test keys; manifest never imports it')
    rc.add_argument('--apk')
    rc.add_argument('--aab')
    rc.add_argument('--ipa')
    rc.add_argument('--out', required=True)
    rc.set_defaults(handler=cmd_record)

    va = sub.add_parser('verify-alpha-apk', help='verify a signed Alpha APK offline')
    va.add_argument('--record', required=True)
    va.add_argument('--apk', required=True)
    va.add_argument('--trust', required=True, help='reviewed local release trust JSON')
    va.add_argument('--git-commit', required=True, help='reviewed full Git commit')
    sdk = os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT') or '/opt/homebrew/share/android-commandlinetools'
    va.add_argument('--build-tools', default=os.path.join(sdk, 'build-tools', '36.0.0'))
    va.add_argument('--out', help='new file for the private Dev registration manifest')
    va.set_defaults(handler=cmd_verify_alpha_apk)

    mf = sub.add_parser('manifest', help='write the Server release import manifest')
    mf.add_argument('--environment', required=True, choices=['live', 'dev'])
    mf.add_argument('--confirm', action='append', metavar='KIND[=VALUE]',
                    help='apk | aab=PLAY_SIGNING_DIGESTS | ipa[=TEAMID.net.meshmapper.app]')
    mf.add_argument('--out')
    mf.add_argument('records', nargs='+')
    mf.set_defaults(handler=cmd_manifest)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if not args.command:
        parser.print_help()
        return 2
    try:
        return args.handler(args)
    except (OSError, ToolError) as exc:
        print(f'Error: {exc}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
