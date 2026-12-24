import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import codex_glm_windows as app


class FakeResponse(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *_args):
        return False


class UpdateFeedTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        isolate = patch.object(app, 'app_data_dir', return_value=self.root)
        isolate.start()
        self.addCleanup(isolate.stop)

    def test_package_names_are_matched_per_platform(self):
        with patch.object(app, 'IS_LINUX', False):
            self.assertEqual(app.parse_update_name('Zhushou-Windows-x64-v1.2.3-build9.zip'),
                             {'version': '1.2.3', 'build': 9})
            self.assertIsNone(app.parse_update_name('Zhushou-Ubuntu-x64-v1.2.3-build9.zip'))
            self.assertIsNone(app.parse_update_name('random.zip'))
        with patch.object(app, 'IS_LINUX', True):
            self.assertEqual(app.parse_update_name('Zhushou-Ubuntu-x64-v1.2.3-build9-with-runtime.zip'),
                             {'version': '1.2.3', 'build': 9})
            self.assertIsNone(app.parse_update_name('Zhushou-Windows-x64-v1.2.3-build9.zip'))

    def test_latest_update_picks_highest_build_and_builds_download_url(self):
        payload = [
            {'id': 'a', 'name': 'Zhushou-Windows-x64-v0.7.1-build77.zip'},
            {'id': 'b', 'name': 'Zhushou-Windows-x64-v0.8.0-build78.zip'},
            {'id': 'c', 'name': 'notes.zip'},
        ]

        def fake_urlopen(_request, timeout=None):
            return FakeResponse(json.dumps(payload).encode())

        with patch.object(app, 'IS_LINUX', False), patch.object(app.urllib.request, 'urlopen', fake_urlopen):
            info = app.latest_update(77)
            self.assertEqual(info['build'], 78)
            self.assertEqual(info['version'], '0.8.0')
            self.assertEqual(info['url'], app.UPDATE_FEED_ORIGIN + '/api/files/b/download')
            self.assertIsNone(app.latest_update(78))

    def test_avatar_seed_is_stable_per_install(self):
        first = app.avatar_seed()
        self.assertEqual(first, app.avatar_seed())
        self.assertTrue((self.root / 'avatar-seed.txt').exists())

    def test_install_root_follows_frozen_executable(self):
        with patch.object(app.sys, 'frozen', True, create=True), \
                patch.object(app.sys, 'executable', str(self.root / '筑手' / '筑手.exe')):
            self.assertEqual(app.install_root(), (self.root / '筑手').resolve())


if __name__ == '__main__':
    unittest.main()
