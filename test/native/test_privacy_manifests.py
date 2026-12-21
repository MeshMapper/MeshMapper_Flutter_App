"""Check both source files and, when provided, their placement in an exported IPA."""
import os
from pathlib import Path
import plistlib
import unittest
import zipfile


class PrivacyManifests(unittest.TestCase):
    def test_required_reasons(self):
        ios = Path(__file__).resolve().parents[2] / 'ios'
        for target, bundle, category, reasons in [
            ('Runner', '', 'DiskSpace', {'85F4.1', 'E174.1'}),
            ('MeshMapperWatch', 'Watch/MeshMapperWatch.app/', 'UserDefaults', {'CA92.1'}),
        ]:
            with self.subTest(target=target):
                source = plistlib.loads((ios / target / 'PrivacyInfo.xcprivacy').read_bytes())
                declarations = {
                    entry['NSPrivacyAccessedAPIType']: set(entry['NSPrivacyAccessedAPITypeReasons'])
                    for entry in source['NSPrivacyAccessedAPITypes']
                }
                self.assertEqual(declarations['NSPrivacyAccessedAPICategory' + category], reasons)
                if 'TEST_IPA' in os.environ:
                    with zipfile.ZipFile(os.environ['TEST_IPA']) as ipa:
                        path = 'Payload/Runner.app/' + bundle + 'PrivacyInfo.xcprivacy'
                        self.assertEqual(plistlib.loads(ipa.read(path)), source)


if __name__ == '__main__':
    unittest.main()
