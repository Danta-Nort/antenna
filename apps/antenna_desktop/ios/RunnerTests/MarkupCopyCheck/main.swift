// SPDX-License-Identifier: AGPL-3.0-only
// The cases of RunnerTests.swift for MarkupCopy.swift (D-220), as a plain program:
//   swiftc -o "$TMPDIR/markup-copy" ios/Runner/MarkupCopy.swift ios/RunnerTests/MarkupCopyCheck/main.swift
//   "$TMPDIR/markup-copy"            # prints "MarkupCopy: 9 checks passed"
import Foundation

var checks = 0
func expect<T: Equatable>(_ got: T, _ want: T, _ what: String) {
  checks += 1
  if got != want {
    print("FAIL \(what): \(got) != \(want)")
    exit(1)
  }
}

expect(MarkupCopy.takes(URL(fileURLWithPath: "/x/contract.pdf")), true, "a PDF is marked up")
expect(MarkupCopy.takes(URL(fileURLWithPath: "/x/scan.PNG")), true, "a picture is marked up")
expect(MarkupCopy.takes(URL(fileURLWithPath: "/x/letter.docx")), false, "a Word document is only shown")
expect(MarkupCopy.takes(URL(fileURLWithPath: "/x/notes.txt")), false, "a text is only shown")
expect(MarkupCopy.takes(URL(fileURLWithPath: "/x/README")), false, "no type, no Markup")

let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("markup-check-\(UUID().uuidString)", isDirectory: true)
try! fm.createDirectory(at: tmp, withIntermediateDirectories: true)
let original = tmp.appendingPathComponent("in/contract (2).pdf")
try! fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
try! Data("original".utf8).write(to: original)
let saved = tmp.appendingPathComponent("ql/Untitled.pdf")
try! fm.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
try! Data("signed".utf8).write(to: saved)
let copy = try! MarkupCopy.keep(saved, as: original, tmp: tmp)
expect(copy.lastPathComponent, "contract (2).pdf", "the copy keeps the original's name")
expect(copy.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "antenna-edited", "in its folder")
expect(try! String(contentsOf: copy, encoding: .utf8) + "|" + String(contentsOf: original, encoding: .utf8),
  "signed|original", "the copy is the edit, the original untouched")
MarkupCopy.drop(original)
MarkupCopy.drop(copy)
expect(fm.fileExists(atPath: copy.path) || !fm.fileExists(atPath: original.path), false,
  "the copy's folder deleted, the original left alone")
try? fm.removeItem(at: tmp)
print("MarkupCopy: \(checks) checks passed")
