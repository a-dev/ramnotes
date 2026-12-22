#!/usr/bin/env python3
"""Offline tests for the layer-boundary checks, run on a copy of check-phase.sh in a scratch repository."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name('check-phase.sh')


class BoundaryTests(unittest.TestCase):
    def check(self, path, text):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / 'scripts').mkdir()
            shutil.copy(SCRIPT, root / 'scripts')
            source = root / path
            source.parent.mkdir(parents=True)
            source.write_text(text)
            project = root / 'RAMnotes.xcodeproj/project.pbxproj'
            project.parent.mkdir()
            project.write_text(f'/* {source.name} in Sources */\n')
            for command in (['init', '-q'], ['add', '.'], ['-c', 'user.name=t', '-c', 'user.email=t@invalid', '-c', 'commit.gpgsign=false',
                                                         'commit', '-qm', 'fixture']):
                subprocess.run(['git', *command], cwd=root, check=True)
            return subprocess.run(['bash', str(root / 'scripts/check-phase.sh')], capture_output=True, text=True)

    def test_accepts_clean_sources(self):
        result = self.check('ramnotes/Application/A.swift', 'import Foundation\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_refuses_boundary_violations(self):
        cases = [('ramnotes/Application/A.swift', 'import AppKit\n', 'imports a UI framework')]
        cases += [('ramnotes/Presentation/V.swift', f'let value: {name}\n', 'Presentation uses a store')
                  for name in ('NoteStore', 'CatalogPersistence', 'RecoveryStore', 'FolderAccess')]
        for path, text, message in cases:
            with self.subTest(text):
                result = self.check(path, text)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(message, result.stdout)

    def test_ignores_links_inside_code(self):
        cases = ['Write `[words](address)` for a link.\n',
                 '```\n[words](address)\n```\n',
                 '~~~\n[words](missing.md)\n~~~\n']
        for text in cases:
            with self.subTest(text):
                result = self.check('docs/a.md', text)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_still_checks_real_links(self):
        cases = ['See [words](missing.md).\n',
                 'See [`code`](missing.md).\n']
        for text in cases:
            with self.subTest(text):
                result = self.check('docs/a.md', text)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn('broken link in docs/a.md: missing.md', result.stdout)


if __name__ == '__main__':
    unittest.main()
