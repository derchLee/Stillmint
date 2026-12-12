#!/usr/bin/env python3
"""Release tooling contract checks; no network, Xcode, signing or backend calls."""
import importlib.util
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('release_readiness', Path(__file__).with_name('check-release-readiness.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ReleaseReadinessTests(unittest.TestCase):
    def setUp(self):
        self.config = json.loads((Path(__file__).resolve().parents[1] / 'docs/release/release-config.owner-input.json').read_text())

    def checks(self, result):
        return {check['id']: check for check in result['checks']}

    def test_current_compiled_origin_replaces_all_legacy_url_keys(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory)
            info = {'CFBundleIdentifier': self.config['bundleID'], 'CKWebsiteURL': self.config['websiteURL'],
                    'CKLifetimeProductID': self.config['lifetimeProductID'],
                    'CFBundleShortVersionString': self.config['marketingVersion'], 'CFBundleVersion': self.config['buildNumber'],
                    'NSPhotoLibraryUsageDescription': 'Review authorized photos.', 'NSPhotoLibraryAddUsageDescription': 'Stillmint saves copies and keeps your originals.'}
            (app / 'Info.plist').write_bytes(plistlib.dumps(info))
            (app / 'PrivacyInfo.xcprivacy').write_bytes(plistlib.dumps({}))
            checks = self.checks(module.audit(self.config, app))
            self.assertEqual(checks['artifact.CKWebsiteURL']['status'], 'PASS')
            self.assertEqual(checks['artifact.websiteOrigin']['status'], 'PASS')
            self.assertEqual(checks['artifact.NSPhotoLibraryAddUsageDescription']['status'], 'PASS')
            self.assertFalse(any('CKPrivacyPolicyURL' in key or 'CKTermsOfUseURL' in key or 'CKSupportURL' in key for key in checks))
            info['CFBundleVersion'] = '14'
            (app / 'Info.plist').write_bytes(plistlib.dumps(info))
            self.assertEqual(self.checks(module.audit(self.config, app))['artifact.CFBundleVersion.matchesConfig']['status'], 'BLOCKED')

    def test_base_paths_and_queries_cannot_silently_change_resolver_routes(self):
        for base in ['https://stillmint.upupdays.com/en/', 'https://stillmint.upupdays.com/?lang=en', 'http://stillmint.upupdays.com', 'https://example.com']:
            with self.subTest(base=base):
                config = {**self.config, 'websiteURL': base}
                self.assertEqual(self.checks(module.audit(config))['websiteURL']['status'], 'BLOCKED')

    def test_all_seven_locales_and_four_pages_are_fetched_without_external_gate_approval(self):
        visited = []
        class Response:
            status = 200
            def __init__(self, url): self.url = url
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def read(self, limit): return b'<html>' + b'policy content ' * 20 + b'</html>'
        def fetch(request, timeout):
            visited.append(request.full_url)
            return Response(request.full_url)
        with patch.object(module.urllib.request, 'urlopen', side_effect=fetch):
            result = module.audit(self.config, check_urls=True)
        expected = {self.config['websiteURL'] + '/' + language + '/' + (page + '/' if page else '')
                    for language in ['en', 'zh-Hans', 'de', 'es', 'fr', 'ja', 'ko'] for page in ['', 'privacy', 'terms', 'support']}
        self.assertEqual(set(visited), expected)
        self.assertEqual(len(visited), 28)
        self.assertEqual(result['decision'], 'BLOCKED')
        self.assertFalse(result['uploadsPerformed'])
        self.assertEqual(self.checks(result)['legalOwner']['status'], 'BLOCKED')

    def test_local_fixtures_are_not_shipping_artifacts(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory)
            (app / 'Info.plist').write_bytes(plistlib.dumps({}))
            (app / 'fixture.storekit').write_text('{}')
            self.assertEqual(self.checks(module.audit(self.config, app))['artifact.noStoreKitFixture']['status'], 'BLOCKED')


if __name__ == '__main__':
    unittest.main()
