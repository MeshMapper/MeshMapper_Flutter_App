"""Check Alpha TestFlight availability and Dev downloads. No publishing."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
import urllib.request

import asc_store as asc
from tool.check_app_artifacts import ToolError, _load_record, _epoch, _version

DEV = 'https://dev.meshmapper.net/alpha/'
APK = DEV + 'latest.apk'
HEADERS = {'User-Agent': 'mesh_mapper/1.0 (MeshMapper Alpha release verifier)'}
BETA_LINK = 'https://testflight.apple.com/join/PXxfr5Jr'


def alpha_group():
    groups, _ = asc.get_all(f'/v1/apps/{asc.DEFAULT_APP_ID}/betaGroups')
    alpha = [g for g in groups if g['attributes'].get('name') == 'Alpha Testers'
             and g['attributes'].get('isInternalGroup') is False]
    if len(alpha) != 1:
        raise ToolError('Need exactly one external Alpha Testers group. Beta cannot be substituted.')
    group = alpha[0]
    attrs = group['attributes']
    link = attrs.get('publicLink') or ''
    if (not attrs.get('publicLinkEnabled') or link == BETA_LINK
            or not re.fullmatch(r'https://testflight\.apple\.com/join/[a-zA-Z0-9]{8}', link)):
        raise ToolError('Missing or invalid dedicated Alpha TestFlight public link')
    return group['id'], link


def check_release(version, epoch, group_id, link):
    """Require matching records, Apple delivery and the actual advertised APK."""
    record = _load_record(Path.home() / 'Documents/MeshMapper_Apps/records' / f'MeshMapper-{epoch}.release.json')
    if (record.get('build_type'), record.get('version'), record.get('epoch')) != ('alpha', version, epoch):
        raise ToolError('Expected a Dev Alpha release record for the announced version and build')
    for kind in ('apk', 'ipa'):
        rows = [r for r in record['artifacts'] if r['kind'] == kind]
        if len(rows) != 1 or rows[0]['scan'] != 'pass' or rows[0]['native_build'] != str(epoch):
            raise ToolError(f'Expected a checked {kind} from the announced Alpha build')
        if kind == 'apk':
            apk_digest = rows[0]['sha256']

    build = asc.find_build(asc.DEFAULT_APP_ID, epoch)
    build_path = f"/v1/builds/{build['id']}"
    members, _ = asc.get_all(f'/v1/betaGroups/{group_id}/relationships/builds')
    if (build['id'] not in {row['id'] for row in members}
            or build['attributes'].get('expired') is not False
            or build['attributes'].get('processingState') != 'VALID'
            or asc.get(build_path + '/preReleaseVersion')['data']['attributes']['version'] != version
            or asc.get(build_path + '/buildBetaDetail')['data']['attributes']['externalBuildState']
            != 'IN_BETA_TESTING'):
        raise ToolError('The announced build is not available to Alpha TestFlight testers')

    with urllib.request.urlopen(urllib.request.Request(DEV + 'latest.json', headers=HEADERS), timeout=20) as response:
        latest = json.load(response)
    for platform, url in [('android', APK), ('ios', link)]:
        info = latest.get(platform) or {}
        if (info.get('version'), info.get('build_epoch'), info.get('url')) != (version, epoch, url):
            raise ToolError(f'The advertised {platform} Alpha download does not match the announcement')
    with urllib.request.urlopen(urllib.request.Request(APK, headers=HEADERS), timeout=60) as response:
        digest = hashlib.sha256()
        for block in iter(lambda: response.read(1024 * 1024), b''):
            digest.update(block)
        if digest.hexdigest() != apk_digest:
            raise ToolError('Published APK differs from the scanned Alpha APK')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verify-live', nargs=3, metavar=('VERSION', 'EPOCH', 'TESTFLIGHT_URL'),
                        help='also check the exact release before announcing')
    args = parser.parse_args()
    print('Alpha mapping goes to Dev only and will not update Live.')
    print(f'Android destination: {APK}')
    try:
        group_id, link = alpha_group()
        print(f'Alpha TestFlight: {link}')
        if args.verify_live:
            version, build, expected = args.verify_live
            if link != expected:
                raise ToolError('The announcement does not use the dedicated Alpha TestFlight link')
            check_release(_version(version), _epoch(build), group_id, link)
            print('Both Alpha downloads verified.')
    except (ToolError, asc.Fail, OSError, KeyError, ValueError, TypeError) as exc:
        sys.exit(f'Alpha distribution blocked. {exc}')


if __name__ == '__main__':
    main()
