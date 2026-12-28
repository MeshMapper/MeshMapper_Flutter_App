"""Offline release checks. No signing keys, downloads or store changes."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from tool import alpha_release as alpha, check_app_artifacts as checks


EPOCH = 1798400000
VERSION = '1.6.0'
TEST_LINK = 'https://testflight.apple.com/join/TESTonly'


class AlphaApk(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        root = Path(workspace.name)
        self.args = argparse.Namespace(
            apk=str(root / f'MeshMapper-{EPOCH}.apk'), record=str(root / 'record.json'),
            out=str(root / 'manifest.json'), trust=str(root / 'trust.json'),
            git_commit='a' * 40, build_tools='android-tools')
        checks._signed_apk(self.args.apk, [b'test'], b'MM-BUILD-TARGET:alpha')
        self.entry = checks.artifact_entry('apk', self.args.apk, str(EPOCH), None, [], 'alpha')
        self.record = dict(format=checks.RECORD_FORMAT, synthetic=False, version=VERSION,
                           epoch=EPOCH, app_version=f'APP-{EPOCH}', git_commit=self.args.git_commit,
                           build_type='alpha', environment='dev', channel='beta', artifacts=[self.entry])
        Path(self.args.trust).write_text(json.dumps({'apk_signer': self.entry['signer']}))
        self.signature = 'Signer #1 certificate SHA-256 digest: ' + self.entry['signer']
        self.package = f"package: name='{checks.PACKAGE}' versionCode='{EPOCH}' versionName='{VERSION}'"

    def verify(self):
        Path(self.args.record).write_text(json.dumps(self.record))
        with patch.object(subprocess, 'run', side_effect=[
                subprocess.CompletedProcess([], 0, stdout=value)
                for value in (self.signature, self.package)]) as run:
            checks.cmd_verify_alpha_apk(self.args)
            self.assertEqual([Path(call.args[0][0]).name for call in run.call_args_list], ['apksigner', 'aapt2'])

    def test_import_is_android_dev_only(self):
        self.verify()
        expected, _, _ = checks.build_manifest([self.args.record], 'dev', ['apk'])
        self.assertEqual(json.loads(Path(self.args.out).read_text()), expected)

    def test_refuses_substitutions(self):
        for key, value in [('synthetic', True), ('environment', 'live'), ('build_type', 'dev'),
                           ('git_commit', 'b' * 40), ('epoch', EPOCH + 1), ('version', '1.6.1')]:
            with self.subTest(key=key), patch.dict(self.record, {key: value}), self.assertRaises(checks.ToolError):
                self.verify()
        with patch.dict(self.entry, sha256='0' * 64), self.assertRaises(checks.ToolError):
            self.verify()
        checks._signed_apk(self.args.apk, [b'test'], b'MM-BUILD-TARGET:beta')
        with self.assertRaises(checks.ToolError):
            self.verify()
        self.assertFalse(Path(self.args.out).exists())

    def test_requires_verified_trusted_certificate(self):
        with patch.object(subprocess, 'run', side_effect=subprocess.CalledProcessError(1, 'verify')):
            with self.assertRaises(checks.ToolError):
                checks.android_apk_identity(self.args.apk, self.args.build_tools)
        self.signature = 'Signer #1 certificate SHA-256 digest: ' + '0' * 64
        with self.assertRaises(checks.ToolError):
            self.verify()
        self.assertFalse(Path(self.args.out).exists())


class AlphaDistribution(unittest.TestCase):
    @patch.object(alpha.asc, 'get_all')
    def test_dedicated_group_required(self, groups):
        attrs = dict(name='Alpha Testers', isInternalGroup=False, publicLinkEnabled=True, publicLink=TEST_LINK)
        group = dict(id='alpha', attributes=attrs)
        groups.return_value = ([group], [])
        self.assertEqual(alpha.alpha_group(), ('alpha', TEST_LINK))
        for change in [dict(name='Beta Testers'), dict(isInternalGroup=True),
                       dict(publicLinkEnabled=False), dict(publicLink=alpha.BETA_LINK)]:
            with patch.dict(attrs, change), self.assertRaises(checks.ToolError):
                alpha.alpha_group()
        groups.return_value = ([group, group], [])
        with self.assertRaises(checks.ToolError):
            alpha.alpha_group()

    @patch.object(alpha, '_load_record')
    @patch.object(alpha.asc, 'find_build')
    @patch.object(alpha.asc, 'get_all')
    @patch.object(alpha.asc, 'get')
    @patch.object(alpha.urllib.request, 'urlopen')
    def test_both_downloads_must_be_live(self, download, get, groups, build, record):
        record.return_value = dict(build_type='alpha', version=VERSION, epoch=EPOCH, artifacts=[
            dict(kind=kind, scan='pass', native_build=str(EPOCH), sha256=hashlib.sha256(b'apk').hexdigest())
            for kind in ('apk', 'ipa')])
        build.return_value = {'id': '1', 'attributes': {'expired': False, 'processingState': 'VALID'}}
        groups.return_value = ([{'id': '1'}], [])
        get.return_value = {'data': {'attributes': {'version': VERSION, 'externalBuildState': 'IN_BETA_TESTING'}}}
        latest = {os: dict(version=VERSION, build_epoch=EPOCH, url=url)
                  for os, url in [('ios', TEST_LINK), ('android', alpha.APK)]}

        def check(apk=b'apk'):
            download.side_effect = [io.BytesIO(json.dumps(latest).encode()), io.BytesIO(apk)]
            alpha.check_release(VERSION, EPOCH, 'alpha', TEST_LINK)

        check()
        for call in download.call_args_list:
            self.assertIn('Alpha release verifier', call.args[0].get_header('User-agent'))
        with self.assertRaises(checks.ToolError):
            check(b'wrong')
        with patch.dict(latest['ios'], build_epoch=EPOCH - 1), self.assertRaises(checks.ToolError):
            check()
        groups.return_value = ([], [])
        with self.assertRaises(checks.ToolError):
            check()


if __name__ == '__main__':
    unittest.main()
