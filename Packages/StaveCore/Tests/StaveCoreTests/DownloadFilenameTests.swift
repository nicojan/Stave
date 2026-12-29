import Foundation
import Testing
@testable import StaveCore

/// Plan 3's Carried file-name fixes (plan 5 Task 14).
@Suite struct DownloadFilenameTests {
    /// A name never starts with a combining mark: it would attach to whatever the file manager or Finder draws before it.
    @Test func leadingCombiningMarkStripped() {
        #expect(DownloadFilename.sanitized("\u{301}report.pdf") == "report.pdf")
        #expect(DownloadFilename.sanitized("\u{301}\u{308}\u{20DD}x.txt") == "x.txt")
        #expect(DownloadFilename.sanitized(".\u{301}x") == "x")
        // A mark after a base letter stays: it is part of the letter.
        #expect(DownloadFilename.sanitized("e\u{301}t\u{e9}.pdf") == "e\u{301}t\u{e9}.pdf")
        #expect(DownloadFilename.sanitized("\u{301}") == "download")
    }

    /// `a.tar.gz` is numbered `a (2).tar.gz`, not `a.tar (2).gz`.
    @Test func multiDotExtensionNumbered() {
        let dir = URL(fileURLWithPath: "/private/tmp/stave-dl-test", isDirectory: true)
        let taken: Set<String> = ["a.tar.gz", "b.tar.bz2", "c.gz", "d.TAR.GZ", "e.tar"]
        let exists: (URL) -> Bool = { taken.contains($0.lastPathComponent) }
        #expect(DownloadFilename.unique("a.tar.gz", in: dir, exists: exists).lastPathComponent == "a (2).tar.gz")
        #expect(DownloadFilename.unique("b.tar.bz2", in: dir, exists: exists).lastPathComponent == "b (2).tar.bz2")
        #expect(DownloadFilename.unique("c.gz", in: dir, exists: exists).lastPathComponent == "c (2).gz")
        #expect(DownloadFilename.unique("d.TAR.GZ", in: dir, exists: exists).lastPathComponent == "d (2).TAR.GZ")
        #expect(DownloadFilename.unique("e.tar", in: dir, exists: exists).lastPathComponent == "e (2).tar")
        #expect(DownloadFilename.unique("v1.2.zip", in: dir, exists: { $0.lastPathComponent == "v1.2.zip" }).lastPathComponent == "v1.2 (2).zip")
    }

    /// Invisible code points that make a name look like another one are dropped anywhere in it.
    @Test func invisibleCodePointsRemoved() {
        let invisible: [Unicode.Scalar] = ["\u{061C}", "\u{2028}", "\u{2029}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"]
        for scalar in invisible {
            #expect(DownloadFilename.sanitized("re\(scalar)port.pdf") == "report.pdf", "U+\(String(scalar.value, radix: 16))")
            #expect(DownloadFilename.sanitized("report.pdf\(scalar)") == "report.pdf")
        }
        #expect(DownloadFilename.sanitized("\u{200B}\u{FEFF}") == "download")
    }

    /// The joiners stay where they do something: inside an emoji sequence, and beside a letter of a script that uses them (Persian, Hindi).
    @Test func workingJoinersKept() {
        let kept = [
            "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}.png",             // family
            "\u{2764}\u{FE0F}\u{200D}\u{1F525}.png",                       // heart on fire
            "\u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB} notes.txt",               // technologist with a skin tone
            "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}.pdf",   // Persian
            "PDF\u{200C}\u{0647}\u{0627}.zip",                              // a Persian ending on a Latin word
            "\u{0915}\u{094D}\u{200D}\u{0937}.pdf"                         // Hindi half form
        ]
        for name in kept {
            #expect(Array(DownloadFilename.sanitized(name).unicodeScalars) == Array(name.unicodeScalars), "\(name)")
        }
    }

    /// Anywhere else a joiner is only a way to make two names look the same, so it goes.
    @Test func idleJoinersRemoved() {
        func scalars(_ name: String) -> [Unicode.Scalar] { Array(DownloadFilename.sanitized(name).unicodeScalars) }
        for joiner in ["\u{200C}", "\u{200D}"] {
            #expect(scalars("report.p\(joiner)df") == Array("report.pdf".unicodeScalars))
            #expect(scalars("1\(joiner)2.pdf") == Array("12.pdf".unicodeScalars))
            #expect(scalars("\(joiner)\u{0647}.pdf") == Array("\u{0647}.pdf".unicodeScalars))
            #expect(scalars("\u{0647}.\(joiner)\u{0647}") == Array("\u{0647}.\u{0647}".unicodeScalars))
            #expect(scalars("\u{0647}\(joiner)") == Array("\u{0647}".unicodeScalars))
        }
        // A run keeps one, and a zero-width space beside a joiner still goes.
        #expect(scalars("\u{0645}\u{200C}\u{200C}\u{200B}\u{200C}\u{0647}") == Array("\u{0645}\u{200C}\u{0647}".unicodeScalars))
        // U+200C has no work in an emoji sequence.
        #expect(scalars("\u{1F468}\u{200C}\u{1F469}.png") == Array("\u{1F468}\u{1F469}.png".unicodeScalars))
        // A variation selector on a letter makes no emoji of it.
        #expect(!scalars("report\u{FE0F}\u{200D}\u{1F525}.pdf").contains("\u{200D}"))
        // A long name cut behind a joiner doesn't keep it before the extension.
        for lead in ["", "a"] {
            let long = scalars(lead + String(repeating: "\u{06CC}\u{200C}", count: 100) + "\u{06CC}.pdf")
            #expect(long[long.count - 5] == "\u{06CC}")
        }
        // An override can't come in behind a joiner.
        #expect(scalars("\u{0645}\u{200D}\u{202E}\u{0647}.pdf") == Array("\u{0645}\u{200D}\u{0647}.pdf".unicodeScalars))
    }

    /// A page picks the name, so a very long run of joiners must not take long.
    @Test(.timeLimit(.minutes(1))) func aLongRunOfJoinersIsQuick() {
        let name = "a" + String(String.UnicodeScalarView(repeatElement("\u{200D}", count: 200_000))) + "b.txt"
        let clock = ContinuousClock(), start = clock.now
        #expect(DownloadFilename.sanitized(name) == "ab.txt")
        #expect(clock.now - start < .seconds(5))
    }

    /// One letter with more marks than fit leaves no stem; the extension alone would be a hidden file.
    @Test func aStemThatDoesNotFitIsNoHiddenFile() {
        #expect(DownloadFilename.sanitized("a" + String(repeating: "\u{301}", count: 110) + ".zshrc") == "download.zshrc")
    }

    /// Blank-looking characters beyond the zero-width ones: soft hyphen, combining grapheme joiner, Mongolian vowel separator, invisible
    /// math operators, Hangul fillers.
    @Test func blankLookingCodePointsRemoved() {
        let blank: [Unicode.Scalar] = ["\u{00AD}", "\u{034F}", "\u{180E}", "\u{2061}", "\u{2062}", "\u{2063}", "\u{2064}", "\u{115F}", "\u{1160}", "\u{3164}", "\u{FFA0}"]
        for scalar in blank {
            #expect(DownloadFilename.sanitized("re\(scalar)port.pdf") == "report.pdf", "U+\(String(scalar.value, radix: 16))")
            #expect(DownloadFilename.sanitized("\(scalar)report.pdf\(scalar)") == "report.pdf")
        }
        #expect(DownloadFilename.sanitized("\u{3164}\u{FFA0}") == "download")
    }
}
