#!/usr/bin/env python3
"""Check TrashService against a real disk image. The sandboxed hosted tests cannot write to another volume."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MAIN = """
import Foundation
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let service = TrashService()
let before = service.contains(source)
let trashed = try service.move(source)
print(before, trashed.path != source.path, service.contains(trashed))
"""


class TrashServiceTests(unittest.TestCase):
    def test_file_in_the_trash_of_another_volume_is_trashed(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            image, volume = work / "notes.dmg", work / "volume"
            (work / "main.swift").write_text(MAIN)
            build = ["xcrun", "swiftc", "-swift-version", "6", "-module-cache-path", work / "cache"]
            subprocess.run([*build, "-parse-as-library", "-emit-library", "-static", "-emit-module", "-module-name", "ramnotesDomain",
                            "-emit-module-path", work / "ramnotesDomain.swiftmodule", "-o", work / "libramnotesDomain.a",
                            *sorted((ROOT / "ramnotes/Domain").glob("*.swift"))], check=True, capture_output=True)
            subprocess.run([*build, "-I", work, "-L", work, "-lramnotesDomain", "-o", work / "probe", work / "main.swift",
                            ROOT / "ramnotes/Infrastructure/Files/TrashService.swift"], check=True, capture_output=True)
            subprocess.run(["hdiutil", "create", "-size", "10m", "-fs", "APFS", "-volname", "RAMnotes Test", image],
                           check=True, capture_output=True)
            subprocess.run(["hdiutil", "attach", "-nobrowse", "-mountpoint", volume, image], check=True, capture_output=True)
            try:
                note = volume / "note.txt"
                note.write_text("original")
                result = subprocess.run([work / "probe", note], check=True, capture_output=True, text=True)
            finally:
                subprocess.run(["hdiutil", "detach", "-force", volume], check=True, capture_output=True)
            self.assertEqual(result.stdout.split(), ["false", "true", "true"])


if __name__ == "__main__":
    unittest.main()
