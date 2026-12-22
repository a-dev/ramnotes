#!/usr/bin/env python3
"""Offline tests for the GitHub publisher's candidate checks and ordering."""

import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('publish_github', Path(__file__).with_name('publish-github.py'))
pub = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(pub)

FEED = b'''<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item><sparkle:version>%d</sparkle:version></item></channel></rss>'''


def setUpModule():
    # test_release.py covers the signature check. These candidates use an unsigned feed.
    patcher = patch.object(pub._RELEASE, 'verify_signed_feed')
    patcher.start()
    unittest.addModuleCleanup(patcher.stop)


def make_candidate(root, build=2, prefix=None):
    c = Path(root)
    (c / 'updates').mkdir()
    files = {f'updates/RAMnotes-1.1.0-{build}.zip': b'zip', f'RAMnotes-1.1.0-{build}.dmg': b'dmg', 'updates/appcast.xml': FEED % build}
    for name, data in files.items():
        (c / name).write_bytes(data)
    (c / 'SHA256.json').write_text(json.dumps({n: hashlib.sha256(d).hexdigest() for n, d in files.items()}))
    (c / 'publication.json').write_text(json.dumps({
        'version': '1.1.0', 'build': build,
        'feed_url': 'https://a-dev.github.io/ramnotes/appcast.xml',
        'download_url_prefix': prefix or f'https://github.com/a-dev/ramnotes/releases/download/1.1.0-{build}',
    }))
    return c


class CandidateTests(unittest.TestCase):
    def test_accepts_matching_candidate(self):
        with tempfile.TemporaryDirectory() as d:
            meta, tag, _, _, assets = pub.candidate(make_candidate(d))
            self.assertEqual(tag, '1.1.0-2')
            self.assertEqual(sorted(a.name for a in assets), ['RAMnotes-1.1.0-2.dmg', 'RAMnotes-1.1.0-2.zip', 'SHA256.json'])

    def test_checks_exact_feed_against_the_production_key(self):
        with tempfile.TemporaryDirectory() as d, \
             patch.object(pub._RELEASE, 'verify_signed_feed', side_effect=ValueError('feed is not signed')) as verify:
            with self.assertRaisesRegex(ValueError, 'not signed'):
                pub.candidate(make_candidate(d))
            verify.assert_called_once_with(FEED % 2, pub._RELEASE.PUBLIC_KEY)

    def test_refuses_changed_bytes(self):
        with tempfile.TemporaryDirectory() as d:
            c = make_candidate(d)
            (c / 'RAMnotes-1.1.0-2.dmg').write_bytes(b'other')
            with self.assertRaisesRegex(ValueError, 'SHA256'):
                pub.candidate(c)

    def test_refuses_foreign_download_prefix(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaisesRegex(ValueError, 'GitHub release'):
                pub.candidate(make_candidate(d, prefix='https://example.test/1.1.0-2'))


    def test_refuses_feed_missing_from_hashes(self):
        with tempfile.TemporaryDirectory() as d:
            c = make_candidate(d)
            hashes = json.loads((c / 'SHA256.json').read_text())
            del hashes['updates/appcast.xml']
            (c / 'SHA256.json').write_text(json.dumps(hashes))
            with self.assertRaisesRegex(ValueError, 'does not list'):
                pub.candidate(c)

    def test_refuses_hashed_paths_outside_the_candidate(self):
        with tempfile.TemporaryDirectory() as d:
            outside = Path(d) / 'outside'
            outside.write_bytes(b'x')
            (Path(d) / 'candidate').mkdir()
            c = make_candidate(Path(d) / 'candidate')
            (c / 'link').symlink_to(outside)
            original = json.loads((c / 'SHA256.json').read_text())
            for name in ('../outside', str(outside), 'link'):
                with self.subTest(name):
                    (c / 'SHA256.json').write_text(json.dumps({**original, name: hashlib.sha256(b'x').hexdigest()}))
                    with self.assertRaisesRegex(ValueError, 'leaves the candidate'):
                        pub.candidate(c)


class PublishOrderTests(unittest.TestCase):
    def run_publish(self, d, live, release=None):
        calls = []

        def gh(*args):
            if args[:2] == ('release', 'view'):
                if release is None:
                    raise pub.subprocess.CalledProcessError(1, 'gh', stderr='release not found')
                return json.dumps(release)
            calls.append(('gh',) + args[:2])
            return ''

        with patch.object(pub, 'live_feed', return_value=('blob', live)), \
             patch.object(pub, 'gh', side_effect=gh), \
             patch.object(pub, 'verify_public', side_effect=lambda *a: calls.append(('verify',))), \
             patch.object(pub.subprocess, 'run', side_effect=lambda *a, **k: calls.append(('feed', json.loads(k['input'])['content']))), \
             patch('sys.argv', ['publish-github.py', '--candidate', str(make_candidate(d)), '--publish']):
            return pub.main(), calls

    def test_feed_replaced_last(self):
        with tempfile.TemporaryDirectory() as d:
            code, calls = self.run_publish(d, FEED % 1)
            self.assertEqual(code, 0)
            self.assertEqual([c[0] for c in calls], ['gh', 'verify', 'feed'])
            self.assertEqual(pub.base64.b64decode(calls[-1][1]), FEED % 2)

    def test_continues_from_published_release_without_changing_it(self):
        with tempfile.TemporaryDirectory() as d:
            code, calls = self.run_publish(d, FEED % 1, {'isDraft': False})
            self.assertEqual(code, 0)
            self.assertEqual([c[0] for c in calls], ['verify', 'feed'])

    def test_refuses_leftover_draft(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.run_publish(d, FEED % 1, {'isDraft': True}), (1, []))

    def test_refuses_build_not_above_live_feed(self):
        with tempfile.TemporaryDirectory() as d:
            code, calls = self.run_publish(d, FEED % 2)
            self.assertEqual((code, calls), (1, []))

    def test_reads_live_build_from_enclosure_attribute(self):
        live = (b'<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
                b'<item><enclosure sparkle:version="%d"/></item></channel></rss>')
        for build, expected in ((1, 0), (2, 1)):
            with self.subTest(build), tempfile.TemporaryDirectory() as d:
                self.assertEqual(self.run_publish(d, live % build)[0], expected)

    def test_refuses_live_item_without_a_build(self):
        with tempfile.TemporaryDirectory() as d:
            code, calls = self.run_publish(d, b'<rss><channel><item/></channel></rss>')
            self.assertEqual((code, calls), (1, []))


if __name__ == '__main__':
    unittest.main()
