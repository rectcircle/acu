import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('release_downloads', Path(__file__).resolve().parents[1] / 'release.py')
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)


class DownloadsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.assets = self.root / 'assets'
        self.assets.mkdir()
        website = self.root / 'website'
        website.mkdir()
        (website / 'download-proxies.json').write_text('[{"name":"Test","prefix":"https://proxy.example/"}]')
        (website / 'index.html').write_text('<!-- DOWNLOADS:START --><!-- DOWNLOADS:END -->')
        self.info = {'assets': []}
        for suffix in ('.dmg', '.tar.gz'):
            name = 'ACU-0.1.13-macos-universal' + suffix
            (self.assets / name).write_bytes(b'app')
            (self.assets / (name + '.sha256')).write_text(hashlib.sha256(b'app').hexdigest() + '  ' + name + '\n')
        for path in self.assets.iterdir():
            self.info['assets'].append({'name': path.name, 'size': path.stat().st_size, 'digest': 'sha256:' + release.digest(path)})

    def generate(self, notes_only=False):
        with patch.object(release, 'ROOT', self.root), patch.object(release, 'release_info', return_value=self.info), patch.object(release.subprocess, 'check_output', return_value='Notes'), patch.object(release, 'gh') as gh:
            release.downloads('v0.1.13', self.assets, notes_only)
            return gh

    def test_generates_matching_links_and_is_repeatable(self):
        self.generate()
        self.generate()
        manifest = json.loads((self.root / 'website/downloads.json').read_text())
        self.assertEqual(len(manifest['assets']), 4)
        page = (self.root / 'website/index.html').read_text()
        for asset in manifest['assets']:
            if asset['name'].endswith('.dmg'):
                self.assertIn('https://proxy.example/' + asset['url'], page)
            else:
                self.assertNotIn(asset['url'], page)
            if not asset['name'].endswith('.sha256'):
                self.assertIn(asset['sha256'], (self.root / 'assets-release-notes.md').read_text())

    def test_old_release_does_not_downgrade_website(self):
        target = self.root / 'website/downloads.json'
        target.write_text('{"version":"0.1.14"}')
        before = (self.root / 'website/index.html').read_text()
        self.generate()
        self.assertEqual(json.loads(target.read_text())['version'], '0.1.14')
        self.assertEqual((self.root / 'website/index.html').read_text(), before)

    def test_notes_only_leaves_website_untouched(self):
        self.generate(True)
        self.assertFalse((self.root / 'website/downloads.json').exists())

    def test_tampered_asset_does_not_edit_release(self):
        next(self.assets.glob('*.dmg')).write_bytes(b'tampered')
        with self.assertRaises(ValueError):
            self.generate()
