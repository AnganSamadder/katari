import Foundation
import SwiftUI
import WebKit
import struct ReadiumShared.Link
import ReadiumZIPFoundation
import XCTest
@testable import LightNovelApp

final class EPUBImportTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        return try XCTUnwrap(bundle.url(forResource: name, withExtension: "epub"))
    }

    private func staging() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testEmptyMetadataDoesNotHideUsableValuesOrAddBlankAuthors() async throws {
        let archive = try await EPUBArchive(url: fixture("LanternFerry"))
        let path = "OEBPS/content.opf"
        let data = try await archive.read(path)
        let opf = String(decoding: data, as: UTF8.self).replacingOccurrences(
            of: "<dc:title>", with: "<dc:title> </dc:title><dc:creator/><dc:language> </dc:language><dc:title>"
        )
        let source = try await variation([path: Data(opf.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(edition.title, "The Lantern Ferry")
        XCTAssertEqual(edition.author, "Aki Mori")
        XCTAssertEqual(edition.language, "en")
    }

    func testEnglishOrderRangesAndRepeatedPlate() async throws {
        let directory = try staging()
        let source = try fixture("LanternFerry")
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        XCTAssertEqual(edition.title, "The Lantern Ferry")
        XCTAssertEqual(edition.author, "Aki Mori")
        XCTAssertEqual(edition.chapters.map(\.title), ["The last crossing", "The morning ticket"])
        XCTAssertEqual(edition.passages.prefix(3).map(\.spokenText), [
            "A folded ticket lay beneath the lantern.", "From the far bank came the sound of a bell.",
            "Mira waited until its echo had crossed the water."
        ])
        let bell = edition.passages[1].anchor
        XCTAssertEqual(bell.selector, "#bell")
        XCTAssertEqual(edition.passages[2].anchor.offset, bell.length + 1)
        XCTAssertEqual(edition.artwork.map(\.reachedAt), [1, 5])
        XCTAssertEqual(Set(edition.artwork.map(\.resourcePath)).count, 1)
        XCTAssertEqual(Set(edition.artwork.map(\.id)).count, 2)
        XCTAssertEqual(Set(edition.passages.map(\.id)).count, edition.passages.count)
        let files = EditionFiles(directory: directory)
        XCTAssertEqual(try Data(contentsOf: files.original), try Data(contentsOf: source))
        let again = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(again, edition)
    }
}

extension EPUBImportTests {
    func testSharedCollectionAndSubtitleDoNotIdentifyUnrelatedTranslations() async throws {
        let edition = try await withMetadata("""
        <dc:title id="collection">Harbor Tales</dc:title><meta property="title-type" refines="#collection">collection</meta>
        <dc:title id="t">At Dawn</dc:title><meta property="title-type" refines="#t">main</meta>
        <dc:title id="s">The Archive</dc:title><meta property="title-type" refines="#s">subtitle</meta>
        <meta property="alternate-script" refines="#s">Shared subtitle</meta>
        <dc:date opf:event="creation" xmlns:opf="http://www.idpf.org/2007/opf">2010</dc:date>
        <dc:date opf:event="publication" xmlns:opf="http://www.idpf.org/2007/opf">2018</dc:date>
        <dc:language>en</dc:language>
        """)
        let details = try XCTUnwrap(edition.information)
        XCTAssertTrue(details.alternateTitles.isEmpty)
        XCTAssertEqual(details.series, "Harbor Tales")
        XCTAssertEqual(details.published, "2018")
        XCTAssertTrue(ShelfBook(edition).matches(ShelfQuery("Shared subtitle")))
    }

    func testDamagedOptionalJacketDoesNotInvalidateReadableSpine() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let original = try await base.read("OEBPS/content.opf")
        let image = try await base.read("OEBPS/Images/landing.jpg")
        let opf = String(decoding: original, as: UTF8.self).replacingOccurrences(of: "</manifest>",
            with: #"<item id="cover" href="Images/outside.jpg" media-type="image/jpeg" properties="cover-image"/></manifest>"#)
        let path = "OEBPS/Images/outside.jpg"
        let url = try await variation(["OEBPS/content.opf": Data(opf.utf8), path: image])
        var bytes = try Data(contentsOf: url)
        let name = try XCTUnwrap(bytes.range(of: Data(path.utf8), options: .backwards))
        let central = name.lowerBound - 46
        XCTAssertEqual(Array(bytes[central..<(central + 4)]), [0x50, 0x4b, 1, 2])
        bytes[central + 16] ^= 1
        try bytes.write(to: url)
        let damaged = try await EPUBArchive(url: url)
        do { _ = try await damaged.read(path); XCTFail("The cover fixture should fail checksum validation") }
        catch EPUBImportError.malformed {}
        let edition = try await EPUBImporter().prepare(source: url, in: staging())
        XCTAssertNil(edition.coverResource)
        XCTAssertEqual(edition.passages.first?.anchor.quote, "A folded ticket lay beneath the lantern.")
    }

    func testOffSpineCoverIsRetainedAndInteriorArtIsNotMistakenForOne() async throws {
        let fixture = try fixture("LanternFerry")
        let base = try await EPUBArchive(url: fixture)
        let original = try await base.read("OEBPS/content.opf")
        let opf = String(decoding: original, as: UTF8.self)
        let originalEdition = try await EPUBImporter().prepare(source: fixture, in: staging())
        XCTAssertNil(originalEdition.coverResource)
        for isModern in [true, false] {
            let property = isModern ? #" properties="cover-image""# : ""
            let jacket = #"<item id="jacket" href="Images/outside.jpg" media-type="image/jpeg"\#(property)/>"#
            var book = opf.replacingOccurrences(of: "</manifest>", with: jacket + "</manifest>")
            if !isModern {
                book = book.replacingOccurrences(of: "</metadata>", with: #"<meta name="cover" content="jacket"/></metadata>"#)
            }
            let image = try await base.read("OEBPS/Images/landing.jpg")
            let url = try await variation(["OEBPS/content.opf": Data(book.utf8), "OEBPS/Images/outside.jpg": image])
            let directory = try staging()
            let edition = try await EPUBImporter().prepare(source: url, in: directory)
            let path = try XCTUnwrap(edition.coverResource)
            let file = EditionFiles(directory: directory).resources.appendingPathComponent(path)
            XCTAssertFalse(try Data(contentsOf: file).isEmpty)
            XCTAssertTrue(edition.artwork.allSatisfy { $0.resourcePath != path })
        }
    }

    func testWelcomeGalleryAndBareIllustrationHaveIndependentListeningCues() async throws {
        let opening = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Welcome</title></head><body>
            <section epub:type="cover"><svg><image href="../Images/landing.jpg"/></svg></section>
            <p>Begin Reading</p><p>Table of Contents</p><p>Copyright Page</p>
            <p>The publisher respects the value of copyright. All rights reserved.</p>
            <div class="gallery"><img src="../Images/landing.jpg" alt="Foldout"/>
            <img src="../Images/landing.jpg" alt=""/></div><div class="logo"><img src="../Images/landing.jpg"/></div>
            </body></html>
            """
        let story = """
            <html><body><p>One bright day.</p><img alt="" src="../Images/landing.jpg"/>
            <p>At the river.</p><img aria-hidden="true" src="../Images/landing.jpg"/><p>At home.</p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(opening.utf8), "OEBPS/Text/ch2.xhtml": Data(story.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        let start = try XCTUnwrap(edition.storyStart)
        XCTAssertEqual(edition.passages[start].anchor.quote, "One bright day.")
        XCTAssertEqual(edition.passages.first?.anchor.quote, "Begin Reading")
        XCTAssertEqual(edition.coverResource, edition.artwork.first?.resourcePath)
        XCTAssertEqual(edition.artwork.map(\.listeningAt), [0, start, start, nil, start + 1, nil])
        XCTAssertTrue(ReachedArtwork(edition: edition, position: start).plates.isEmpty)
    }

    func testListeningSkipsTitleAndCreditSubtreesWithoutMovingReaderArt() async throws {
        let mixed = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Title Page</title></head><body>
            <section epub:type="frontmatter">
              <section epub:type="titlepage"><svg><image href="../Images/landing.jpg"/></svg></section>
              <div class="gallery"><img src="../Images/landing.jpg" alt="Foldout"/></div>
              <div class="character-sheet"><img src="../Images/landing.jpg" alt="Cast"/></div>
              <section epub:type="halftitlepage"><img src="../Images/landing.jpg"/></section>
              <div role="doc-credits"><img src="../Images/landing.jpg"/></div>
              <img src="../Images/landing.jpg" alt="Title Page"/>
            </section>
            <section epub:type="prologue"><p id="arrival">The ferry arrived.</p>
              <figure class="imprint"><img src="../Images/landing.jpg" alt="Publisher"/></figure>
              <figure><img src="../Images/landing.jpg" alt="Landing"/></figure>
              <p id="departure">The ferry departed.</p></section>
            </body></html>
            """
        let next = "<html><body><p>At dawn.</p></body></html>"
        let url = try await variation(["OEBPS/Text/ch1.xhtml": Data(mixed.utf8), "OEBPS/Text/ch2.xhtml": Data(next.utf8)])
        let edition = try await EPUBImporter().prepare(source: url, in: staging())
        XCTAssertEqual(edition.passages.prefix(2).map(\.anchor.selector), ["#arrival", "#departure"])
        XCTAssertEqual(edition.artwork.map(\.listeningAt), [nil, 0, 0, nil, nil, nil, nil, 1])
        XCTAssertEqual(edition.artwork.map(\.reachedAt), [nil, nil, nil, nil, nil, nil, 1, 1])
        XCTAssertEqual(ReachedArtwork(edition: edition, position: 1).plates.map(\.alt), ["Publisher", "Landing"])
    }

    func testStandaloneListeningPlateUsesDocumentTitleFilenameAndLocalSemantics() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let original = try await base.read("OEBPS/content.opf")
        let opf = String(decoding: original, as: UTF8.self)
        let image = #"<img src="../Images/landing.jpg" alt=""/>"#
        let story = "<html><body><p>The ferry departed.</p></body></html>"
        for (stem, title, body, included) in [
            ("ch1", "Title Page", image, false),
            ("ch1", "Title Page", "<h1>Title Page</h1>\(image)", false),
            ("half-title", "The Lantern Ferry", image, false),
            ("title", "The Lantern Ferry", image, false),
            ("ch1", "奥付", image, false),
            ("ch1", "Title Page", "<section role=\"doc-chapter\">\(image)</section>", true),
            ("ch1", "The Title Page Mystery", image, true),
        ] {
            let page = "<html><head><title>\(title)</title></head><body>\(body)</body></html>"
            let package = opf.replacingOccurrences(of: "Text/ch1.xhtml", with: "Text/\(stem).xhtml")
            let url = try await variation(["OEBPS/content.opf": Data(package.utf8),
                                           "OEBPS/Text/\(stem).xhtml": Data(page.utf8),
                                           "OEBPS/Text/ch2.xhtml": Data(story.utf8)])
            let edition = try await EPUBImporter().prepare(source: url, in: staging())
            XCTAssertEqual(edition.artwork.map(\.listeningAt), [included ? 0 : nil], "\(stem) \(title)")
            let start = body.hasPrefix("<h1>") ? 1 : 0
            XCTAssertEqual(edition.storyStart ?? 0, start, "\(stem) \(title)")
            XCTAssertEqual(edition.listeningChapters.first?.start, start)
            XCTAssertEqual(edition.passages[start].anchor.quote, "The ferry departed.")
            if start == 1 { XCTAssertEqual(edition.passages.first?.anchor.quote, "Title Page") }
        }
    }

    func testListeningRecognizesAnUnlabelledTitlePlateByGuideOrLandmarkOnly() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let package = String(decoding: try await base.read("OEBPS/content.opf"), as: UTF8.self)
            .replacingOccurrences(of: "Text/ch1.xhtml", with: "Text/page01.xhtml")
        let picture = #"<img src="../Images/landing.jpg" alt=""/>"#
        for (guide, marker, included) in [("title-page", "frontmatter", false), ("front-matter", "titlepage", false),
                                         ("copyright-page", "frontmatter", false), ("front-matter", "credits", false),
                                         ("front-matter", "frontmatter", true)] {
            let reference = #"<guide><reference type="\#(guide)" href="Text/page01.xhtml"/></guide>"#
            let opf = package.replacingOccurrences(of: "</package>", with: reference + "</package>")
            let navigation = """
                <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="landmarks"><ol>
                <li><a epub:type="\(marker)" href="page01.xhtml">Page one</a></li></ol></nav></body></html>
                """
            let page = "<html><head><title>Page one</title></head><body>\(picture)</body></html>"
            let gallery = "<html><body><div class=\"gallery\">\(picture)</div><p>The ferry departed.</p></body></html>"
            let source = try await variation(["OEBPS/content.opf": Data(opf.utf8), "OEBPS/Text/nav.xhtml": Data(navigation.utf8),
                                              "OEBPS/Text/page01.xhtml": Data(page.utf8), "OEBPS/Text/ch2.xhtml": Data(gallery.utf8)])
            let book = try await EPUBImporter().prepare(source: source, in: staging())
            XCTAssertEqual(book.artwork.map(\.listeningAt), [included ? 0 : nil, 0], "\(guide), \(marker)")
            XCTAssertEqual(book.passages.map(\.anchor.quote), ["The ferry departed."])
        }
    }

    func testListeningExcludesOnlyTheLandmarkFragmentEvenInAnSVG() async throws {
        let navigation = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="landmarks"><ol>
            <li><a epub:type="titlepage" href="ch1.xhtml#plate">Printed title</a></li>
            <li><a epub:type="imprint" href="ch1.xhtml#publication">Printed credits</a></li>
            <li><a epub:type="titlepage" href="ch1.xhtml#inner">Title insert</a></li>
            <li><a epub:type="credits" href="ch1.xhtml#anchor">Credits figure</a></li>
            </ol></nav></body></html>
            """
        let page = """
            <html><body>
            <section id="plate"><img src="../Images/landing.jpg" alt="Page 1"/></section>
            <div class="gallery"><img src="../Images/landing.jpg" alt="Cast"/></div>
            <svg><image id="publication" href="../Images/landing.jpg"/></svg>
            <svg aria-label="Part one"><image id="inner" href="../Images/landing.jpg"/></svg>
            <figure><a id="anchor"></a><img src="../Images/landing.jpg" alt="Page 2"/></figure>
            <p id="first">The ship sailed.</p>
            <figure><img src="../Images/landing.jpg" alt="Wake"/></figure>
            <p id="last">Dawn broke.</p></body></html>
            """
        let url = try await variation(["OEBPS/Text/ch1.xhtml": Data(page.utf8), "OEBPS/Text/nav.xhtml": Data(navigation.utf8)])
        let book = try await EPUBImporter().prepare(source: url, in: staging())
        XCTAssertNil(book.coverResource)
        XCTAssertEqual(book.artwork.prefix(6).map(\.listeningAt), [nil, 0, nil, nil, nil, 1])
        XCTAssertEqual(book.artwork.prefix(6).map(\.reachedAt), [nil, nil, nil, nil, nil, 1])
        XCTAssertEqual(book.passages.prefix(2).map(\.anchor.selector), ["#first", "#last"])
    }

    func testCoverLandmarkDoesNotDisplaceAnEarlierGuideJacketInTheSameDocument() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let guide = #"<guide><reference type="cover" href="Text/ch1.xhtml#jacket-art"/></guide>"#
        let package = String(decoding: try await base.read("OEBPS/content.opf"), as: UTF8.self)
            .replacingOccurrences(of: "</package>", with: guide + "</package>")
        let navigation = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="landmarks"><ol>
            <li><a epub:type="cover" href="ch1.xhtml#poster">Poster</a></li></ol></nav></body></html>
            """
        let page = """
            <html><body>
            <svg><image id="jacket-art" href="../Images/landing.jpg"/></svg>
            <figure><a id="poster"></a><img src="../Images/landing.jpg" alt="Poster"/></figure>
            <p>The ferry departed.</p></body></html>
            """
        let url = try await variation(["OEBPS/content.opf": Data(package.utf8), "OEBPS/Text/nav.xhtml": Data(navigation.utf8),
                                       "OEBPS/Text/ch1.xhtml": Data(page.utf8)])
        let book = try await EPUBImporter().prepare(source: url, in: staging())
        XCTAssertEqual(try XCTUnwrap(book.coverResource), book.artwork.first?.resourcePath)
    }

    func testDocumentTitleAloneCannotSuppressAnIllustrationWithinProse() async throws {
        let mixed = """
            <html><head><title>Title Page</title></head><body>
            <p>We arrived.</p><figure><img src="../Images/landing.jpg" alt="Landing"/></figure>
            <p>At dawn.</p></body></html>
            """
        let url = try await variation(["OEBPS/Text/ch1.xhtml": Data(mixed.utf8)])
        let book = try await EPUBImporter().prepare(source: url, in: staging())
        let image = try XCTUnwrap(book.artwork.first)
        XCTAssertEqual(image.reachedAt, 1)
        XCTAssertEqual(image.listeningAt, 1)
        XCTAssertEqual(book.storyStart ?? 0, 0)
    }

    func testOpeningDetectionRetainsProloguesAndNeverSkipsEveryPassage() async throws {
        let story = "<html><body><p>All rights reserved, she said. He held the copyright.</p></body></html>"
        let copyright = #"<html xmlns:epub="http://www.idpf.org/2007/ops"><body epub:type="copyright-page"><p>© 2020</p></body></html>"#
        for (first, second, expected) in [(story, copyright, nil), (copyright, copyright, nil), (copyright, story, 1)] as [(String, String, Int?)] {
            let url = try await variation(["OEBPS/Text/ch1.xhtml": Data(first.utf8), "OEBPS/Text/ch2.xhtml": Data(second.utf8)])
            let edition = try await EPUBImporter().prepare(source: url, in: staging())
            XCTAssertEqual(edition.storyStart, expected)
        }
    }

    func testCreditAndStoryCanShareOneSpineDocumentWithoutLosingThePrologue() async throws {
        let mixed = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body>
            <section epub:type="copyright-page"><p>Copyright © 2026.</p><p>All rights reserved.</p></section>
            <section epub:type="prologue"><p>The lantern went out.</p></section>
            </body></html>
            """
        let footer = "<html><body><p>The lantern went out.</p><footer>Copyright © 2026.</footer></body></html>"
        for (page, expected) in [(mixed, 2), (footer, 0)] {
            let url = try await variation(["OEBPS/Text/ch1.xhtml": Data(page.utf8)])
            let edition = try await EPUBImporter().prepare(source: url, in: staging())
            XCTAssertEqual(edition.storyStart ?? 0, expected)
            XCTAssertEqual(edition.passages[edition.storyStart ?? 0].anchor.quote, "The lantern went out.")
        }
    }

    func testUntaggedCopyrightOnlySkipsTheLeadingNotice() async throws {
        let notice = "<p>Copyright © 2026.</p><p>All rights reserved.</p>"
        let next = "<html><body><p>Chapter two begins.</p></body></html>"
        for (opening, expected) in [
            (notice + "<h2>Prologue</h2><p>The lantern went out.</p>", "Prologue"),
            (notice + "<p>The lantern went out.</p>", "The lantern went out."),
            (notice + "<p>All rights reserved, she said.</p>", "All rights reserved, she said."),
            (notice + "<p>The boat left without permission.</p>", "The boat left without permission."),
            ("<p>All rights reserved, she said.</p><p>Copyright © 2026.</p>", "All rights reserved, she said."),
            (notice, "Chapter two begins."),
        ] {
            let page = "<html><body>\(opening)</body></html>"
            let url = try await variation(["OEBPS/Text/ch1.xhtml": Data(page.utf8), "OEBPS/Text/ch2.xhtml": Data(next.utf8)])
            let book = try await EPUBImporter().prepare(source: url, in: staging())
            XCTAssertEqual(book.passages[book.storyStart ?? 0].anchor.quote, expected)
        }
    }

    func testWelcomeLinksAndMultiParagraphNoticeStopBeforeTheStory() async throws {
        let menu = """
            <html><head><title>Welcome</title></head><body>
            <p><a href="ch2.xhtml">Begin Reading</a></p>
            <p><a href="ch2.xhtml">Color plates</a></p>
            <p><a href="ch2.xhtml">Table of Contents</a></p>
            <p><a href="ch2.xhtml">River Newsletter</a></p>
            <p><a href="ch2.xhtml">Copyright Page</a></p>
            <p>River Press believes in the value of copyright. The purpose of copyright is to support creators.</p>
            <p>Copying this work without permission is prohibited. For licenses, contact the publisher.</p>
            """
        let next = "<html><body><p>The boat returned.</p></body></html>"
        for (tail, first) in [("", "The boat returned."), ("<p>The ferry left.</p>", "The ferry left.")] {
            let page = menu + tail + "</body></html>"
            let url = try await variation(["OEBPS/Text/ch1.xhtml": Data(page.utf8), "OEBPS/Text/ch2.xhtml": Data(next.utf8)])
            let book = try await EPUBImporter().prepare(source: url, in: staging())
            XCTAssertEqual(book.passages[book.storyStart ?? 0].anchor.quote, first)
        }
    }

    func testLastPlateWaitsForBookCompletionAndAdvertisingCannotReturnAsLegacyArt() async throws {
        let end = """
            <html><body><p>By the water.</p>
            <figure class="advertisement"><img src="../Images/landing.jpg" alt="Ad"/></figure>
            <p>The last trip.</p><figure><img src="../Images/landing.jpg" alt="Last plate"/></figure></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data("<html><body><p>First trip.</p></body></html>".utf8),
                                          "OEBPS/Text/ch2.xhtml": Data(end.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(edition.artwork.last?.listeningAt, edition.passages.count)
        XCTAssertNil(edition.artwork.last?.reachedAt)
        var queue = ListeningSequence(edition: edition)
        queue.update(position: edition.passages.count - 1, playing: true, now: .now) { _ in .seconds(1) }
        XCTAssertNil(queue.current)
        queue.update(position: edition.passages.count, playing: true, now: .now) { _ in .seconds(1) }
        XCTAssertEqual(queue.current?.label, "Last plate")
    }

    private func withMetadata(_ metadata: String, name: String = "LanternFerry") async throws -> Edition {
        let base = try await EPUBArchive(url: fixture(name))
        let original = try await base.read("OEBPS/content.opf")
        var opf = String(decoding: original, as: UTF8.self)
        let start = try XCTUnwrap(opf.range(of: "<dc:title>")?.lowerBound)
        let end = try XCTUnwrap(opf.range(of: "</metadata>")?.lowerBound)
        opf.replaceSubrange(start..<end, with: metadata)
        let url = try await variation(["OEBPS/content.opf": Data(opf.utf8)], demo: name)
        return try await EPUBImporter().prepare(source: url, in: staging())
    }

    func testPublisherSeriesVolumeCreditsAndSearchableFacts() async throws {
        let edition = try await withMetadata("""
        <dc:title id="t">The Lantern Ferry</dc:title><meta refines="#t" property="alternate-script">灯の渡し舟</meta>
        <dc:title id="s">At Dawn</dc:title><meta property="title-type" refines="#s">subtitle</meta>
        <dc:creator>Aki Mori</dc:creator><dc:language>en-GB</dc:language>
        <dc:creator id="i">Lin Lake</dc:creator><meta refines="#i" property="role">ill</meta>
        <dc:contributor id="tr">M. Rain</dc:contributor><meta refines="#tr" property="role">trl</meta>
        <dc:publisher>North Press</dc:publisher><dc:date>2021-05-06</dc:date>
        <dc:identifier>urn:isbn:978-0-306-40615-7</dc:identifier>
        <dc:description>&lt;p&gt;On a quiet &lt;i&gt;river&lt;/i&gt;.&lt;/p&gt;</dc:description>
        <dc:subject>Travel</dc:subject><dc:subject>travel</dc:subject><dc:subject>Fiction</dc:subject>
        <dc:rights>© North Press</dc:rights>
        <meta property="belongs-to-collection" id="box">A seasonal bundle</meta>
        <meta refines="#box" property="collection-type">set</meta>
        <meta property="belongs-to-collection" id="series">The Crossings</meta>
        <meta refines="#series" property="collection-type">series</meta>
        <meta refines="#series" property="group-position">02.50</meta>
        """)
        let info = try XCTUnwrap(edition.information)
        XCTAssertEqual(edition.author, "Aki Mori")
        XCTAssertEqual(info.series, "The Crossings")
        XCTAssertEqual(info.volume, "2.5")
        XCTAssertEqual(info.subtitle, "At Dawn")
        XCTAssertEqual(info.illustrators, "Lin Lake")
        XCTAssertEqual(info.translators, "M. Rain")
        XCTAssertEqual(info.published, "2021-05-06")
        XCTAssertEqual(info.publisher, "North Press")
        XCTAssertEqual(info.isbn, "9780306406157")
        XCTAssertEqual(info.subjects, ["Travel", "Fiction"])
        XCTAssertEqual(info.alternateTitles, ["灯の渡し舟"])
        XCTAssertEqual(info.summary, "On a quiet river.")
        XCTAssertEqual(info.rights, "© North Press")
    }

    func testCalibreSeriesAndCombinedCreatorCredits() async throws {
        let edition = try await withMetadata("""
        <dc:title>Ferry, Vol. 7</dc:title><dc:language>en</dc:language>
        <dc:creator>Aki Mori and Lin Lake</dc:creator><dc:creator>Lin Lake</dc:creator>
        <meta name="calibre:series" content="Crossings"/><meta name="calibre:series_index" content="7.0"/>
        <dc:identifier>urn:isbn:9780000000000</dc:identifier>
        """)
        XCTAssertEqual(edition.author, "Aki Mori and Lin Lake")
        XCTAssertEqual(edition.information?.series, "Crossings")
        XCTAssertEqual(edition.information?.volume, "7")
        XCTAssertEqual(edition.information?.isbn, "")
    }

    func testChapterLanguageAndPublisherSortNamesFillMissingCatalogFields() async throws {
        let edition = try await withMetadata("""
        <dc:title id="main">The Ferry</dc:title>
        <meta refines="#main" property="file-as">Ferry, The</meta>
        <dc:creator id="author">Aki Mori</dc:creator>
        <meta refines="#author" property="file-as">Mori, Aki</meta>
        <dc:type>Light novel</dc:type><dc:source>River Journal</dc:source>
        """, name: "LanternFerryJA")
        XCTAssertEqual(edition.title, "The Ferry")
        XCTAssertEqual(edition.author, "Aki Mori")
        XCTAssertEqual(edition.language, "ja")
        XCTAssertEqual(edition.narrationSource.language, "und")
        XCTAssertEqual(try AudiobookSelection(edition: edition, range: 0..<1).language, "ja")
        let book = ShelfBook(edition)
        for query in ["Ferry, The", "Mori, Aki", "Light novel", "River Journal"] {
            XCTAssertTrue(book.matches(ShelfQuery(query)), query)
        }
    }

    func testInfersNumberedTitlesWithoutInventingVolumesForYearsOrUnrelatedNumbers() async throws {
        let examples = [
            ("The Lantern Ferry, Vol. 01 (light novel)", "The Lantern Ferry", "1"),
            ("High Tide Volume 2.5: The Return", "High Tide", "2.5"),
            ("灯の渡し舟　第１２巻", "灯の渡し舟", "12"),
            ("灯の渡し舟（３）", "灯の渡し舟", "3"),
            ("灯の渡し舟４", "灯の渡し舟", "4"),
            ("白い風 第十二巻", "白い風", "12"),
            ("1984", "", ""), ("Tokyo 2026", "", ""), ("The 7 Seas", "", "")
        ]
        for (name, series, volume) in examples {
            let edition = try await withMetadata("<dc:title>\(name)</dc:title><dc:language>ja</dc:language>")
            XCTAssertEqual(edition.information?.series, series, name)
            XCTAssertEqual(edition.information?.volume, volume, name)
        }
    }

    func testFallsBackToTheOriginalFilenameIfNoTitleIsDeclared() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let original = try await base.read("OEBPS/content.opf")
        let opf = String(decoding: original, as: UTF8.self).replacingOccurrences(of: "<dc:title>The Lantern Ferry</dc:title>", with: "")
        let variant = try await variation(["OEBPS/content.opf": Data(opf.utf8)])
        let url = try staging().appendingPathComponent("Ferry_Tales_Vol._02.epub")
        try FileManager.default.copyItem(at: variant, to: url)
        let edition = try await EPUBImporter().prepare(source: url, in: staging())
        XCTAssertEqual(edition.title, "Ferry Tales Vol. 02")
        XCTAssertEqual(edition.information?.series, "Ferry Tales")
        XCTAssertEqual(edition.information?.volume, "2")
        var previous = edition
        previous.narrationIdentity = nil
        previous.information?.publisherTitle = nil
        for copy in [edition, previous] {
            let selection = try AudiobookSelection(edition: copy, range: 0..<1)
            XCTAssertEqual(selection.title, "Untitled")
            let quote = try await PremiumChapterQuote.estimate(edition: copy, position: 0, voice: "V", model: .flash)
            XCTAssertEqual(quote.bookTitle, "Untitled")
        }
    }

    func testFilenameCanSupplyMissingVolumeOnlyWhenItMatchesTheWork() async throws {
        for (file, series, number) in [
            ("The_Lantern_Ferry_v03.epub", "The Lantern Ferry", "3"),
            ("Another_Book_Vol._1.epub", "", ""), ("The Lantern Ferry (1).epub", "", "")
        ] {
            let source = try staging().appendingPathComponent(file)
            try FileManager.default.copyItem(at: fixture("LanternFerry"), to: source)
            let edition = try await EPUBImporter().prepare(source: source, in: staging())
            XCTAssertEqual(edition.title, "The Lantern Ferry")
            XCTAssertEqual(edition.information?.series, series, file)
            XCTAssertEqual(edition.information?.volume, number, file)
        }
    }

    func testLanguageCodesAndBookNumbersAreNormalizedWithoutLosingRegionOrSubtitles() async throws {
        let english = try await withMetadata("""
        <dc:title id="m">River Almanac</dc:title><meta refines="#m" property="title-type">main</meta>
        <dc:title id="s">Volume 8: Dawn</dc:title><meta refines="#s" property="title-type">subtitle</meta>
        <dc:language>eng-GB</dc:language>
        """)
        XCTAssertEqual(english.language, "en-GB")
        XCTAssertEqual(english.information?.series, "River Almanac")
        XCTAssertEqual(english.information?.volume, "8")
        XCTAssertEqual(english.information?.subtitle, "Volume 8: Dawn")
        let japanese = try await withMetadata("<dc:title>月 第八巻</dc:title><dc:language>jpn</dc:language>")
        XCTAssertEqual(japanese.language, "ja")
        XCTAssertEqual(japanese.information?.volume, "8")
    }

    func testShelfUsesMainTitleAndDoesNotRepeatAnAuthorOrCreditAnIllustratorAsAuthor() async throws {
        let archive = try await EPUBArchive(url: fixture("LanternFerry"))
        let opf = try await archive.read("OEBPS/content.opf")
        let metadata = """
            <dc:title id="subtitle">Crossings</dc:title><meta refines="#subtitle" property="title-type">subtitle</meta>
            <dc:title id="main">The Lantern   Ferry, Vol. 1</dc:title><meta property="title-type" refines="#main">main</meta>
            <dc:creator id="writer">Aki Mori</dc:creator><meta property="role" refines="#writer">aut</meta>
            <dc:creator>Aki Mori</dc:creator>
            <dc:creator id="artist">River Lee</dc:creator><meta refines="#artist" property="role">ill</meta>
            """
        let edited = String(decoding: opf, as: UTF8.self).replacingOccurrences(
            of: "<dc:title>The Lantern Ferry</dc:title><dc:creator>Aki Mori</dc:creator>", with: metadata)
        let url = try await variation(["OEBPS/content.opf": Data(edited.utf8)])
        let edition = try await EPUBImporter().prepare(source: url, in: staging())
        XCTAssertEqual(edition.title, "The Lantern Ferry, Vol. 1")
        XCTAssertEqual(edition.author, "Aki Mori")
        let selection = try AudiobookSelection(edition: edition, range: 0..<1)
        XCTAssertEqual(selection.title, edition.title)
        // v1 work hash for "Crossings" and all three original creator nodes, in order.
        XCTAssertEqual(selection.work, "cd3000a93a716a526085e241a212df21c388a4cd1bac162effdb39e5ab4b70f3")
    }

    func testNormalizedLanguageKeepsEarlierAttemptsAndDownloadsAcrossRelaunch() async throws {
        let imported = try await withMetadata("<dc:title>River</dc:title><dc:language>jpn</dc:language>", name: "LanternFerryJA")
        let edition = try JSONDecoder().decode(Edition.self, from: JSONEncoder().encode(imported))
        XCTAssertEqual(edition.language, "ja")
        XCTAssertEqual(try AudiobookSelection(edition: edition, range: 0..<1).language, "ja")

        var old = edition
        old.narrationIdentity = nil
        old.language = "jpn"
        let legacy = try await PremiumChapterQuote.estimate(edition: old, position: 0, voice: "V", model: .flash)
        let history = PremiumAttemptHistory(attempts: Set(legacy.requestIDs))
        let pending = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V",
                                                             model: .flash, history: history)
        XCTAssertTrue(pending.hasRecordedAttempt)
        XCTAssertEqual(pending.requestIDs, legacy.requestIDs)
        let saved = Dictionary(uniqueKeysWithValues: legacy.requestIDs.map { ($0, 512) })
        let cached = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash,
                                                            history: history, cachedBytesByRequest: saved)
        XCTAssertTrue(cached.missingIndices.isEmpty)
        XCTAssertEqual(cached.microdollars, 0)
        XCTAssertFalse(cached.hasRecordedAttempt)
    }

    /// Make a book from the bundled edition and small publisher-level changes.
    private func variation(_ replacements: [String: Data], demo: String = "LanternFerry") async throws -> URL {
        let source = try await EPUBArchive(url: fixture(demo))
        let url = try staging().appendingPathComponent("variant.epub")
        let output = try await Archive(url: url, accessMode: .create)
        let paths = Set(source.entries.keys).union(replacements.keys).subtracting(["mimetype"])
        for path in ["mimetype"] + paths.sorted() {
            let data: Data
            if let replacement = replacements[path] { data = replacement }
            else { data = try await source.read(path) }
            try await output.writeEPUBMember(path, data, compress: path != "mimetype")
        }
        return url
    }

    func testSplitPublisherSpineOffersOnlyStoryJumpsAndShowsArtWhenReached() async throws {
        let pages = [
            ("Welcome", "<p>Begin Reading</p><p>Table of Contents</p><p>Copyright Page</p>"),
            ("Prologue: Low tide", "<p>Before the crossing.</p>"),
            ("Chapter 1: Departure", "<p>At the pier.</p>"),
            ("4", "<p>By the lanterns.</p>"),
            ("5", "<p>Under the bridge.</p>"),
            ("8", "<p>In the harbor.</p>"),
            ("Chapter 2: Shore", "<h1>Chapter 2: Shore</h1>"),
            ("Harbor Clock", #"<p>Past the bridge.</p><figure><img src="../Images/landing.jpg" alt="Jetty"/></figure><p>The jetty appeared.</p>"#),
            ("Harbor Clock", "<p>They arrived.</p>"),
            ("Harbor Clock", "<p>The journey ended.</p>"),
            ("Chapter 3: Home", "<h1>Chapter 3: Home</h1>"),
            ("Section 12", #"<figure><img src="../Images/landing.jpg" alt="Doorway"/></figure>"#),
            ("Harbor Clock", "<p>At the doorway.</p>")
        ]
        var files: [String: Data] = [:]
        var manifest = "", spine = "", links = ""
        for (index, page) in pages.enumerated() {
            let id = "page\(index)"
            manifest += #"<item id="\#(id)" href="Text/\#(id).xhtml" media-type="application/xhtml+xml"/>"#
            spine += #"<itemref idref="\#(id)"/>"#
            links += #"<li><a href="\#(id).xhtml">\#(page.0)</a></li>"#
            files["OEBPS/Text/\(id).xhtml"] = Data("<html><head><title>\(page.0)</title></head><body>\(page.1)</body></html>".utf8)
        }
        files["OEBPS/content.opf"] = Data("""
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">urn:clock</dc:identifier>
            <dc:title>Harbor Clock, Volume 1</dc:title><dc:language>en</dc:language></metadata>
            <manifest>\(manifest)<item id="nav" href="Text/nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="plate" href="Images/landing.jpg" media-type="image/jpeg"/></manifest><spine>\(spine)</spine></package>
            """.utf8)
        files["OEBPS/Text/nav.xhtml"] = Data("""
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol>\(links)</ol></nav></body></html>
            """.utf8)
        let url = try await variation(files)
        let book = try await EPUBImporter().prepare(source: url, in: staging())
        let stops = book.listeningChapters
        XCTAssertEqual(book.chapters.count, pages.count)
        XCTAssertEqual(stops.map(\.title), ["Prologue", "Chapter 1: Departure", "Chapter 2: Shore", "Chapter 3: Home"])
        XCTAssertEqual(stops.map { book.passages[$0.start].anchor.quote },
                       ["Before the crossing.", "At the pier.", "Past the bridge.", "At the doorway."])
        let shore = try XCTUnwrap(stops.dropFirst(2).first)
        let departure = try XCTUnwrap(stops.dropFirst().first)
        XCTAssertTrue(try XCTUnwrap(book.contentsStarts).contains(departure.start + 1))
        for passage in departure.start..<shore.start {
            XCTAssertEqual(book.audiobookRange(containing: passage), departure.start..<shore.start)
        }
        XCTAssertEqual(book.passages[shore.start].anchor.href, book.chapters[7].href)
        XCTAssertNil(book.spokenStart(for: book.chapters[6]))
        var sequence = ListeningSequence(edition: book)
        sequence.update(position: shore.start, playing: false, now: .now) { _ in .seconds(8) }
        XCTAssertNil(sequence.current)
        sequence.update(position: shore.start + 1, playing: true, now: .now) { _ in .seconds(8) }
        XCTAssertEqual(sequence.current?.label, "Jetty")
        let home = try XCTUnwrap(stops.dropFirst(3).first)
        XCTAssertNil(book.spokenStart(for: book.chapters[11]))
        XCTAssertEqual(book.passages[home.start].anchor.href, book.chapters[12].href)
        sequence.update(position: home.start, playing: false, now: .now) { _ in .seconds(8) }
        XCTAssertEqual(sequence.current?.label, "Doorway")
        XCTAssertEqual(stops.current(at: book.passages.count - 1), home)
    }

    func testChapterTitlesUsePublisherNavigationLabels() async throws {
        let nav = """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:ops="http://www.idpf.org/2007/ops">
        <head><title>Contents</title></head><body>
        <nav ops:type="landmarks"><ol><li><a href="ch1.xhtml">Start</a></li></ol></nav>
        <nav ops:type="toc"><ol>
          <li><a href="ch1.xhtml">Across   <em>the gallery</em></a></li>
          <li><a href="ch2.xhtml"><img src="../Images/landing.jpg" alt="Homeward"/></a></li>
        </ol></nav></body></html>
        """
        let source = try await variation(["OEBPS/Text/nav.xhtml": Data(nav.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(edition.chapters.map(\.title), ["Across the gallery", "Homeward"])
        let original = try await EPUBImporter().prepare(source: fixture("LanternFerry"), in: staging())
        XCTAssertEqual(edition.passages.map(\.spokenText), original.passages.map(\.spokenText))
        XCTAssertEqual(edition.artwork.map(\.narrative), original.artwork.map(\.narrative))
        XCTAssertEqual(edition.artwork.map(\.reachedAt), original.artwork.map(\.reachedAt))
    }

    func testJapaneseReadingAndVerticalRendition() async throws {
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: fixture("LanternFerryJA"), in: directory)
        XCTAssertEqual(edition.language, "ja")
        XCTAssertEqual(edition.passages.first?.spokenText, "ちょうちんの下に、折り畳んだ切符があった。")
        XCTAssertEqual(edition.passages.first?.anchor.quote, "提灯の下に、折り畳んだ切符があった。")
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let chapter = try await archive.read(edition.chapters[0].href)
        let xml = try parseEPUBXML(chapter)
        XCTAssertEqual(xml.descendants("ruby").count, 1)
        XCTAssertTrue(xml.descendants("style").first?.text.contains("writing-mode: vertical-rl") == true)
        let opf = try await parseEPUBXML(archive.read("publication.opf"))
        XCTAssertEqual(opf.descendants("spine").first?.attributes["page-progression-direction"], "rtl")
    }

    func testStylesheetStatementsPreserveFollowingTopLevelRules() async throws {
        let css = """
            @charset "UTF-8";
            @import url("publisher;styles.css");
            @import url(publisher.css?q=[);
            html { writing-mode: vertical-rl; }
            p { background-image: u\\72\nl(static/*/publisher.png?q=[); text-indent: 1em; }
            div { background-image: url(static/*/publisher.png); margin: 1em; }
            @media print { .first { margin: 2em; } .second { margin: 3em; } }
            /* a comment containing } and ; */ h1 { text-align: center; }
            """
        let source = try await variation(["OEBPS/Styles/book.css": Data(css.utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let xml = try await parseEPUBXML(archive.read(edition.chapters[0].href))
        let style = try XCTUnwrap(xml.descendants("style").first).text
        XCTAssertTrue(style.contains("html { writing-mode: vertical-rl }"))
        XCTAssertTrue(style.contains("p { text-indent: 1em }"))
        XCTAssertTrue(style.contains("div { margin: 1em }"))
        XCTAssertTrue(style.contains("h1 { text-align: center }"))
        for discarded in ["@charset", "publisher", "@media", ".first", ".second"] {
            XCTAssertFalse(style.contains(discarded), discarded)
        }
    }

    func testGroupedRubyPairsEachBaseWithItsReading() async throws {
        let chapter = """
            <html lang="ja"><body>
            <p id="city">🚉<ruby><rb>東</rb><rb>京</rb><rt>とう</rt><rt>きょう</rt></ruby>へ行く。</p>
            <p id="missing"><ruby><rb>東</rb><rb>京</rb><rt>とう</rt></ruby>へ。</p>
            <p id="segments"><ruby><rb>東</rb><rt>ひがし</rt><rb>山</rb><rt>やま</rt></ruby>へ。</p>
            <p id="empty"><ruby><rb>東</rb><rb>京</rb><rt></rt><rt>きょう</rt><rt>extra</rt></ruby>へ。</p>
            </body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        let passages = edition.passages.filter { $0.anchor.spineIndex == 0 }
        XCTAssertEqual(passages.map(\.spokenText), ["🚉とうきょうへ行く。", "とう京へ。", "ひがしやまへ。", "東きょうへ。"])
        let quotes = ["🚉東京へ行く。", "東京へ。", "東山へ。", "東京へ。"]
        XCTAssertEqual(passages.map(\.anchor.quote), quotes)
        XCTAssertEqual(passages.map(\.anchor.length), quotes.map { $0.utf16.count })
    }

    func testSanitizedLinksStylesImagesAndNestedSourceText() async throws {
        let body = """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter</title>
            <style>p { font-style: italic; background-image: url('https://example.org/sky.png') }</style></head>
            <body><section><figure><img alt="Opening plate" src="../Images/landing.jpg"/></figure>
            <p id="words">  🚣🏽‍♀️ A <em>quiet</em> bell.   🚣🏽‍♀️ A <em>quiet</em> bell.</p>
            <p><a href="ch2.xhtml#dock">Return</a> <a href="https://example.org/">elsewhere</a>.</p>
            <figure><img alt="Local plate" src="../Images/landing.jpg"/></figure>
            <img alt="The sky" src="https://example.org/sky.png"/>
            <script type="text/plain">unused publisher annotation</script>
            <p><ruby>港<rp>(</rp><rt>みなと</rt><rp>)</rp></ruby>へ。</p></section></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(body.utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let xhtml = try await archive.read(edition.chapters[0].href)
        let root = try parseEPUBXML(xhtml)
        XCTAssertTrue(root.descendants("script").isEmpty)
        XCTAssertFalse(String(decoding: xhtml, as: UTF8.self).contains("example.org"))
        XCTAssertTrue(root.descendants("style")[0].text.contains("font-style: italic"))
        XCTAssertEqual(root.descendants("a").compactMap { $0.attributes["href"] }, ["ch-2.xhtml#dock"])
        XCTAssertEqual(root.descendants("img").count, 2)
        XCTAssertNil(edition.artwork[0].reachedAt)
        XCTAssertFalse(edition.artwork[0].narrative)
        let block = try XCTUnwrap(root.descendants("p").first { $0.attributes["id"] == "words" })
        let anchors = edition.passages.filter { $0.anchor.selector == "#words" }.map(\.anchor)
        XCTAssertEqual(anchors.count, 2)
        XCTAssertNotEqual(anchors.first?.offset, anchors.last?.offset)
        for anchor in anchors {
            XCTAssertEqual((block.text as NSString).substring(with: NSRange(location: anchor.offset, length: anchor.length)), anchor.quote)
            XCTAssertEqual(anchor.quote, "🚣🏽‍♀️ A quiet bell.")
        }
        XCTAssertTrue(edition.passages.contains { $0.spokenText == "みなとへ。" && $0.anchor.quote == "港へ。" })
    }

    func testRejectsMalformedFixedLayoutAndEncryptedContent() async throws {
        let book = try await EPUBArchive(url: fixture("LanternFerry"))
        let package = try await book.read("OEBPS/content.opf")
        let fixed = String(decoding: package, as: UTF8.self).replacingOccurrences(of: "</metadata>",
                        with: "<meta property=\"rendition:layout\">pre-paginated</meta></metadata>")
        let encryption = """
            <encryption><EncryptedData><EncryptionMethod Algorithm="urn:encrypted"/>
            <CipherData><CipherReference URI="OEBPS/Text/ch1.xhtml"/></CipherData></EncryptedData></encryption>
            """
        for (path, contents, expected) in [
            ("OEBPS/content.opf", fixed, EPUBImportError.unsupported),
            ("META-INF/encryption.xml", encryption, .encrypted),
            ("OEBPS/Text/ch1.xhtml", "<html><p>Incomplete", .malformed)
        ] {
            let source = try await variation([path: Data(contents.utf8)])
            let directory = try staging()
            do {
                _ = try await EPUBImporter().prepare(source: source, in: directory)
                XCTFail("Accepted \(path)")
            } catch let error as EPUBImportError { XCTAssertEqual(error, expected) }
            XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: EditionFiles(directory: directory).original))
        }
    }

    func testFontObfuscationLeavesProseReadable() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let opf = try await String(decoding: base.read("OEBPS/content.opf"), as: UTF8.self)
            .replacingOccurrences(of: "</manifest>", with: "<item id=\"font\" href=\"Fonts/book.otf\" media-type=\"font/otf\"/></manifest>")
        let encryption = """
            <encryption><EncryptedData><EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <CipherData><CipherReference URI="OEBPS/Fonts/book.otf"/></CipherData></EncryptedData></encryption>
            """
        let source = try await variation(["OEBPS/content.opf": Data(opf.utf8), "META-INF/encryption.xml": Data(encryption.utf8),
                                          "OEBPS/Fonts/book.otf": Data("unavailable obfuscated typeface".utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        XCTAssertEqual(edition.passages.first?.anchor.quote, "A folded ticket lay beneath the lantern.")
        let output = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        XCTAssertFalse(output.entries.keys.contains { $0.hasSuffix(".otf") || $0.hasSuffix("encryption.xml") })
    }
}

extension EPUBImportTests {
    @MainActor
    func testWebKitResolvesSelectedSourceAfterReflow() async throws {
        for name in ["LanternFerry", "LanternFerryJA"] {
            let dir = try staging()
            let edition = try await EPUBImporter().prepare(source: fixture(name), in: dir)
            let book = try await EPUBArchive(url: EditionFiles(directory: dir).rendition)
            let chapter = try await book.read(edition.chapters[0].href)
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
            let navigation = EPUBTestNavigation()
            web.navigationDelegate = navigation
            web.loadHTMLString(String(decoding: chapter, as: UTF8.self), baseURL: nil)
            await fulfillment(of: [navigation.ready], timeout: 10)
            let anchor = try XCTUnwrap(edition.passages.first?.anchor)
            let beforeLayout = try await web.evaluateJavaScript(SavedPassage.script(for: anchor))
            XCTAssertTrue(beforeLayout is NSNull)
            _ = try await web.callAsyncJavaScript("""
                window.readium = {link: {href}};
                const style = document.createElement("style");
                style.textContent = css;
                document.head.appendChild(style);
                return true;
                """, arguments: ["href": edition.chapters[0].href, "css": SavedPassage.stylesheet],
                in: nil, contentWorld: .page)
            for width in [320, 610] {
                web.frame.size.width = CGFloat(width)
                for passage in edition.passages where passage.anchor.spineIndex == 0 {
                    let anchor = passage.anchor
                    let restored = try await web.evaluateJavaScript(SavedPassage.script(for: anchor))
                    XCTAssertEqual(restored as? Bool, true)
                    let selected = try await web.evaluateJavaScript("""
                        Array.from(CSS.highlights.get("katari-current"), r => r.toString()).join("")
                        """)
                    XCTAssertEqual(selected as? String, anchor.quote)
                }
            }
            var stale = try XCTUnwrap(edition.passages.first?.anchor)
            stale.offset += 1
            let misplaced = try await web.evaluateJavaScript(SavedPassage.script(for: stale))
            XCTAssertEqual(misplaced as? Bool, false)
            stale = edition.passages[0].anchor
            stale.href = "another-chapter.xhtml"
            let wrongDocument = try await web.evaluateJavaScript(SavedPassage.script(for: stale))
            XCTAssertEqual(wrongDocument as? Bool, false)
        }
    }

    func testPublisherContentsKeepNestedAndImageOnlyTargetsInTheLocalRendition() async throws {
        let nav = """
            <html xmlns:ops="http://www.idpf.org/2007/ops"><body><nav ops:type="toc"><ol>
            <li><a href="ch1.xhtml">Beginning</a><ol><li><span>Part two</span><ol>
            <li><a href="ch1.xhtml#%E6%B8%AF">At the port</a></li><li><a href="ch2.xhtml#plate"><img src="../Images/landing.jpg" alt="Map"/></a></li>
            <li><a href="ch1.xhtml#missing">Missing</a></li><li><a href="ch1.xhtml#duplicate">Ambiguous</a></li>
            <li><a href="ch1.xhtml#%E6%A1">Bad fragment</a></li><li><a href="ch1.xhtml#%C3%A9">Wrong spelling</a></li>
            <li><a href="ch1.xhtml#e%CC%81">Exact spelling</a></li>
            <li><a href="ch1.xhtml#removed">Hidden</a></li><li><a href="https://example.org/">External</a></li>
            </ol></li></ol></li></ol></nav></body></html>
            """
        let text = """
            <html><body><p>First sentence.</p><p id="港">Last sentence.</p><p id="duplicate">One.</p>
            <p id="duplicate">Two.</p><p id="e\u{301}">Accent.</p><p id="removed" hidden="hidden">Hidden.</p></body></html>
            """
        let figure = #"<html><body><figure id="plate"><img src="../Images/landing.jpg" alt="Landing"/></figure></body></html>"#
        let source = try await variation(["OEBPS/Text/nav.xhtml": Data(nav.utf8), "OEBPS/Text/ch1.xhtml": Data(text.utf8),
                                          "OEBPS/Text/ch2.xhtml": Data(figure.utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let publication = try await EPUBImporter.openRendition(EditionFiles(directory: directory).rendition, chapters: edition.chapters)
        let root = publication.manifest.tableOfContents
        XCTAssertEqual(root.map(\.title), ["Beginning"])
        let group = try XCTUnwrap(root.first?.children.first)
        XCTAssertEqual(group.title, "Part two")
        XCTAssertEqual(group.href, "#")
        XCTAssertEqual(group.children.map(\.title), ["At the port", "Map", "Exact spelling"])
        XCTAssertEqual(group.children.first.flatMap { URLComponents(string: $0.href)?.fragment }, "港")
        XCTAssertEqual(group.children.first { $0.title == "Map" }?.href, edition.chapters[1].href + "#plate")
        XCTAssertNil(edition.spokenStart(for: edition.chapters[1]))
    }

    func testContentsWithNoUsableEntriesFallsBackToSpine() async throws {
        let nav = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol>
            <li><a href="ch1.xhtml#missing">Missing</a></li></ol></nav></body></html>
            """
        let directory = try staging()
        let source = try await variation(["OEBPS/Text/nav.xhtml": Data(nav.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let publication = try await EPUBImporter.openRendition(EditionFiles(directory: directory).rendition, chapters: edition.chapters)
        XCTAssertEqual(publication.manifest.tableOfContents.map(\.href), edition.chapters.map(\.href))
    }

    func testMissingSupplementaryNCXStillOpensWithSpineContents() async throws {
        let bundled = try await EPUBArchive(url: fixture("LanternFerry"))
        let opf = try await String(decoding: bundled.read("OEBPS/content.opf"), as: UTF8.self)
            .replacingOccurrences(of: "<manifest>", with: """
                <manifest><item id="old-nav" href="missing.ncx" media-type="application/x-dtbncx+xml"/>
                """)
        let landmarks = #"<html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="landmarks"/></body></html>"#
        let source = try await variation(["OEBPS/content.opf": Data(opf.utf8), "OEBPS/Text/nav.xhtml": Data(landmarks.utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let publication = try await EPUBImporter.openRendition(EditionFiles(directory: directory).rendition, chapters: edition.chapters)
        XCTAssertEqual(publication.manifest.tableOfContents.map(\.href), edition.chapters.map(\.href))
    }

    func testEPUB2NCXOrderAndRelativePaths() async throws {
        let opf = """
            <package version="2.0" xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>River Notes</dc:title><dc:language>en</dc:language></metadata><manifest>
            <item id="one" media-type="application/xhtml+xml" href="Text/At%20the%20dock.xhtml"/>
            <item id="two" media-type="application/xhtml+xml" href="Text/ch2.xhtml"/>
            <item id="nav" media-type="application/x-dtbncx+xml" href="Text/toc.ncx"/>
            </manifest><spine toc="nav"><itemref idref="two"/><itemref idref="one"/></spine></package>
            """
        let ncx = """
            <ncx><navMap><navPoint><navLabel><text>Return</text></navLabel><content src="ch2.xhtml"/></navPoint>
            <navPoint><navLabel><text>Departure</text></navLabel><content src="At%20the%20dock.xhtml"/>
              <navPoint><navLabel><text>Ticket</text></navLabel><content src="At%20the%20dock.xhtml#ticket"/></navPoint></navPoint></navMap></ncx>
            """
        let chapter = Data("""
            <!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
            <p id="ticket" title="Ticket &amp; fare &mdash; paid">A ticket&mdash;and a bell&hellip;</p>
            <p id="literal"><![CDATA[Keep &mdash; literal.]]></p></body></html>
            """.utf8)
        let source = try await variation(["OEBPS/content.opf": Data(opf.utf8), "OEBPS/Text/toc.ncx": Data(ncx.utf8),
                                          "OEBPS/Text/At the dock.xhtml": chapter])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let rendered = try await parseEPUBXML(archive.read(edition.chapters[1].href))
        XCTAssertEqual(rendered.descendants("p").first?.attributes["title"], "Ticket & fare — paid")
        XCTAssertEqual(edition.chapters.map(\.title), ["Return", "Departure"])
        let publication = try await EPUBImporter.openRendition(EditionFiles(directory: directory).rendition, chapters: edition.chapters)
        let contents = publication.manifest.tableOfContents
        XCTAssertEqual(contents.map(\.title), ["Return", "Departure"])
        XCTAssertEqual(contents.last?.children.first?.href, edition.chapters[1].href + "#ticket")
        let ticket = try XCTUnwrap(edition.passages.first { $0.anchor.selector == "#ticket" })
        XCTAssertEqual(ticket.anchor.href, edition.chapters[1].href)
        XCTAssertEqual(ticket.anchor.spineIndex, 1)
        XCTAssertEqual(ticket.anchor.quote, "A ticket—and a bell…")
        XCTAssertTrue(edition.passages.contains { $0.anchor.quote == "Keep &mdash; literal." })

        // Some older packages point the toc attribute at a chapter despite listing a usable NCX.
        let mistyped = opf.replacingOccurrences(of: #"toc="nav""#, with: #"toc="one""#)
        let other = try await variation(["OEBPS/content.opf": Data(mistyped.utf8), "OEBPS/Text/toc.ncx": Data(ncx.utf8),
                                         "OEBPS/Text/At the dock.xhtml": chapter])
        let secondDirectory = try staging()
        let recovered = try await EPUBImporter().prepare(source: other, in: secondDirectory)
        let reopened = try await EPUBImporter.openRendition(EditionFiles(directory: secondDirectory).rendition, chapters: recovered.chapters)
        XCTAssertEqual(reopened.manifest.tableOfContents, contents)
    }

    func testMarkupDepthLimitAndUnplacedFinalFigure() async throws {
        let markup = "<html><body>" + String(repeating: "<div>", count: 80) + "text" + String(repeating: "</div>", count: 80) + "</body></html>"
        let oversized = try await variation(["OEBPS/Text/ch1.xhtml": Data(markup.utf8)])
        do {
            _ = try await EPUBImporter().prepare(source: oversized, in: staging())
            XCTFail("Accepted nesting beyond the parser limit")
        } catch let error as EPUBImportError { XCTAssertEqual(error, .oversized) }

        let end = "<html><body><p>Last sentence.</p><figure><img alt=\"Final plate\" src=\"../Images/landing.jpg\"/></figure></body></html>"
        let source = try await variation(["OEBPS/Text/ch2.xhtml": Data(end.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(edition.artwork.last?.alt, "Final plate")
        XCTAssertNil(edition.artwork.last?.reachedAt)
    }
}

@MainActor private final class EPUBTestNavigation: NSObject, WKNavigationDelegate {
    let ready = XCTestExpectation(description: "Rendered EPUB chapter")
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready.fulfill() }
}

extension EPUBImportTests {
    func testInlineIllustrationDoesNotSplitSentenceOrRevealEarly() async throws {
        let chapter = """
            <html><body><p>Mira waited.</p><p id="crossing">The <img class="illustration"
            src="../Images/landing.jpg" alt="Ferry"/>ferry crossed. The bell rang.</p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(edition.passages.prefix(3).map(\.spokenText), ["Mira waited.", "The ferry crossed.", "The bell rang."])
        XCTAssertEqual(edition.artwork.first?.reachedAt, 2)
    }
}

extension EPUBImportTests {
    func testAuxiliaryEndnotesKeepLinksWithoutEnteringNarration() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let original = try await base.read("OEBPS/content.opf")
        let opf = String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: "</manifest>", with: """
                <item id="notes" href="Text/notes.xhtml" media-type="application/xhtml+xml"/></manifest>
                """)
            .replacingOccurrences(of: "</spine>", with: "<itemref idref=\"notes\" linear=\"no\"/></spine>")
        let chapter = "<html><body><p id=\"source\">Some prose. <a href=\"notes.xhtml#n\">Note</a></p></body></html>"
        let notes = "<html><body><aside id=\"n\">Only in the endnotes. <a href=\"ch1.xhtml#source\">Back</a></aside></body></html>"
        let source = try await variation([
            "OEBPS/content.opf": Data(opf.utf8), "OEBPS/Text/ch1.xhtml": Data(chapter.utf8),
            "OEBPS/Text/notes.xhtml": Data(notes.utf8)
        ])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        XCTAssertEqual(edition.chapters.count, 2)
        XCTAssertFalse(edition.passages.contains { $0.spokenText.contains("Only in the endnotes") })
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let first = try await parseEPUBXML(archive.read(edition.chapters[0].href))
        let link = try XCTUnwrap(first.descendants("a").first?.attributes["href"])
        XCTAssertTrue(link.hasSuffix("#n"))
        let path = try XCTUnwrap(resolveEPUBPath(link, from: edition.chapters[0].href))
        let endnotes = try await parseEPUBXML(archive.read(path))
        XCTAssertEqual(endnotes.descendants("aside").first?.attributes["id"], "n")
        XCTAssertEqual(endnotes.descendants("a").first?.attributes["href"], "ch-1.xhtml#source")
    }

    func testFirstParagraphArtBecomesEligibleAtTheFollowingSentence() async throws {
        let html = """
            <html><body><p>Mira waited. <img class="illustration" src="../Images/landing.jpg"
            alt="Ferry"/>The bell rang.</p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(html.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(edition.passages.prefix(2).map(\.spokenText), ["Mira waited.", "The bell rang."])
        XCTAssertEqual(edition.artwork.first?.reachedAt, 1)
    }
}

extension EPUBImportTests {
    func testEnglishBodyInJapanesePublicationUsesEnglishSentenceBoundaries() async throws {
        let base = try await EPUBArchive(url: fixture("LanternFerry"))
        let original = try await base.read("OEBPS/content.opf")
        let opf = String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: "<dc:language>en</dc:language>", with: "<dc:language>ja</dc:language>")
        let chapter = "<html lang=\"ja\"><body lang=\"en\"><p>Dr. Mori arrived. Then he left.</p></body></html>"
        let source = try await variation([
            "OEBPS/content.opf": Data(opf.utf8), "OEBPS/Text/ch1.xhtml": Data(chapter.utf8)
        ])
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        XCTAssertEqual(edition.language, "ja")
        XCTAssertEqual(edition.passages.filter { $0.anchor.spineIndex == 0 }.map(\.spokenText),
                       ["Dr. Mori arrived.", "Then he left."])
    }

    func testPlateOnlyChapterHasVisualCursorAndNoSpokenStart() async throws {
        let plate = "<html><body><figure><img alt=\"Ferry\" src=\"../Images/landing.jpg\"/></figure></body></html>"
        for index in 0...1 {
            let source = try await variation(["OEBPS/Text/ch\(index + 1).xhtml": Data(plate.utf8)])
            let directory = try staging()
            let edition = try await EPUBImporter().prepare(source: source, in: directory)
            let visual = edition.chapters[index]
            XCTAssertTrue(edition.passages.indices.contains(visual.firstPassage))
            XCTAssertNil(edition.spokenStart(for: visual))
            let spoken = edition.chapters[1 - index]
            XCTAssertEqual(edition.spokenStart(for: spoken), 0)
            #if os(iOS)
            let publication = try await EPUBImporter.openRendition(EditionFiles(directory: directory).rendition,
                                                                  chapters: edition.chapters)
            let start = await ReaderBook.startingChapter(in: publication, edition: edition, position: 0)
            XCTAssertEqual(start?.href.string, spoken.href)
            #endif
        }
    }
}

extension EPUBImportTests {
    @MainActor
    private func readerPane(in controller: UIViewController) -> UIView? {
        if let pane = controller as? ReaderPageController { return pane.viewIfLoaded }
        for child in controller.children {
            if let pane = readerPane(in: child) { return pane }
        }
        return nil
    }

    @MainActor
    func testReaderThemeChangesRenderedColorsWithSystemAndKeepsTextSize() async throws {
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let html = """
            <html><body><p style="font-family: monospace">The ferry is ready. <a style="text-decoration: none" href="ch2.xhtml">Continue</a>.</p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(html.utf8)])
        let edition = try await store.importBook(source).edition
        let defaults = UserDefaults.standard
        let savedTheme = defaults.object(forKey: "reading.theme")
        let savedSize = defaults.object(forKey: "reading.scale")
        let savedFont = defaults.object(forKey: "reading.publisherFont")
        defaults.set(false, forKey: "reading.publisherFont")
        let savedMargin = defaults.object(forKey: "reading.margin")
        defaults.set(32, forKey: "reading.margin")
        defaults.set("system", forKey: "reading.theme")
        defaults.set(1.3, forKey: "reading.scale")
        defer {
            defaults.set(savedTheme, forKey: "reading.theme")
            defaults.set(savedSize, forKey: "reading.scale")
            defaults.set(savedMargin, forKey: "reading.margin")
            defaults.set(savedFont, forKey: "reading.publisherFont")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.traitOverrides.preferredContentSizeCategory = .large
        let host = UIHostingController(rootView: EPUBReader(edition: edition, store: store, openingPosition: 0, mode: .constant(.illustrated)))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        func expectPage(_ surface: String, _ ink: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let expected = [surface, ink, "underline", "130%", "32px", "32px", "serif"]
            var rendered: [String]?
            let deadline = ContinuousClock.now + .seconds(12)
            repeat {
                if let pane = readerPane(in: host), let page = VisiblePassage.settledPage(in: pane) {
                    rendered = try? await page.evaluateJavaScript("""
                        [getComputedStyle(document.documentElement).backgroundColor,
                         getComputedStyle(document.querySelector("p")).color,
                         getComputedStyle(document.querySelector("a[href]")).textDecorationLine,
                         parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--USER__fontSize")) + "%",
                         getComputedStyle(document.body).paddingLeft, getComputedStyle(document.body).paddingRight,
                         getComputedStyle(document.querySelector("p")).fontFamily]
                        """) as? [String]
                    if rendered == expected { return }
                }
                try await Task.sleep(for: .milliseconds(60))
            } while ContinuousClock.now < deadline
            XCTAssertEqual(rendered, expected, file: file, line: line)
        }
        try await expectPage("rgb(246, 241, 232)", "rgb(37, 36, 43)")
        window.overrideUserInterfaceStyle = .dark
        try await expectPage("rgb(23, 27, 37)", "rgb(242, 236, 226)")
        defaults.set("paper", forKey: "reading.theme")
        try await expectPage("rgb(246, 241, 232)", "rgb(37, 36, 43)")
        defaults.set("sepia", forKey: "reading.theme")
        try await expectPage("rgb(241, 227, 203)", "rgb(53, 41, 35)")
        window.overrideUserInterfaceStyle = .light
        defaults.set("ink", forKey: "reading.theme")
        try await expectPage("rgb(23, 27, 37)", "rgb(242, 236, 226)")
    }

    @MainActor
    func testSystemTextSizeReflowsPublisherGlyphsAndKeepsTheReaderPercentage() async throws {
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let lines = (1...80).map { "<p id='line-\($0)' style='font-size:18px'>The ferry arrived at landing \($0).</p>" }.joined()
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data("<html><body>\(lines)</body></html>".utf8)])
        let edition = try await store.importBook(source).edition
        let saved = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.selector == "#line-40" })
        XCTAssertTrue(store.setPosition(saved, in: edition))
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "reading.scale")
        defaults.set(1.6, forKey: "reading.scale")
        defer { defaults.set(previous, forKey: "reading.scale") }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        let host = UIHostingController(rootView: EPUBReader(edition: edition, store: store, openingPosition: saved, mode: .constant(.illustrated)))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        // Read the glyph geometry after both WebKit and its native scrolling viewport settle.
        var inspectedAnchor = edition.passages[saved].anchor
        func glyphWidth(where accepts: (Double) -> Bool, line: UInt = #line) async throws -> Double {
            var previous: [Double]?
            var confirmations = 0
            let deadline = ContinuousClock.now + .seconds(12)
            repeat {
                if let pane = readerPane(in: host), let page = VisiblePassage.settledPage(in: pane),
                   let metrics = try? await page.evaluateJavaScript("""
                       (() => {
                           const node = document.querySelector("\(inspectedAnchor.selector)")?.firstChild;
                           if (!node) return null;
                           const range = new Range();
                           range.setStart(node, \(inspectedAnchor.offset)); range.setEnd(node, \(inspectedAnchor.offset + 1));
                           const r = range.getBoundingClientRect();
                           // Measure the same letter regardless of which glyph marks the reading position.
                           range.setStart(node, 0); range.setEnd(node, 1);
                           return [range.getBoundingClientRect().width, r.top, r.bottom, innerHeight, scrollY];
                       })()
                       """) as? [Double], metrics.count == 5 {
                    let visible = metrics[2] > 0 && metrics[1] < metrics[3]
                    confirmations = visible && accepts(metrics[0]) && previous == metrics ? confirmations + 1 : 0
                    if confirmations >= 4 { return metrics[0] }
                    previous = metrics
                }
                try await Task.sleep(for: .milliseconds(100))
            } while ContinuousClock.now < deadline
            XCTFail("Expected visible, settled glyph geometry for \(inspectedAnchor.selector) at \(inspectedAnchor.offset); last sample \(String(describing: previous))", line: line)
            throw CocoaError(.coderReadCorrupt)
        }

        let largeAtOpen = try await glyphWidth { $0 > 0 }
        window.traitOverrides.preferredContentSizeCategory = .large
        let ordinary = try await glyphWidth { $0 < largeAtOpen / 1.5 }
        XCTAssertEqual(defaults.double(forKey: "reading.scale"), 1.6)
        // Browse away from the saved narration position before resizing again.
        let pane = try XCTUnwrap(readerPane(in: host))
        let page = try XCTUnwrap(VisiblePassage.settledPage(in: pane))
        _ = try await page.evaluateJavaScript("document.querySelector('#line-60').scrollIntoView({block:'center', behavior:'instant'})")
        inspectedAnchor = try XCTUnwrap(edition.passages.first { $0.anchor.selector == "#line-60" }?.anchor)
        _ = try await glyphWidth { abs($0 - ordinary) < 1 }
        let passage = try await VisiblePassage.sample(in: page)
        inspectedAnchor = try XCTUnwrap(passage.characterAnchor(in: edition))
        XCTAssertNotEqual(inspectedAnchor.selector, edition.passages[saved].anchor.selector)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        _ = try await glyphWidth { abs($0 - largeAtOpen) < 1 }
        // The saved reader percentage composes with the system size, including above 260% effective.
        let enlargedPassage = try await VisiblePassage.sample(in: page)
        inspectedAnchor = try XCTUnwrap(enlargedPassage.characterAnchor(in: edition))
        defaults.set(2.0, forKey: "reading.scale")
        _ = try await glyphWidth { $0 > largeAtOpen * 1.18 }
        let finalPassage = try await VisiblePassage.sample(in: page)
        inspectedAnchor = try XCTUnwrap(finalPassage.characterAnchor(in: edition))
        window.traitOverrides.preferredContentSizeCategory = .large
        _ = try await glyphWidth { abs($0 - ordinary * 1.25) <= 1 }
        XCTAssertEqual(defaults.double(forKey: "reading.scale"), 2.0)
        XCTAssertEqual(store.position(in: edition), saved)
    }

    @MainActor
    func testArtOnlyReopenRestoresTheSavedPassageWithChapterContentHidden() async throws {
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let edition = try await store.importBook(fixture("LanternFerry")).edition
        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 1)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = ReaderPageController(navigator: reader, book: book, concealChapter: true)
        window.rootViewController = host
        window.isHidden = false
        defer { book.close(); window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(reader.view.isHidden)
        XCTAssertTrue(reader.view.accessibilityElementsHidden)
        let deadline = ContinuousClock.now + .seconds(15)
        while !book.ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertTrue(book.ready)
        XCTAssertNil(book.notice)
        XCTAssertTrue(reader.view.isHidden)
        book.suspendPageFollow()
        book.preparePlayer(in: edition, store: store, privateLockScreen: true)
        let player = try XCTUnwrap(book.player)
        XCTAssertTrue(player.seek(to: 2))
        book.followAudio()
        host.unmountNavigator()
        window.rootViewController = ReaderPageController(navigator: reader, book: book)
        window.layoutIfNeeded()
        XCTAssertFalse(reader.view.isHidden)
        XCTAssertFalse(reader.view.accessibilityElementsHidden)
        book.restorePageFollow(resume: true)
        let markDeadline = ContinuousClock.now + .seconds(12)
        var shown: String?
        repeat {
            shown = try? await reader.evaluateJavaScript("Array.from(CSS.highlights.get('katari-current') ?? [], String).join('')").get() as? String
            if shown == edition.passages[2].anchor.quote { break }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < markDeadline
        XCTAssertEqual(shown, edition.passages[2].anchor.quote)
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testTextOnlyKeepsProseBesideAFullPagePlateAndOpensADistantFragment() async throws {
        let filler = (1...90).map { "<p>The ferry stops at landing \($0).</p>" }.joined()
        // Readium caps each plate to the viewport height. A run of narrow plates can still
        // occupy several screens without exposing any prose at the current position.
        let plates = ["opening", "plate", "closing"].map { id in
            """
            <figure style="clear: both"><img id="\(id)" src="../Images/landing.jpg" alt="Pier \(id)"
            style="width: 25%; height: 3000px; float: left"/></figure>
            """
        }.joined()
        let chapter = """
            <html><head><title>The last crossing</title></head><body>\(plates)
            <h1 style="clear: both">The last crossing</h1><p id="arrival">The last passenger comes ashore.</p>\(filler)</body></html>
            """
        let archive = try await EPUBArchive(url: fixture("LanternFerry"))
        var opf = try await String(decoding: archive.read("OEBPS/content.opf"), as: UTF8.self)
        let distantChapter = chapter.replacingOccurrences(of: "<body>", with: "<body>" + filler)
        var replacements = ["OEBPS/Text/ch1.xhtml": Data(chapter.utf8), "OEBPS/Text/ch2.xhtml": Data(distantChapter.utf8)]
        // The last chapter must be a new document when the fragment is requested.
        for index in 1...8 {
            let name = "stop-\(index)"
            opf = opf.replacingOccurrences(of: "</manifest>", with: "<item id='\(name)' href='Text/\(name).xhtml' media-type='application/xhtml+xml'/></manifest>")
            opf = opf.replacingOccurrences(of: "<itemref idref=\"two\"/>", with: "<itemref idref='\(name)'/><itemref idref=\"two\"/>")
            replacements["OEBPS/Text/\(name).xhtml"] = Data("<html><body><p>Stop \(index).</p></body></html>".utf8)
        }
        replacements["OEBPS/content.opf"] = Data(opf.utf8)
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let source = try await variation(replacements)
        let edition = try await store.importBook(source).edition
        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 0)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = reader
        window.isHidden = false
        defer { book.close(); window.isHidden = true; window.rootViewController = nil }
        func expectPage(_ predicate: String, file: StaticString = #filePath, line: UInt = #line) async throws -> WKWebView {
            let deadline = ContinuousClock.now + .seconds(12)
            repeat {
                if book.ready, let page = VisiblePassage.settledPage(in: reader.view),
                   (try? await page.evaluateJavaScript(predicate)) as? Bool == true { return page }
                try await Task.sleep(for: .milliseconds(60))
            } while ContinuousClock.now < deadline
            XCTFail("Expected the reader document to match: \(predicate)", file: file, line: line)
            throw CocoaError(.coderReadCorrupt)
        }
        let page = try await expectPage("document.querySelector('#plate')?.complete === true")
        _ = try await page.evaluateJavaScript("document.getElementById('plate').scrollIntoView({block:'center', behavior:'instant'})")
        _ = try await expectPage("""
            (() => { const r = document.getElementById('plate').getBoundingClientRect();
                return scrollY > innerHeight / 2 && r.top < innerHeight * 0.2 && r.bottom > innerHeight * 0.8 && r.right < innerWidth / 2; })()
            """)
        let before = try await VisiblePassage.sample(in: page)
        XCTAssertNil(before.characterAnchor(in: edition))
        let neighbor = try await before.besideMedia(in: page, edition: edition)
        XCTAssertEqual(neighbor.characterAnchor(in: edition)?.selector, "#arrival")
        await book.applyTextOnly(true, in: edition) {}
        let arrivalVisible = """
            (() => { const r = document.querySelector('#arrival')?.getBoundingClientRect();
                return !!r && r.top < innerHeight && r.bottom > 0 && !document.querySelector('#plate').getClientRects().length; })()
            """
        _ = try await expectPage(arrivalVisible)
        let destination = try XCTUnwrap(edition.chapters.last?.href)
        let moved = await reader.go(to: ReadiumShared.Link(href: destination + "#arrival", mediaType: .xhtml))
        XCTAssertTrue(moved)
        _ = try await expectPage("window.readium?.link?.href === '\(destination)' && " + arrivalVisible)
    }

    @MainActor
    func testReaderScalesPublisherSizedTextAndKeepsVisibleCharacter() async throws {
        try await checkTextSize(vertical: false)
    }

    @MainActor
    func testReaderScalesVerticalJapaneseTextAndKeepsVisibleCharacter() async throws {
        try await checkTextSize(vertical: true)
    }

    @MainActor
    private func checkTextSize(vertical: Bool) async throws {
        let text = vertical ? "柳の木が並ぶ岸辺を船が通り過ぎていく" : "The ferry passed the willow trees along the shore "
        let prose = String(repeating: text, count: vertical ? 320 : 125) + (vertical ? "。" : ".")
        let small = vertical ? "小さな活字" : "Small print"
        let block = vertical ? "figure" : "p"
        let publisherFamily = vertical ? "monospace" : "KatariTestWide"
        let face = vertical ? "" : "@font-face {font-family: KatariTestWide; src: url('../Fonts/wide.ttf')}"
        let html = """
            <html><head><link rel="stylesheet" href="../Styles/book.css"/><style>\(face)
            #prose {font-size: 24px; line-height: 80px; font-family: \(publisherFamily)}</style></head>
            <body><\(block) id="prose"><span lang="\(vertical ? "ja" : "en")" style="font-size: 12px; font-family: sans-serif; font-style: italic">\(small)</span>\(prose)</\(block)></body></html>
            """
        var replacements = ["OEBPS/Text/ch1.xhtml": Data(html.utf8)]
        if !vertical {
            // This test-only font maps printable ASCII to a wide rectangle with a 1.1 em advance.
            let font = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "KatariTestWide", withExtension: "ttf"))
            let archive = try await EPUBArchive(url: fixture("LanternFerry"))
            let opf = try await String(decoding: archive.read("OEBPS/content.opf"), as: UTF8.self)
                .replacingOccurrences(of: "</manifest>", with: "<item id=\"wide\" href=\"Fonts/wide.ttf\" media-type=\"font/ttf\"/></manifest>")
            replacements["OEBPS/content.opf"] = Data(opf.utf8)
            replacements["OEBPS/Fonts/wide.ttf"] = try Data(contentsOf: font)
        }
        let source = try await variation(replacements, demo: vertical ? "LanternFerryJA" : "LanternFerry")
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let edition = try await store.importBook(source).edition
        let book = ReaderBook()
        book.applyTheme(.sepia, darkSystem: false)
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 0, publisherFont: vertical)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ReaderPageController(navigator: reader, book: book)
        window.isHidden = false
        defer { book.close(); window.isHidden = true; window.rootViewController = nil }
        // A cold WebKit process can take longer than twelve seconds to commit the test chapter.
        let deadline = ContinuousClock.now + .seconds(30)
        while (!book.ready || VisiblePassage.settledPage(in: reader.view) == nil) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(book.ready)
        let page = try XCTUnwrap(VisiblePassage.settledPage(in: reader.view))
        func glyphExtents() async throws -> [Double] {
            let extents = try await page.evaluateJavaScript("""
                [document.querySelector("#prose").lastChild, document.querySelector("#prose span").firstChild].map(node => {
                    const range = new Range(); range.setStart(node, 0); range.setEnd(node, node.parentElement.matches("span") ? 5 : 3);
                    return range.getBoundingClientRect().\(vertical ? "height" : "width");
                })
                """)
            return try XCTUnwrap(extents as? [Double])
        }
        func settledSample() async throws -> VisiblePassage {
            let deadline = ContinuousClock.now + .seconds(3)
            while VisiblePassage.settledPage(in: reader.view) !== page && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertTrue(VisiblePassage.settledPage(in: reader.view) === page)
            return try await VisiblePassage.sample(in: page)
        }
        let writingMode = try await page.evaluateJavaScript("getComputedStyle(document.documentElement).writingMode") as? String
        XCTAssertEqual(writingMode, vertical ? "vertical-rl" : "horizontal-tb")
        let midpoint = vertical ? "window.scrollTo(-document.documentElement.scrollWidth / 2, 0)"
                                : "window.scrollTo(0, document.documentElement.scrollHeight / 2)"
        // UIKit can reconcile an opening scroll after WebKit first reports the midpoint.
        // Begin the reflow only once the same deep character stays in the reading band.
        let midpointDeadline = ContinuousClock.now + .seconds(5)
        var lastOffset: Int?
        var stableSamples = 0
        repeat {
            let sample = try await settledSample()
            if let offset = sample.characterAnchor(in: edition)?.offset, offset > 2000 {
                stableSamples = offset == lastOffset ? stableSamples + 1 : 1
                lastOffset = offset
            } else {
                stableSamples = 0
                lastOffset = nil
                _ = try await page.evaluateJavaScript(midpoint)
            }
            try await Task.sleep(for: .milliseconds(80))
        } while stableSamples < 4 && ContinuousClock.now < midpointDeadline
        XCTAssertGreaterThanOrEqual(stableSamples, 4, "Expected a settled position deep in the test chapter")
        if !vertical {
            let before = try await settledSample()
            let character = try XCTUnwrap(before.characterAnchor(in: edition))
            let cold = try await page.evaluateJavaScript("Array.from(document.fonts).find(f => f.family === 'KatariTestWide')?.status")
            XCTAssertEqual(cold as? String, "unloaded")
            let serifExtents = try await glyphExtents()
            await book.applyPublisherFont(true, in: edition)
            let loaded = try await page.evaluateJavaScript("document.fonts.check('24px KatariTestWide', 'The')")
            XCTAssertEqual(loaded as? Bool, true)
            let publisherExtents = try await glyphExtents()
            XCTAssertGreaterThan(publisherExtents[0], serifExtents[0] * 1.3)
            let after = try await settledSample()
            let verify = try SavedPassage.script(for: character, visibleIn: after.viewport, highlight: false)
            let visible = try await page.evaluateJavaScript(verify)
            XCTAssertEqual(visible as? Bool, true, "Cold font load moved the browsed character")
        }
        let baseline = try await glyphExtents()
        for scale in [1.1, 0.9, 2.6, 0.8, 1.0] {
            let before = try await settledSample()
            let visibleCharacter = try XCTUnwrap(before.characterAnchor(in: edition))
            await book.applyTextSetting(.size, value: scale, in: edition)
            let surface = try await page.evaluateJavaScript("getComputedStyle(document.documentElement).backgroundColor")
            XCTAssertEqual(surface as? String, "rgb(241, 227, 203)", "Resizing must preserve the chosen theme")
            let measured = try await glyphExtents()
            for (actual, original) in zip(measured, baseline) {
                XCTAssertEqual(actual, original * scale, accuracy: max(2, original * scale * 0.04), "Rendered extent at \(scale)")
                if scale > 1 { XCTAssertGreaterThan(actual, original) }
                if scale < 1 { XCTAssertLessThan(actual, original) }
            }
            let visible = try await settledSample()
            let verify = try SavedPassage.script(for: visibleCharacter, visibleIn: visible.viewport, highlight: false)
            let stayedVisible = try await page.evaluateJavaScript(verify)
            XCTAssertEqual(stayedVisible as? Bool, true, "Character \(visibleCharacter.offset) at scale \(scale)")
        }
        func lineAdvance() async throws -> Double {
            let result = try await page.evaluateJavaScript("""
                (() => {
                  const range = new Range();
                  range.selectNodeContents(document.querySelector("#prose").lastChild);
                  const rects = range.getClientRects();
                  return Math.abs(rects[3].\(vertical ? "left" : "top") - rects[2].\(vertical ? "left" : "top"));
                })()
                """)
            return try XCTUnwrap(result as? Double)
        }
        // Measure real baseline-to-baseline (or column-to-column) distance at a nondefault font size.
        await book.applyTextSetting(.size, value: 1.3, in: edition)
        let initialAdvance = try await lineAdvance()
        XCTAssertGreaterThan(initialAdvance, 20)
        for spacing in [1.2, 2.2, 1.5] {
            let before = try await settledSample()
            let character = try XCTUnwrap(before.characterAnchor(in: edition))
            await book.applyTextSetting(.lineSpacing, value: spacing, in: edition)
            let advance = try await lineAdvance()
            XCTAssertEqual(advance, initialAdvance * spacing / 1.5, accuracy: 1.5)
            let paletteAndScale = try await page.evaluateJavaScript("""
                [getComputedStyle(document.documentElement).backgroundColor,
                 String(parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--USER__fontSize")))]
                """)
            XCTAssertEqual(paletteAndScale as? [String], ["rgb(241, 227, 203)", "130"])
            let after = try await settledSample()
            let verify = try SavedPassage.script(for: character, visibleIn: after.viewport, highlight: false)
            let visible = try await page.evaluateJavaScript(verify)
            XCTAssertEqual(visible as? Bool, true, "Character \(character.offset) at line spacing \(spacing)")
        }
        func textEdges() async throws -> [Double] {
            let edges = try await page.evaluateJavaScript("""
                (() => {
                  const box = document.querySelector("#prose").getBoundingClientRect();
                  return \(vertical ? "[box.top, innerHeight - box.bottom]" : "[box.left, innerWidth - box.right]");
                })()
                """)
            return try XCTUnwrap(edges as? [Double])
        }

        let initialEdges = try await textEdges()
        for margin in [8.0, 48.0, 20.0] {
            let before = try await settledSample()
            let character = try XCTUnwrap(before.characterAnchor(in: edition))
            await book.applyTextSetting(.pageMargins, value: margin, in: edition)
            let edges = try await textEdges()
            for (edge, initial) in zip(edges, initialEdges) {
                XCTAssertEqual(edge - initial, margin - 20, accuracy: 1.0, "Text edge at \(margin) pt")
            }
            let rendering = try await page.evaluateJavaScript("""
                (() => {
                  const body = getComputedStyle(document.body), root = getComputedStyle(document.documentElement);
                  return [\(vertical ? "body.paddingTop, body.paddingBottom" : "body.paddingLeft, body.paddingRight"),
                          root.backgroundColor, String(parseFloat(root.getPropertyValue("--USER__fontSize"))),
                          String(parseFloat(root.getPropertyValue("--USER__lineHeight")))];
                })()
                """)
            let padding = "\(Int(margin))px"
            XCTAssertEqual(rendering as? [String], [padding, padding, "rgb(241, 227, 203)", "130", "1.5"])
            let after = try await settledSample()
            let verify = try SavedPassage.script(for: character, visibleIn: after.viewport, highlight: false)
            let visible = try await page.evaluateJavaScript(verify)
            XCTAssertEqual(visible as? Bool, true, "Character \(character.offset) with \(margin) pt margins")
        }
        let publisherExtents = try await glyphExtents()
        for publisherFont in [false, true] {
            let before = try await settledSample()
            let character = try XCTUnwrap(before.characterAnchor(in: edition))
            await book.applyPublisherFont(publisherFont, in: edition)
            let rendered = try await page.evaluateJavaScript("""
                (() => {
                  const block = getComputedStyle(document.querySelector("#prose"));
                  const span = getComputedStyle(document.querySelector("#prose span"));
                  const root = getComputedStyle(document.documentElement);
                  return [block.fontFamily, span.fontFamily, span.fontStyle, root.backgroundColor,
                          String(parseFloat(root.getPropertyValue("--USER__fontSize"))),
                          String(parseFloat(root.getPropertyValue("--USER__lineHeight"))),
                          getComputedStyle(document.body).paddingInlineStart];
                })()
                """)
            XCTAssertEqual(rendered as? [String], [publisherFont ? publisherFamily : "serif", publisherFont ? "sans-serif" : "serif",
                                                   "italic", "rgb(241, 227, 203)", "130", "1.5", "20px"])
            let extents = try await glyphExtents()
            if publisherFont {
                XCTAssertEqual(extents[0], publisherExtents[0], accuracy: 0.5)
            } else if !vertical {
                XCTAssertGreaterThan(abs(extents[0] - publisherExtents[0]), 1)
            }
            let after = try await settledSample()
            let verify = try SavedPassage.script(for: character, visibleIn: after.viewport, highlight: false)
            let visible = try await page.evaluateJavaScript(verify)
            XCTAssertEqual(visible as? Bool, true, "Character \(character.offset) after changing typeface")
        }

        // A settings sheet can confirm another edit while the system font reflows.
        // Send the same detach signal as a new reader pan before the first update completes.
        book.playSavedPassage(in: edition, store: store, privateLockScreen: true)
        XCTAssertTrue(book.follow.active)
        let editingRevision = book.follow.browseRevision
        let browsedDuringResize = expectation(description: "Browse and confirm a second edit during reflow")
        withObservationTracking {
            _ = book.follow.active
        } onChange: {
            // Observation announces the change before it is applied. Check it on the next main-actor turn.
            Task { @MainActor in
                XCTAssertTrue(book.changingChapter)
                XCTAssertFalse(book.follow.active)
                let dismissEditor = Task.immediate { @MainActor in
                    await book.finishTextEditing(followingAt: editingRevision)
                    XCTAssertFalse(book.changingChapter, "Dismissing the editor must also await the queued edit")
                }
                book.follow.beginBrowsing()
                await book.applyTextSetting(.lineSpacing, value: 1.8, in: edition)
                await dismissEditor.value
                browsedDuringResize.fulfill()
            }
        }
        await book.applyTextSetting(.size, value: 2, in: edition)
        await fulfillment(of: [browsedDuringResize], timeout: 10)
        let settings = try await page.evaluateJavaScript("""
            ["--USER__fontSize", "--USER__lineHeight"].map(key =>
                parseFloat(getComputedStyle(document.documentElement).getPropertyValue(key)))
            """)
        XCTAssertEqual(settings as? [Double], [200, 1.8])
        XCTAssertFalse(book.changingChapter)
        XCTAssertFalse(book.follow.active)
        XCTAssertTrue(book.player?.isPlaying == true)
        book.followAudio()
        let undisturbedRevision = book.follow.browseRevision
        // Start on this main-actor turn so dismissal encounters the pending resize even on a fast page.
        let nextResize = Task.immediate { @MainActor in
            await book.applyTextSetting(.size, value: 1.6, in: edition)
        }
        XCTAssertTrue(book.changingChapter)
        await book.finishTextEditing(followingAt: undisturbedRevision)
        XCTAssertFalse(book.changingChapter, "Dismissing the editor must await the pending resize")
        XCTAssertTrue(book.follow.active)
        let finalSize = try await page.evaluateJavaScript("parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--USER__fontSize'))")
        XCTAssertEqual(finalSize as? Double, 160)
        await nextResize.value
        book.player?.pause()
    }

    @MainActor
    func testReaderRestoresTheSecondOccurrenceAfterLongChapterText() async throws {
        try await checkRestoredOccurrence(demo: "LanternFerry", lead: "The ferry waits at the landing.",
                                          prefix: "Moon 🌙. ", sentence: "The bell rang.", vertical: false)
    }

    @MainActor
    func testReaderRestoresTheSecondOccurrenceInVerticalJapaneseText() async throws {
        try await checkRestoredOccurrence(demo: "LanternFerryJA", lead: "波の音が聞こえた。",
                                          prefix: "月🌙。", sentence: "鐘が鳴った。", vertical: true)
    }

    @MainActor
    func testReaderRestoresVerticalPassageInHorizontalChapter() async throws {
        try await checkRestoredOccurrence(demo: "LanternFerry", lead: "The ferry waits at the landing.",
                                          prefix: "Moon 🌙. ", sentence: "The bell rang.", vertical: false,
                                          targetMode: "vertical-rl")
    }

    @MainActor
    private func checkRestoredOccurrence(demo: String, lead: String, prefix: String,
                                         sentence: String, vertical: Bool, targetMode: String? = nil) async throws {
        let paragraphs = String(repeating: "<p>\(lead)</p>", count: 75)
        let style = targetMode.map { " style=\"writing-mode: \($0)\"" } ?? ""
        // Keep the first occurrence offscreen when the paragraph follows the chapter’s writing mode.
        let between = targetMode == nil ? String(repeating: lead + " ", count: 180) : ""
        let html = """
            <html><head><link rel="stylesheet" href="../Styles/book.css"/></head>
            <body>\(paragraphs)<p id="saved"\(style)>\(prefix)\(sentence) \(between)\(sentence)</p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(html.utf8)], demo: demo)
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let saved = try XCTUnwrap(edition.passages.lastIndex { $0.anchor.selector == "#saved" })
        let anchor = edition.passages[saved].anchor
        XCTAssertEqual(edition.passages.filter { $0.anchor.quote == sentence }.count, 2)
        XCTAssertEqual(anchor.quote, sentence)
        XCTAssertGreaterThan(anchor.offset, 0)
        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: EditionFiles(directory: directory), position: saved)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = reader
        window.isHidden = false
        defer {
            book.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        let deadline = ContinuousClock.now + .seconds(12)
        var lastGeometry: [String: Any]?
        while ContinuousClock.now < deadline {
            let info = try? await reader.evaluateJavaScript("""
                (() => {
                    const block = document.querySelector("#saved");
                    if (!block?.firstChild) return null;
                    const text = block.firstChild;
                    const sentence = "\(sentence)";
                    const first = text.data.indexOf(sentence), last = text.data.lastIndexOf(sentence);
                    if (first < 0 || first === last) return null;
                    function visibleAt(offset) {
                        const range = new Range();
                        range.setStart(text, offset);
                        range.setEnd(text, offset + sentence.length);
                        return Array.from(range.getClientRects()).some(box =>
                            box.width > 0 && box.height > 0 && box.bottom > 0 && box.top < innerHeight &&
                            box.right > 0 && box.left < innerWidth);
                    }
                    return { offset: last, visible: visibleAt(last), firstVisible: visibleAt(first),
                             marked: CSS.highlights.has("katari-current"),
                             mode: getComputedStyle(block).writingMode, x: scrollX, y: scrollY };
                })()
                """).get() as? [String: Any]
            lastGeometry = info
            if book.ready, let info, info["visible"] as? Bool == true {
                XCTAssertEqual(info["mode"] as? String, targetMode ?? (vertical ? "vertical-rl" : "horizontal-tb"))
                let scroll = info[vertical ? "x" : "y"] as? Double ?? 0
                XCTAssertGreaterThan(abs(scroll), 0)
                XCTAssertEqual(info["offset"] as? Int, anchor.offset)
                if !between.isEmpty { XCTAssertEqual(info["firstVisible"] as? Bool, false) }
                XCTAssertEqual(info["marked"] as? Bool, false, "Silent restoration must leave the saved text unmarked")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("The saved occurrence did not enter the viewport: \(String(describing: lastGeometry))")
    }
}

extension EPUBImportTests {
    @MainActor
    func testReadHereUsesVisibleJapaneseTextAndPreservesPositionOnAnIllustratedPage() async throws {
        let paragraphs = (1...80).map {
            "<p id='mark-\($0)'>\($0)番の<ruby>灯<rt>あかり</rt></ruby>が岸に見えた。</p>"
        }.joined()
        let text = "<html><head><link rel='stylesheet' href='../Styles/book.css'/></head><body>\(paragraphs)</body></html>"
        let image = "<html><body><figure><img src='../Images/landing.jpg' alt='Ferry'/></figure></body></html>"
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(text.utf8),
                                          "OEBPS/Text/ch2.xhtml": Data(image.utf8)], demo: "LanternFerryJA")
        let root = try staging()
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let edition = try await store.importBook(source).edition
        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 0)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = reader
        window.isHidden = false
        defer {
            book.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        func browse(to marker: Int, shift: Double = 0) async throws -> [String] {
            let readyDeadline = ContinuousClock.now + .seconds(12)
            while (!book.ready || VisiblePassage.settledPage(in: reader.view) == nil) && ContinuousClock.now < readyDeadline {
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTAssertTrue(book.ready)
            let web = try XCTUnwrap(VisiblePassage.settledPage(in: reader.view))
            // Use the native scroll view for this vertical-rl chapter. A DOM scrollIntoView
            // can report its destination while WebKit is still synchronizing the native offset.
            let id = "#mark-\(marker)"
            let distance = try await web.evaluateJavaScript("""
                (() => {
                  const box = document.querySelector('\(id)').getBoundingClientRect();
                  return box.x + box.width / 2 - innerWidth / 2;
                })()
                """)
            let dx = try XCTUnwrap(distance as? Double)
            let scroll = web.scrollView
            let rightEdge = scroll.contentSize.width - scroll.bounds.width + scroll.adjustedContentInset.right
            let x = min(rightEdge, max(-scroll.adjustedContentInset.left, scroll.contentOffset.x + dx + shift))
            scroll.setContentOffset(CGPoint(x: x, y: scroll.contentOffset.y), animated: true)
            let deadline = ContinuousClock.now + .seconds(8)
            var previousOffset: Double?
            var visible: [String] = []
            repeat {
                let position = try await web.evaluateJavaScript("""
                    ({ x: scrollX, visible: Array.from(document.querySelectorAll('p[id]')).filter(p => {
                      const box = p.getBoundingClientRect();
                      return box.left >= 0 && box.right <= innerWidth && box.bottom > 0 && box.top < innerHeight;
                    }).map(p => "#" + p.id) })
                    """) as? [String: Any]
                visible = try XCTUnwrap(position?["visible"] as? [String])
                let cssX = try XCTUnwrap(position?["x"] as? Double)
                // WebKit can finish laying out the chapter during the animation. Compare the
                // two live coordinate systems at rest, using the current trailing edge for RTL.
                let nativeX = scroll.contentOffset.x - (scroll.contentSize.width - scroll.bounds.width + scroll.adjustedContentInset.right)
                let settled = !scroll.isScrollAnimating && visible.contains(id) && abs(cssX - nativeX) <= 1
                    && VisiblePassage.settledPage(in: reader.view) === web
                if settled && previousOffset == cssX { return visible }
                previousOffset = settled ? cssX : nil
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            XCTFail("Expected a settled page showing \(id), saw \(visible)")
            return visible
        }
        let visible = try await browse(to: 52)
        XCTAssertFalse(visible.contains("#mark-1"))
        XCTAssertEqual(store.position(in: edition), 0)
        await book.useVisiblePassage(.read, in: edition, store: store)
        let saved = store.position(in: edition)
        XCTAssertNil(book.notice)
        XCTAssertTrue(visible.contains(edition.passages[saved].anchor.selector))
        let highlighted = try await reader.evaluateJavaScript("Array.from(CSS.highlights.get('katari-current'), String).join('')").get()
        XCTAssertEqual(highlighted as? String, edition.passages[saved].anchor.quote)
        let copied = try LibraryStore(root: root, importer: EPUBImporter())
        XCTAssertEqual(copied.position(in: edition), saved)

        let web = try XCTUnwrap(VisiblePassage.settledPage(in: reader.view))
        let anchor = edition.passages[saved].anchor
        let previous = try await VisiblePassage.sample(in: web).viewport
        let nearby = try await browse(to: 52, shift: 20)
        XCTAssertTrue(nearby.contains(anchor.selector))
        let current = try await VisiblePassage.sample(in: web).viewport
        XCTAssertNotEqual(previous.x, current.x)
        func accepts(_ viewport: VisiblePassage.Viewport) async throws -> Bool {
            let script = try SavedPassage.script(for: anchor, visibleIn: viewport, highlight: false)
            let result = try await web.evaluateJavaScript(script)
            return try XCTUnwrap(result as? Bool)
        }
        let fresh = try await accepts(current)
        let stale = try await accepts(previous)
        XCTAssertTrue(fresh)
        XCTAssertFalse(stale)

        let later = try await browse(to: 3)
        XCTAssertFalse(later.contains(anchor.selector))
        let offscreen = try await accepts(VisiblePassage.sample(in: web).viewport)
        XCTAssertFalse(offscreen)

        // A queued tap from the former viewport must not rewind this same web view.
        let oldTap = VisiblePassage(href: anchor.href, viewport: previous,
                                    hits: [.init(selector: anchor.selector, offset: anchor.offset, end: nil)])
        let beforeTap = try await VisiblePassage.sample(in: web).viewport
        await book.listenFromTap(oldTap, on: web, in: reader, edition: edition, store: store, privateLockScreen: true)
        XCTAssertFalse(book.player?.isPlaying == true)
        XCTAssertEqual(store.position(in: edition), saved)
        let afterTap = try await VisiblePassage.sample(in: web).viewport
        XCTAssertEqual(afterTap.x, beforeTap.x)
        XCTAssertNotNil(book.notice)
        book.notice = nil

        // Partial native chapter turns leave the outgoing DOM's scroll coordinates unchanged.
        var ancestor = web.superview
        while let view = ancestor, (view as? UIScrollView)?.isPagingEnabled != true { ancestor = view.superview }
        let pager = try XCTUnwrap(ancestor as? UIScrollView)
        let origin = pager.contentOffset
        let direction: CGFloat = origin.x > 1 ? -1 : 1
        let shifted = CGPoint(x: origin.x + direction * pager.bounds.width * 0.4, y: origin.y)
        pager.setContentOffset(shifted, animated: false)
        XCTAssertNil(VisiblePassage.settledPage(in: reader.view))
        await book.useVisiblePassage(.read, in: edition, store: store)
        XCTAssertNotNil(book.notice)
        XCTAssertEqual(store.position(in: edition), saved)
        pager.setContentOffset(origin, animated: false)
        pager.isScrollEnabled = false
        XCTAssertNil(VisiblePassage.settledPage(in: reader.view), "A chapter jump can cover an aligned web view")
        pager.isScrollEnabled = true
        book.notice = nil

        await book.go(to: edition.chapters[1])
        await book.useVisiblePassage(.read, in: edition, store: store)
        XCTAssertNotNil(book.notice)
        XCTAssertEqual(store.position(in: edition), saved)
        book.notice = nil
        await book.useVisiblePassage(.listen, in: edition, store: store)
        XCTAssertNotNil(book.notice)
        XCTAssertNil(book.player)
        XCTAssertEqual(store.position(in: edition), saved)

        // Both unsuccessful choices leave the prior sentence available for Jump back.
        XCTAssertEqual(book.returnPosition, 0)
        book.notice = nil
        await book.go(to: edition.chapters[0])
        let deadlineForPage = ContinuousClock.now + .seconds(10)
        var hidTarget = false
        repeat {
            if let page = VisiblePassage.settledPage(in: reader.view) {
                hidTarget = (try? await page.evaluateJavaScript("""
                    (() => {
                      const target = document.getElementById('mark-1');
                      if (!target) return false;
                      target.id = 'missing-saved-anchor';
                      return true;
                    })()
                    """)) as? Bool == true
            }
            if !hidTarget { try await Task.sleep(for: .milliseconds(50)) }
        } while !hidTarget && ContinuousClock.now < deadlineForPage
        XCTAssertTrue(hidTarget)
        await book.jumpBack(in: edition, store: store)
        XCTAssertNotNil(book.notice)
        XCTAssertEqual(book.returnPosition, 0)
        XCTAssertEqual(store.position(in: edition), saved)
        _ = try await reader.evaluateJavaScript("document.getElementById('missing-saved-anchor').id = 'mark-1'").get()
        book.notice = nil
        await book.jumpBack(in: edition, store: store)
        XCTAssertNil(book.notice)
        XCTAssertNil(book.returnPosition)
        XCTAssertEqual(store.position(in: edition), 0)
        let returned = try await reader.evaluateJavaScript("Array.from(CSS.highlights.get('katari-current'), String).join('')").get()
        XCTAssertEqual(returned as? String, edition.passages[0].anchor.quote)

        // Return immediately from a manual chapter change, before its location callback is guaranteed.
        _ = try await browse(to: 52)
        await book.useVisiblePassage(.read, in: edition, store: store)
        XCTAssertEqual(book.returnPosition, 0)
        await book.go(to: edition.chapters[1])
        await book.jumpBack(in: edition, store: store)
        XCTAssertNil(book.notice)
        XCTAssertNil(book.returnPosition)
        XCTAssertEqual(store.position(in: edition), 0)
        let activeChapter = try await reader.evaluateJavaScript("window.readium.link.href").get()
        XCTAssertEqual(activeChapter as? String, edition.passages[0].anchor.href)
    }
}

extension EPUBImportTests {
    @MainActor
    func testNarrationMarkClearsOnPauseAndBrowseAndReturnsOnResume() async throws {
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let words = String(repeating: " and watched the tide", count: 28)
        let html = "<html><body><p>First landing.</p><p><ruby>Harbor<rt>Harbor</rt></ruby> lights glowed\(words).</p><p>The night ferry made its final crossing and arrived at the next landing.</p></body></html>"
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(html.utf8)])
        let edition = try await store.importBook(source).edition
        let target = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.quote.hasPrefix("Harbor lights") })
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "reading.follow")
        let previousTheme = defaults.object(forKey: "reading.theme")
        defaults.set(true, forKey: "reading.follow")
        defaults.set("paper", forKey: "reading.theme")
        defer {
            defaults.set(previous, forKey: "reading.follow")
            defaults.set(previousTheme, forKey: "reading.theme")
        }
        let playback = BookPlaybackSession()
        let player = playback.prepare(edition, store: store, privateLockScreen: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: EPUBReader(edition: edition, store: store, openingPosition: 0,
                                                            mode: .constant(.illustrated), playback: playback))
        window.rootViewController = host
        window.isHidden = false
        defer { playback.close(); window.isHidden = true; window.rootViewController = nil }

        let marks = """
            [Array.from(CSS.highlights.get('katari-current') ?? [], String).join(''),
             String(!!document.querySelector('[data-katari-ruby-current],[data-katari-ruby-bands]'))]
            """
        func expectMark(_ quote: String, ruby: Bool, href: String? = nil, afterInitialFollow: Bool = false,
                        line: UInt = #line) async throws {
            // The first follow render assigns the document ID in the same WebKit turn that updates the mark.
            let script = afterInitialFollow ? "document.katariFollowDocumentID == null ? null : \(marks)" : marks
            var seen: [String]?
            let deadline = ContinuousClock.now + .seconds(10)
            repeat {
                if let pane = readerPane(in: host), let page = VisiblePassage.settledPage(in: pane) {
                    seen = try? await page.evaluateJavaScript(script) as? [String]
                    let chapter = try? await page.evaluateJavaScript("window.readium?.link?.href") as? String
                    if seen == [quote, String(ruby)], href == nil || chapter == href { return }
                }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            XCTFail("Expected the passage and ruby marks to match playback; observed \(String(describing: seen))", line: line)
        }

        XCTAssertFalse(player.isPlaying)
        try await expectMark("", ruby: false, href: edition.passages[0].anchor.href, afterInitialFollow: true)
        player.seek(to: target)
        player.play()
        let spoken = edition.passages[target].anchor.quote
        try await expectMark(spoken, ruby: true)
        let focusPane = try XCTUnwrap(readerPane(in: host))
        let focusPage = try XCTUnwrap(VisiblePassage.settledPage(in: focusPane))
        func expectInks(_ surrounding: String, _ ruby: String, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            var colors: [String]?
            repeat {
                colors = try await focusPage.evaluateJavaScript("""
                    ['p','ruby'].map(s => getComputedStyle(document.querySelector(s)).color)
                    """) as? [String]
                if colors == [surrounding, ruby] { return }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            XCTAssertEqual(colors, [surrounding, ruby], line: line)
        }
        try await expectInks("rgb(106, 100, 103)", "rgb(37, 36, 43)")
        defaults.set("ink", forKey: "reading.theme")
        window.traitOverrides.accessibilityContrast = .high
        try await expectInks("rgb(196, 189, 198)", "rgb(242, 236, 226)")
        player.pause()
        try await expectMark("", ruby: false)
        try await expectInks("rgb(242, 236, 226)", "rgb(242, 236, 226)")
        XCTAssertEqual(player.position, target)
        player.play()
        try await expectMark(spoken, ruby: true)
        defaults.set(false, forKey: "reading.follow")
        try await expectMark("", ruby: false)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, target)

        // Sleep commits the next chapter's opening position at the same time playback pauses.
        player.seek(to: target + 1)
        player.sleepAtChapterEnd()
        defaults.set(true, forKey: "reading.follow")
        try await expectMark(edition.passages[target + 1].anchor.quote, ruby: false)
        let stopDeadline = ContinuousClock.now + .seconds(15)
        while player.isPlaying && ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(player.position, target + 2)
        try await expectMark("", ruby: false, href: edition.passages[target + 2].anchor.href)

        // Transport commands can settle in one reader update. The final explicit seek should win.
        player.play()
        player.pause()
        player.seek(to: target)
        try await expectMark(spoken, ruby: true)
        player.play()
        try await expectMark(spoken, ruby: true)
        let pane = try XCTUnwrap(readerPane(in: host))
        let page = try XCTUnwrap(VisiblePassage.settledPage(in: pane))
        // A normal reader command can mark the very same passage before a follow cleanup arrives.
        let viewport = try await VisiblePassage.sample(in: page).viewport
        let explicitMark = try SavedPassage.script(for: edition.passages[target].anchor, visibleIn: viewport)
        let replaced = try await page.evaluateJavaScript(explicitMark) as? Bool
        XCTAssertEqual(replaced, true)
        XCTAssertTrue(pane.accessibilityScroll(.next))
        let remaining = try await page.evaluateJavaScript(marks) as? [String]
        XCTAssertEqual(remaining, [spoken, "true"])
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, target)
    }

    @MainActor
    func testFollowIdentifiesTheLoadedDocumentAcrossRoundedClockReadings() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        func load(_ text: String) async {
            let navigation = EPUBTestNavigation()
            web.navigationDelegate = navigation
            web.loadHTMLString("<p>\(text)</p>", baseURL: nil)
            await fulfillment(of: [navigation.ready], timeout: 10)
        }
        func viewport(reporting time: Int) async throws -> [Double] {
            // WebKit returned different rounded time origins on consecutive reads of a stationary page.
            _ = try await web.evaluateJavaScript("""
                Object.defineProperty(performance, "timeOrigin", {value: \(time), configurable: true}); true
                """)
            let result = try await web.evaluateJavaScript(ReaderAudioFollow.viewportScript)
            return try XCTUnwrap(result as? [Double])
        }

        await load("First chapter")
        let initial = try await viewport(reporting: 1000)
        let rounded = try await viewport(reporting: 1001)
        XCTAssertEqual(initial, rounded, "A clock reading must not detach the reader from its document")

        await load("Second chapter")
        let replacement = try await viewport(reporting: 1000)
        XCTAssertEqual(initial.prefix(4), replacement.prefix(4))
        XCTAssertNotEqual(initial.last, replacement.last, "A replacement document can occupy the same viewport")
    }

    @MainActor
    func testFollowRestoresTheRepeatedSentenceAndYieldsToManualChapterNavigation() async throws {
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let shortChapter = Data("<html><body><p>The ferry arrived.</p></body></html>".utf8)
        let source = try await variation(["OEBPS/Text/ch1.xhtml": shortChapter])
        let edition = try await store.importBook(source).edition
        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 0)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = ReaderPageController(navigator: reader, book: book)
        window.rootViewController = host
        window.isHidden = false
        defer {
            book.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        let openingDeadline = ContinuousClock.now + .seconds(12)
        while !book.ready && ContinuousClock.now < openingDeadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertTrue(book.ready)
        let player = PlaybackCoordinator(edition: edition, store: store)
        let repeated = try XCTUnwrap(edition.passages.lastIndex { $0.anchor.quote == "The water held its breath." })
        let anchor = edition.passages[repeated].anchor
        XCTAssertGreaterThan(anchor.offset, 0)
        player.seek(to: repeated)
        book.follow.update(in: reader, player: player, reattach: true)
        let focusDeadline = ContinuousClock.now + .seconds(15)
        var focused = false
        repeat {
            let info = try? await reader.evaluateJavaScript("""
                (() => {
                  const ranges = Array.from(CSS.highlights.get("katari-current") || []);
                  const range = ranges[0], box = range?.getClientRects()[0];
                  return {quote: ranges.map(String).join(""), offset: range?.startOffset ?? -1,
                          visible: !!box && box.top < innerHeight && box.bottom > 0};
                })()
                """).get() as? [String: Any]
            focused = info?["quote"] as? String == anchor.quote && info?["offset"] as? Int == anchor.offset &&
                info?["visible"] as? Bool == true
            if !focused { try await Task.sleep(for: .milliseconds(40)) }
        } while !focused && ContinuousClock.now < focusDeadline
        XCTAssertTrue(focused, "Expected the second highlighted occurrence in chapter two")
        XCTAssertFalse(player.isPlaying)

        // Issue the manual chapter choice while Readium is still servicing the audio jump.
        player.seek(to: 0)
        book.follow.update(in: reader, player: player)
        let jumpDeadline = ContinuousClock.now + .seconds(5)
        while !book.follow.jumpingChapter && ContinuousClock.now < jumpDeadline { await Task.yield() }
        XCTAssertTrue(book.follow.jumpingChapter)
        await book.go(to: edition.chapters[1])
        XCTAssertNil(book.notice)
        XCTAssertFalse(book.follow.active)
        let href = try await reader.evaluateJavaScript("window.readium.link.href").get() as? String
        XCTAssertEqual(href, anchor.href)
        XCTAssertEqual(player.position, 0)

        // The playing cursor still targets chapter one. A simultaneous accessibility Next
        // must wait for that jump, then turn from the short first chapter back to the second.
        book.follow.update(in: reader, player: player, reattach: true)
        let secondJump = ContinuousClock.now + .seconds(5)
        while !book.follow.jumpingChapter && ContinuousClock.now < secondJump { await Task.yield() }
        XCTAssertTrue(book.follow.jumpingChapter)
        XCTAssertTrue(host.view.accessibilityTraits.contains(.causesPageTurn))
        XCTAssertFalse(reader.view.accessibilityTraits.contains(.causesPageTurn))
        XCTAssertTrue(host.view.accessibilityScroll(.next))
        XCTAssertFalse(book.follow.active)
        let turnDeadline = ContinuousClock.now + .seconds(12)
        while book.changingChapter && ContinuousClock.now < turnDeadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(book.changingChapter)
        let afterTurn = try await reader.evaluateJavaScript("window.readium.link.href").get() as? String
        XCTAssertEqual(afterTurn, anchor.href)
        XCTAssertEqual(player.position, 0)

        // A passive reattach can return to the paused cursor without inventing a new reading mark.
        player.seek(to: repeated)
        player.play()
        await book.follow.update(in: reader, player: player, reattach: true)?.value
        let activeMark = try await reader.evaluateJavaScript("window.katariNarrationMark === CSS.highlights.get('katari-current') && !!window.katariNarrationMark").get()
        XCTAssertEqual(activeMark as? Bool, true)
        player.pause()
        book.follow.clearNarrationMark()
        await book.follow.update(in: reader, player: player, reattach: true, markWhenPaused: false)?.value
        let pausedMark = try await reader.evaluateJavaScript("CSS.highlights.has('katari-current')").get()
        XCTAssertEqual(pausedMark as? Bool, false)
    }
}

extension EPUBImportTests {
    @MainActor
    func testUnavailableBookmarkKeepsNarrationAndFollowOnTheCurrentSentence() async throws {
        let words = Array(repeating: "the tide turn", count: 36).joined(separator: " and ")
        let chapter = "<html><body><p id='playing'>Mira watched \(words).</p><p id='later'>The sky cleared.</p></body></html>"
        let browsed = "<html><body><p id='shore'>\(String(repeating: words + " ", count: 10))</p></body></html>"
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8),
                                          "OEBPS/Text/ch2.xhtml": Data(browsed.utf8)])
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let edition = try await store.importBook(source).edition
        let later = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.selector == "#later" })
        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 0)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = reader
        window.isHidden = false
        defer {
            book.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        let deadline = ContinuousClock.now + .seconds(12)
        while !book.ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(book.ready)
        store.toggleBookmark(0, in: edition)
        store.toggleBookmark(later, in: edition)
        var stale = edition
        stale.passages[later].anchor.selector = "#missing-bookmark"

        // A stale bookmark in this chapter must leave the reader halfway down the same block.
        let offset = try await reader.evaluateJavaScript("""
            document.getElementById('playing').style.minHeight = '3000px';
            window.scrollTo({top: 550, behavior: 'instant'}); window.scrollY
            """).get() as? Double
        XCTAssertGreaterThan(try XCTUnwrap(offset), 100)
        await book.openBookmark(later, action: .read, in: stale, store: store, privateLockScreen: true)
        XCTAssertNotNil(book.notice)
        let unchangedOffset = try await reader.evaluateJavaScript("window.scrollY").get() as? Double
        XCTAssertEqual(unchangedOffset, offset)

        // A real quote outside the cross-axis viewport must undo its unsuccessful recenter.
        _ = try await reader.evaluateJavaScript("document.getElementById('later').style.cssText = 'margin-left:2000px;width:200px'").get()
        let offscreen = try SavedPassage.script(for: edition.passages[later].anchor)
        let reached = try await reader.evaluateJavaScript(offscreen).get()
        XCTAssertEqual(reached as? Bool, false)
        let afterAttempt = try await reader.evaluateJavaScript("window.scrollY").get()
        XCTAssertEqual(afterAttempt as? Double, offset)

        book.notice = nil
        await book.openBookmark(0, action: .listen, in: edition, store: store, privateLockScreen: true)
        let player = try XCTUnwrap(book.player)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(book.follow.active)
        _ = try await reader.evaluateJavaScript("document.getElementById('later').remove()").get()
        await book.openBookmark(later, action: .listen, in: edition, store: store, privateLockScreen: true)
        XCTAssertNotNil(book.notice)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(book.follow.active)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(store.position(in: edition), 0)
        XCTAssertEqual(store.bookmarks(in: edition), [0, later])
        XCTAssertNil(book.returnPosition)

        // Browse chapter two, then retry the chapter-one bookmark with an outdated selector.
        await book.go(to: edition.chapters[1])
        XCTAssertFalse(book.follow.active)
        // Keep the browsing position inside a block that spans several screens.
        let browseOffset = try await reader.evaluateJavaScript("""
            window.scrollTo({top: 150, behavior: 'instant'}); window.scrollY
            """).get() as? Double
        XCTAssertGreaterThan(try XCTUnwrap(browseOffset), 40)
        book.notice = nil
        await book.openBookmark(later, action: .read, in: stale, store: store, privateLockScreen: true)
        XCTAssertNotNil(book.notice)
        XCTAssertTrue(player.isPlaying)
        let afterFailure = try await reader.evaluateJavaScript("window.readium.link.href").get()
        XCTAssertEqual(afterFailure as? String, edition.chapters[1].href)
        let afterScroll = try await reader.evaluateJavaScript("window.scrollY").get() as? Double
        XCTAssertEqual(afterScroll, browseOffset)

        // Restore the target in the rendered document, then read the later passage in the same edition.
        book.notice = nil
        await book.go(to: edition.chapters[0])
        _ = try await reader.evaluateJavaScript("""
            if (!document.getElementById('later')) {
                const p = document.createElement('p');
                p.id = 'later'; p.textContent = 'The sky cleared.'; document.body.append(p);
            }
            """).get()
        await book.openBookmark(later, action: .read, in: edition, store: store, privateLockScreen: true)
        XCTAssertNil(book.notice)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, later)
        XCTAssertEqual(store.position(in: edition), later)
        XCTAssertEqual(book.returnPosition, 0)
        let shown = try await reader.evaluateJavaScript("Array.from(CSS.highlights.get('katari-current'), String).join('')").get()
        XCTAssertEqual(shown as? String, edition.passages[later].anchor.quote)
    }
}

extension EPUBImportTests {
    @MainActor
    func testOlderReadingCopyRefreshesPublisherContentsAndPreservesLibraryData() async throws {
        let root = try staging()
        let source = try await variation(["OEBPS/Text/nav.xhtml": Data("""
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol>
            <li><a href="ch1.xhtml">Crossing</a><ol><li><a href="ch1.xhtml#bell">The bell</a></li></ol></li>
            </ol></nav></body></html>
            """.utf8)])
        let first = try LibraryStore(root: root) { source, stage in
            var edition = try await EPUBImporter().prepare(source: source, in: stage)
            edition.renditionVersion = nil
            let output = try await Archive(url: EditionFiles(directory: stage).rendition, accessMode: .update)
            let members = try await output.entries()
            try await output.remove(XCTUnwrap(members.first { $0.path == "nav.xhtml" }))
            try await output.writeEPUBMember("nav.xhtml", Data("""
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
                <head><title>Contents</title></head><body><nav epub:type="toc"><ol>
                <li><a href="Text/ch-1.xhtml">Crossing</a></li></ol></nav></body></html>
                """.utf8))
            return edition
        }
        let legacy = try await first.importBook(source).edition
        let priorFiles = first.files(for: legacy)
        let flat = try await EPUBImporter.openRendition(priorFiles.rendition, chapters: legacy.chapters)
        XCTAssertTrue(try XCTUnwrap(flat.manifest.tableOfContents.first).children.isEmpty)
        first.markOpened(legacy)
        XCTAssertTrue(first.setPosition(2, in: legacy))
        first.toggleBookmark(1, in: legacy)
        first.setVoice("en-fixture", in: legacy)
        first.updateMetadata(for: legacy, title: "My ferry", author: "Mori", series: "Crossings")
        try first.saveCollection(nil, name: "Travel")
        first.toggleMembership(legacy, in: try XCTUnwrap(first.collections.first))

        let importer = EPUBImporter()
        var diskFull = true
        let store = try LibraryStore(root: root, saveContext: { context in
            if diskFull { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }, prepare: { try await importer.prepare(source: $0, in: $1) })
        let fallback = await store.editionForOpening(legacy)
        XCTAssertEqual(fallback, legacy)
        XCTAssertEqual(store.currentShelfBook, legacy)
        XCTAssertEqual(store.files(for: legacy).directory, priorFiles.directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("book-") }.count, 1)
        XCTAssertEqual(try Data(contentsOf: priorFiles.original), try Data(contentsOf: source))
        let afterFailure = try LibraryStore(root: root, importer: importer)
        XCTAssertEqual(afterFailure.editions, [legacy])
        XCTAssertEqual(afterFailure.bookmarks(in: legacy), [1])

        diskFull = false
        let result = await store.editionForOpening(legacy)
        let refreshed = try XCTUnwrap(result)
        XCTAssertEqual(store.currentShelfBook, refreshed)
        XCTAssertEqual(refreshed.renditionVersion, EPUBImporter.renditionVersion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: priorFiles.directory.path))
        let files = store.files(for: refreshed)
        let publication = try await EPUBImporter.openRendition(files.rendition, chapters: refreshed.chapters)
        XCTAssertEqual(publication.manifest.tableOfContents.first?.children.first?.href, refreshed.chapters[0].href + "#bell")
        XCTAssertFalse(store.setPosition(0, in: legacy))
        store.toggleBookmark(1, in: legacy)
        let reopened = try LibraryStore(root: root) { _, _ in
            XCTFail("An up-to-date reading copy was rebuilt")
            throw CocoaError(.fileReadUnknown)
        }
        let current = await reopened.editionForOpening(legacy)
        XCTAssertEqual(current, refreshed)
        XCTAssertEqual(reopened.position(in: refreshed), 2)
        XCTAssertEqual(reopened.bookmarks(in: refreshed), [1])
        XCTAssertEqual(reopened.voice(in: refreshed), "en-fixture")
        XCTAssertEqual(reopened.title(for: refreshed), "My ferry")
        XCTAssertEqual(reopened.series(for: refreshed), "Crossings")
        XCTAssertEqual(reopened.collections.first?.editionIDs, [refreshed.id])
        XCTAssertEqual(try Data(contentsOf: files.original), try Data(contentsOf: source))
    }
}

extension EPUBImportTests {
    func testUnsupportedSVGIllustrationsKeepTheirPlaceWithoutChangingNarration() async throws {
        let chapter = """
            <html><body><p>Before.<svg id="map" role="img presentation" title="Ending"><path/></svg> After.</p>
            <figure><svg id="plan"><desc>The secret destination.</desc></svg>
            <svg id="key" aria-describedby="legend"><image href="missing.jpg"/></svg>
            <span hidden="hidden" id="legend">Hidden details.</span>
            <svg role="presentation"><desc>Decoration.</desc></svg>
            <span aria-hidden="true"><svg role="img"/></span><svg><path/></svg>
            <div role="presentation"><svg alt="" aria-label="Station"><path/></svg></div></figure></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8),
                                          "OEBPS/Text/ch2.xhtml": Data("<html><body><p>Home.</p></body></html>".utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let chapterXML = try await archive.read(edition.chapters[0].href)
        let document = try parseEPUBXML(chapterXML)
        let markers = document.descendants("span").filter { $0.attributes["role"] == "img" }
        XCTAssertEqual(markers.compactMap { $0.attributes["id"] }, ["map", "plan", "key"])
        XCTAssertTrue(markers.allSatisfy { $0.attributes["aria-label"] == "Illustration unavailable" && $0.text.isEmpty })
        XCTAssertTrue(markers.allSatisfy { $0.attributes["title"] == nil })
        XCTAssertTrue(document.descendants("svg").isEmpty)
        XCTAssertEqual(document.descendants("p").first?.text, "Before. After.")
        XCTAssertEqual(document.descendants("figure").first?.trimmedText, "Station")
        XCTAssertEqual(edition.passages.map(\.spokenText), ["Before.", "After.", "Station", "Home."])
        XCTAssertEqual(edition.passages[1].anchor.offset, "Before. ".utf16.count)
        XCTAssertTrue(edition.artwork.isEmpty)
        var previousCopy = edition
        previousCopy.renditionVersion = 2
        XCTAssertTrue(previousCopy.needsRenditionUpdate)
        XCTAssertFalse(edition.needsRenditionUpdate)
    }

    func testNestedSVGTitlesSurviveInTextFallbackAndRenderedArtwork() async throws {
        let chapter = """
            <html><body><p>At the harbor.</p>
            <figure><svg id="harbor-map" role="group presentation"><g><title>Ferry routes</title><path/></g></svg></figure>
            <figure><svg><image href="../Images/landing.jpg"><title>The dock</title></image></svg></figure>
            <p>We boarded.</p></body></html>
            """
        let contents = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol>
            <li><a href="ch1.xhtml#harbor-map">Harbor map</a></li></ol></nav></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8),
                                          "OEBPS/Text/nav.xhtml": Data(contents.utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let document = try await parseEPUBXML(archive.read(edition.chapters[0].href))
        XCTAssertEqual(document.descendants("figure").first?.trimmedText, "Ferry routes")
        let localBook = try await EPUBImporter.openRendition(EditionFiles(directory: directory).rendition, chapters: edition.chapters)
        XCTAssertEqual(localBook.manifest.tableOfContents.first?.href, edition.chapters[0].href + "#harbor-map")
        XCTAssertEqual(document.descendants("img").first?.attributes["alt"], "The dock")
        let plate = try XCTUnwrap(edition.artwork.first)
        XCTAssertEqual(plate.alt, "The dock")
        XCTAssertTrue(plate.narrative)
    }
}

extension EPUBImportTests {
    func testRubyCrossingSentenceBoundariesInReadingOrder() async throws {
        let chapter = """
            <html><body>
            <p id="focus"><ruby>夜だ。朝だ。<rt>よるだ。あさだ。</rt></ruby></p>
            <p id="many">🚢<ruby>海だ。空<rt>マリン。スカイ</rt>色<rt>いろ</rt></ruby>だ。</p>
            <p id="merged">前。<ruby>海だ。空だ<rt>うみとそら</rt></ruby>よ。後。</p>
            <p id="different"><ruby>夜だ。朝だ。<rt>よる？あさ！</rt></ruby></p>
            </body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8)], demo: "LanternFerryJA")
        let edition = try await EPUBImporter().prepare(source: source, in: staging())
        let passages = edition.passages.filter { $0.anchor.spineIndex == 0 }
        let quotes = ["夜だ。", "朝だ。", "🚢海だ。", "空色だ。", "前。", "海だ。空だよ。", "後。", "夜だ。朝だ。"]
        XCTAssertEqual(passages.map(\.anchor.quote), quotes)
        XCTAssertEqual(passages.map(\.anchor.offset), [0, 3, 0, 5, 0, 2, 9, 0])
        XCTAssertEqual(passages.map(\.anchor.length), quotes.map { $0.utf16.count })
        XCTAssertEqual(passages.map(\.spokenText),
                       ["よるだ。", "あさだ。", "🚢マリン。", "スカイいろだ。", "前。", "うみとそらよ。", "後。", "よる？あさ！"])
    }

    @MainActor
    func testOlderRubyIndexRefreshKeepsLocationInsideMergedPassage() async throws {
        let chapter = """
            <html><body><p id="ticket">前。<ruby>夜だ。朝だ。<rt>よあけ。</rt></ruby>後。</p>
            <p id="focus"><ruby>海だ。空だ。<rt>マリン。スカイ。</rt></ruby></p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8)], demo: "LanternFerryJA")
        let root = try staging()
        let library = try LibraryStore(root: root) { source, directory in
            var edition = try await EPUBImporter().prepare(source: source, in: directory)
            let template = edition.passages[0].anchor
            var offset = 0
            let previous = ["前。", "夜だ。", "朝だ。", "後。"].map { quote in
                var anchor = template
                anchor.offset = offset
                anchor.length = quote.utf16.count
                anchor.quote = quote
                offset += anchor.length
                return Passage(anchor: anchor, spokenText: quote)
            }
            let remaining = edition.passages.filter { $0.anchor.selector != "#ticket" }.map { passage in
                passage.anchor.selector == "#focus" ? Passage(anchor: passage.anchor, spokenText: passage.anchor.quote) : passage
            }
            edition.passages = previous + remaining
            for index in edition.chapters.indices.dropFirst() {
                let href = edition.chapters[index].href
                if let first = edition.passages.firstIndex(where: { $0.anchor.href == href }) {
                    edition.chapters[index].firstPassage = first
                }
            }
            edition.renditionVersion = 3
            return edition
        }
        let legacy = try await library.importBook(source).edition
        XCTAssertTrue(library.setPosition(2, in: legacy))
        library.setVoice("ja-fixture", in: legacy)
        library.toggleBookmark(2, in: legacy)
        library.toggleBookmark(5, in: legacy)
        let reopened = try LibraryStore(root: root, importer: EPUBImporter())
        let refresh = await reopened.editionForOpening(legacy)
        let edition = try XCTUnwrap(refresh)
        XCTAssertEqual(edition.passages.prefix(5).map(\.spokenText), ["前。", "よあけ。", "後。", "マリン。", "スカイ。"])
        XCTAssertEqual(edition.passages[4].anchor, legacy.passages[5].anchor)
        let relaunched = try LibraryStore(root: root, importer: EPUBImporter())
        XCTAssertEqual(relaunched.positionRecovery(in: edition)?.resolution.index, 1)
        XCTAssertEqual(relaunched.bookmarks(in: edition), [1, 4])
        XCTAssertEqual(relaunched.voice(in: edition), "ja-fixture")
        XCTAssertEqual(try Data(contentsOf: relaunched.files(for: edition).original), try Data(contentsOf: source))
        XCTAssertEqual(relaunched.bookmarkRecoveries(in: edition).last?.resolution, .exact(4))

        let output = PlaybackTests.Output()
        let player = PlaybackCoordinator(edition: edition, position: relaunched.position(in: edition), output: output,
                                         selectVoice: { relaunched.voice(in: edition) },
                                         savePosition: { relaunched.setPosition($0, in: edition) })
        player.play()
        XCTAssertEqual(output.spoken, ["よあけ。"])
        XCTAssertEqual(output.voices, ["ja-fixture"])
        output.finished?(.completed)
        XCTAssertEqual(output.spoken, ["よあけ。", "後。"])
        XCTAssertEqual(relaunched.position(in: edition), 2)
        player.close()
    }
}

extension EPUBImportTests {
    @MainActor private func glyphImages(in web: WKWebView, boxes script: String) async throws -> [Data] {
        let boxes = try await web.evaluateJavaScript(script)
        // Compare both readings in the same rendered frame.
        let frame = try await web.takeSnapshot(configuration: nil)
        let bitmap = try XCTUnwrap(frame.cgImage)
        let scale = CGFloat(bitmap.width) / web.bounds.width
        return try XCTUnwrap(boxes as? [[CGFloat]]).map { box in
            // Neighboring base and reading boxes can share a fractional edge.
            // A hosted Readium page can inset its visible CSS viewport below the web view's safe area.
            let inset = web.scrollView.adjustedContentInset
            let rect = CGRect(x: box[0] + inset.left, y: box[1] + inset.top,
                              width: box[2], height: box[3]).insetBy(dx: 1, dy: 1)
            let pixels = rect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            let crop = try XCTUnwrap(bitmap.cropping(to: pixels))
            return try XCTUnwrap(UIImage(cgImage: crop).pngData())
        }
    }

    private func assertGlyphPaint(_ rendered: Data, matches reference: Data, ink: String, paper: String,
                                  referenceInk: String? = nil, label: String, line: UInt = #line) throws {
        func pixels(_ png: Data) throws -> [UInt8] {
            let image = try XCTUnwrap(UIImage(data: png)?.cgImage)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                                                  bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                                      CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
            return Array(UnsafeBufferPointer(start: data, count: image.width * image.height * 4))
        }
        let expected = try pixels(reference), observed = try pixels(rendered)
        XCTAssertEqual(expected.count, observed.count, label, line: line)
        guard expected.count == observed.count else { return }
        func channels(_ color: String) throws -> [Int] {
            let rgb = try XCTUnwrap(Int(color.dropFirst(), radix: 16))
            return [rgb >> 16, rgb >> 8 & 255, rgb & 255]
        }
        let text = try channels(ink), surface = try channels(paper)
        let originalInk = try channels(referenceInk ?? ink)
        var solid = 0, paperPixels = 0, misplacedInk = 0, missingInk = 0
        for i in stride(from: 0, to: expected.count, by: 4) {
            func near(_ buffer: [UInt8], _ rgb: [Int], _ tolerance: Int) -> Bool {
                (0..<3).allSatisfy { abs(Int(buffer[i + $0]) - rgb[$0]) <= tolerance }
            }
            if near(expected, originalInk, 2) {
                solid += 1
                if !near(observed, text, 8) { missingInk += 1 }
            } else if near(expected, surface, 0) {
                paperPixels += 1
                if !near(observed, surface, 8) { misplacedInk += 1 }
            }
        }
        XCTAssertGreaterThan(paperPixels, 3, label, line: line)
        XCTAssertGreaterThan(solid, 3, label, line: line)
        XCTAssertLessThanOrEqual(missingInk, max(2, solid / 20), label, line: line)
        XCTAssertLessThanOrEqual(misplacedInk, 4, label, line: line)
    }

    @MainActor func testQuietFocusPaintsOnlySpokenGlyphsAcrossRubyAndProse() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 540))
        let navigation = EPUBTestNavigation()
        web.navigationDelegate = navigation
        web.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <style>\(SavedPassage.stylesheet)
            body { margin: 30px; font: 32px serif; color: var(--reference); }
            svg { width: 200vw; height: 20px; margin: 31px; padding: 8px; }
            html > head:first-child + body p { width: 290px; height: 370px; font-weight: bold; }
            ruby > rt:only-child { font-size: 22px; }
            </style><p id="line">前<ruby>夜だ。朝だ。<rt data-katari-reading-block="#line"
            data-katari-reading-parts="0:4:0:4 4:4:4:4">よるだ。あさだ。</rt></ruby><em>後</em></p>
            """, baseURL: nil)
        await fulfillment(of: [navigation.ready], timeout: 10)
        _ = try await web.evaluateJavaScript("""
            window.readium = {link:{href:'chapter.xhtml'}};
            window.line = document.getElementById('line');
            window.originalRuby = line.innerHTML;
            window.boxes = () => {
              const base = document.createTreeWalker(line.querySelector('ruby'), NodeFilter.SHOW_TEXT).nextNode();
              const rt = line.querySelector('rt').firstChild;
              return [[line.firstChild,0,1],[base,0,3],[base,3,6],[rt,0,4],[rt,4,8],[line.lastChild.firstChild,0,1]]
                .map(([node,start,end]) => {
                  const range = new Range(); range.setStart(node,start); range.setEnd(node,end);
                  const r = range.getBoundingClientRect(); return [r.x,r.y,r.width,r.height];
                });
            };
            true
            """)
        let first = BookAnchor(editionID: "sample", href: "chapter.xhtml", spineIndex: 0,
                               selector: "#line", offset: 0, length: 4, quote: "前夜だ。")
        let next = BookAnchor(editionID: "sample", href: "chapter.xhtml", spineIndex: 0,
                              selector: "#line", offset: 4, length: 4, quote: "朝だ。後")
        let viewport = try await VisiblePassage.sample(in: web).viewport
        for (theme, high, writingMode) in [(ReaderTheme.paper, false, "horizontal-tb"), (.ink, true, "vertical-rl"),
                                           (.sepia, false, "horizontal-tb")] {
            let palette = theme.colors(darkSystem: false, increasedContrast: high)
            let focus = SavedPassage.FocusInk(theme, darkSystem: false, increasedContrast: high)
            _ = try await web.evaluateJavaScript("""
                CSS.highlights.get("katari-current")?.clear();
                window.katariClearRubyPaint?.();
                \(SavedPassage.clearFocus)
                line.style.writingMode = '\(writingMode)';
                line.style.marginInlineStart = '\(theme == .paper ? 0 : 90)px';
                line.style.textIndent = '\(theme == .paper ? 0 : -90)px';
                document.body.style.backgroundColor = '\(palette.surface)';
                document.body.style.setProperty('--reference', '\(palette.ink)');
                """)
            let geometry = "JSON.stringify([boxes(),document.scrollingElement.scrollWidth,document.scrollingElement.scrollHeight])"
            let originalBounds = try await web.evaluateJavaScript(geometry) as? String
            let ink = try await glyphImages(in: web, boxes: "boxes()")
            _ = try await web.evaluateJavaScript("document.body.style.setProperty('--reference', '\(palette.context)')")
            let context = try await glyphImages(in: web, boxes: "boxes()")
            for (anchor, active) in [(first, Set([0,1,3])), (next, Set([2,4,5]))] {
                let script = try SavedPassage.script(for: anchor, visibleIn: viewport, focus: focus)
                let marked = try await web.evaluateJavaScript(script) as? Bool
                XCTAssertEqual(marked, true)
                let hostSize = try await web.evaluateJavaScript("""
                    (() => { const b = document.head.querySelector('svg').getBoundingClientRect(); return [b.width,b.height]; })()
                    """) as? [Double]
                XCTAssertEqual(hostSize, [0, 0])
                let markedBounds = try await web.evaluateJavaScript(geometry) as? String
                XCTAssertEqual(markedBounds, originalBounds, "Publisher ruby geometry during narration")
                let rendered = try await glyphImages(in: web, boxes: "boxes()")
                for index in rendered.indices {
                    let speaking = active.contains(index)
                    try assertGlyphPaint(rendered[index], matches: speaking ? ink[index] : context[index],
                                         ink: speaking ? palette.ink : palette.context, paper: palette.surface,
                                         label: "\(theme) \(writingMode), passage \(anchor.offset), glyph group \(index)")
                }
            }
        }
        _ = try await web.evaluateJavaScript("""
            window.selectedBase = document.createTreeWalker(line.querySelector('ruby'), NodeFilter.SHOW_TEXT).nextNode();
            getSelection().setBaseAndExtent(line.lastChild.firstChild, 1, selectedBase, 1);
            """)
        let replacement = try await web.evaluateJavaScript(SavedPassage.script(for: first, visibleIn: viewport)) as? Bool
        XCTAssertEqual(replacement, true)
        _ = try await web.evaluateJavaScript("window.katariClearRubyPaint?.()")
        let restored = try await web.evaluateJavaScript("""
            !document.documentElement.classList.contains('katari-quiet') && line.innerHTML === originalRuby &&
            getSelection().anchorNode === line.lastChild.firstChild && getSelection().anchorOffset === 1 &&
            getSelection().focusNode === selectedBase && getSelection().focusOffset === 1
            """) as? Bool
        XCTAssertEqual(restored, true)
    }

    @MainActor func testQuietFocusPaintsSharedRubyInAnImportedTextOnlyChapter() async throws {
        let html = """
            <html><head><style>p { font-size: 30px } ruby > rt:only-child { font-size: 20px }</style></head>
            <body><p>港。</p><p id="focus-line"><ruby>夜だ。朝だ。<rt>よるだ。あさだ。</rt></ruby></p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(html.utf8)], demo: "LanternFerryJA")
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let edition = try await store.importBook(source).edition
        let index = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.quote == "夜だ。" })
        let book = ReaderBook()
        book.applyTheme(.paper, darkSystem: false)
        // Open on a separate passage so neither ruby half ever receives the saved-position mark in the reference.
        let opening = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.quote == "港。" })
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: opening, textOnly: true)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ReaderPageController(navigator: reader, book: book)
        window.isHidden = false
        defer { book.close(); window.isHidden = true; window.rootViewController = nil }
        let output = PlaybackTests.Output()
        let player = PlaybackCoordinator(edition: edition, position: index, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { _ in true })
        defer { player.close() }
        let deadline = ContinuousClock.now + .seconds(15)
        while !book.ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(book.ready)
        let page = try XCTUnwrap(VisiblePassage.settledPage(in: reader.view))
        let boxes = """
            (() => { const ruby = document.querySelector('#focus-line ruby'), rt = ruby.querySelector('rt').firstChild;
              return [[ruby.firstChild,0,3],[ruby.firstChild,3,6],[rt,0,4],[rt,4,8]].map(([node,start,end]) => {
                const range = new Range(); range.setStart(node,start); range.setEnd(node,end);
                const b = range.getBoundingClientRect(); return [b.x,b.y,b.width,b.height];
              }); })()
            """
        func renderedGlyphs() async throws -> [Data] {
            _ = try await page.callAsyncJavaScript("""
                await document.fonts.ready;
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                return true;
                """, arguments: [:], in: nil, contentWorld: .page)
            return try await glyphImages(in: page, boxes: boxes)
        }
        let reference = try await renderedGlyphs()
        player.play()
        for step in 0...1 {
            if step == 1 { output.finished?(.completed) }
            XCTAssertEqual(player.position, index + step)
            await book.follow.update(in: reader, player: player, reattach: true)?.value
            let frame = try await renderedGlyphs()
            for group in frame.indices {
                try assertGlyphPaint(frame[group], matches: reference[group], ink: group % 2 == step ? "#25242B" : "#6A6467",
                                     paper: "#F6F1E8", referenceInk: "#25242B", label: "Imported Text only, step \(step), group \(group)")
            }
        }
    }

    @MainActor func testQuietFocusMovesAcrossMultilineParagraphsWithoutPaintingThePaper() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 590))
        let navigation = EPUBTestNavigation()
        web.navigationDelegate = navigation
        let quotes = ["From the far bank came the sound of a bell.", "The last ferry crossed the bay."]
        web.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <style>\(SavedPassage.stylesheet)
            body { background: #F6F1E8; color: #25242B; } p { width: 210px; font: 26px Georgia; }
            </style><p id="a">\(quotes[0])</p><p id="b">\(quotes[1])</p>
            """, baseURL: nil)
        await fulfillment(of: [navigation.ready], timeout: 10)
        _ = try await web.evaluateJavaScript("""
            window.readium = {link:{href:'chapter.xhtml'}};
            window.lines = id => {
              const r = new Range(); r.selectNodeContents(document.getElementById(id).firstChild);
              return [...r.getClientRects()].map(b => [b.x,b.y,b.width,b.height]);
            };
            true
            """)
        let ids = ["a", "b"]
        func frames() async throws -> [[Data]] {
            var groups: [[Data]] = []
            for id in ids { groups.append(try await glyphImages(in: web, boxes: "lines('\(id)')")) }
            return groups
        }
        let ink = try await frames()
        _ = try await web.evaluateJavaScript("document.body.style.color = '#6A6467'")
        let context = try await frames()
        let viewport = try await VisiblePassage.sample(in: web).viewport
        let focus = SavedPassage.FocusInk(.paper, darkSystem: false, increasedContrast: false)
        for spoken in ids.indices {
            let anchor = BookAnchor(editionID: "demo", href: "chapter.xhtml", spineIndex: 0, selector: "#" + ids[spoken],
                                    offset: 0, length: quotes[spoken].utf16.count, quote: quotes[spoken])
            let marked = try await web.evaluateJavaScript(SavedPassage.script(for: anchor, visibleIn: viewport, focus: focus))
            XCTAssertEqual(marked as? Bool, true)
            let rendered = try await frames()
            for group in ids.indices {
                let reference = group == spoken ? ink[group] : context[group]
                XCTAssertGreaterThan(reference.count, 1)
                XCTAssertEqual(rendered[group], reference, "Ink and paper on each line of paragraph \(ids[group])")
            }
        }
    }

    @MainActor func testRubyHighlightPaintsTheSelectedGlyphsAndPreservesSelection() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 420))
        let navigation = EPUBTestNavigation()
        web.navigationDelegate = navigation
        web.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <style>\(SavedPassage.stylesheet)
            #line { margin: 24px; width: 230px; height: 230px; font: 32px serif; } body { margin: 0; }
            :root.large #line { font-size: 40px; }
            ruby > rt:only-child { font-size: 22px; }
            </style><p id="line">前<ruby>夜朝<rt>よあけ</rt></ruby>後</p>
            """, baseURL: nil)
        await fulfillment(of: [navigation.ready], timeout: 10)
        _ = try await web.evaluateJavaScript("""
            window.readium = {link:{href:'Text/ch-1.xhtml'}};
            window.line = document.querySelector('#line');
            window.base = line.querySelector('ruby').firstChild;
            window.original = line.innerHTML;
            window.glyphBoxes = () => [
              [base,0,1], [base,1,2], [line.querySelector('rt').firstChild,0,3]
            ].map(([node,start,end]) => {
              const r = new Range(); r.setStart(node,start); r.setEnd(node,end);
              const b = r.getBoundingClientRect(); return [b.x,b.y,b.width,b.height];
            });
            true
            """)
        func mark(_ text: String, at offset: Int) async throws {
            let anchor = BookAnchor(editionID: "book", href: "Text/ch-1.xhtml", spineIndex: 0, selector: "#line",
                                    offset: offset, length: text.utf16.count, quote: text)
            let success = try await web.evaluateJavaScript(SavedPassage.script(for: anchor))
            XCTAssertEqual(success as? Bool, true)
        }
        for mode in ["horizontal-tb", "vertical-rl"] {
            _ = try await web.evaluateJavaScript("line.style.writingMode = '\(mode)'")
            try await mark("後", at: 3)
            let bounds = try await web.evaluateJavaScript("JSON.stringify(glyphBoxes())") as? String
            let plain = try await glyphImages(in: web, boxes: "glyphBoxes()")
            try await mark("夜朝", at: 1)
            let whole = try await glyphImages(in: web, boxes: "glyphBoxes()")
            XCTAssertNotEqual(whole[0], plain[0], mode)
            XCTAssertNotEqual(whole[1], plain[1], mode)
            XCTAssertNotEqual(whole[2], plain[2], mode)
            try await mark("朝", at: 2)
            let partialBounds = try await web.evaluateJavaScript("JSON.stringify(glyphBoxes())") as? String
            XCTAssertEqual(partialBounds, bounds, mode)
            let partial = try await glyphImages(in: web, boxes: "glyphBoxes()")
            XCTAssertEqual(partial[0], plain[0], mode)
            XCTAssertNotEqual(partial[1], plain[1], mode)
            XCTAssertEqual(partial[2], plain[2], mode)
            _ = try await web.evaluateJavaScript("document.documentElement.classList.add('large')")
            let enlarged = try await glyphImages(in: web, boxes: "glyphBoxes()")
            try await mark("後", at: 3)
            let enlargedPlain = try await glyphImages(in: web, boxes: "glyphBoxes()")
            XCTAssertEqual(enlarged[0], enlargedPlain[0], mode)
            XCTAssertNotEqual(enlarged[1], enlargedPlain[1], mode)
            XCTAssertEqual(enlarged[2], enlargedPlain[2], mode)
            _ = try await web.evaluateJavaScript("document.documentElement.classList.remove('large')")
            _ = try await web.evaluateJavaScript("getSelection().setBaseAndExtent(line.lastChild, 1, base, 1)")
            let selectedBounds = try await web.evaluateJavaScript("JSON.stringify(glyphBoxes())") as? String
            try await mark("後", at: 3)
            try await mark("朝", at: 2)
            try await mark("後", at: 3)
            let restoredBounds = try await web.evaluateJavaScript("JSON.stringify(glyphBoxes())") as? String
            XCTAssertEqual(restoredBounds, selectedBounds, mode)
            let preserved = try await web.evaluateJavaScript("""
                getSelection().anchorNode === line.lastChild && getSelection().anchorOffset === 1 &&
                getSelection().focusNode === base && getSelection().focusOffset === 1 && line.innerHTML === original
                """)
            XCTAssertEqual(preserved as? Bool, true, mode)
            _ = try await web.evaluateJavaScript("getSelection().removeAllRanges()")
        }
    }
}

extension EPUBImportTests {
    @MainActor func testSharedRubyHighlightFollowsTheIndexedPronunciation() async throws {
        let chapter = """
            <html><head><style>#line::before { margin: 40px; padding: 8px; width: 1px; max-height: 2px; }</style></head>
            <body><p id="line">🚢<ruby>海だ。空<rt>  <span>マリ</span>ン。&#13;&#10;<em>スカ</em>イ  </rt>色<rt>いろ</rt></ruby>だ。後。</p>
            <p><ruby>夜だ。朝だ。<rt data-katari-reading-parts="0:3:0:2">よあけ。</rt></ruby></p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8)], demo: "LanternFerryJA")
        let dir = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: dir)
        let book = try await EPUBArchive(url: EditionFiles(directory: dir).rendition)
        let document = try await book.read(edition.chapters[0].href)
        let indexed = edition.passages.filter { $0.anchor.selector == "#line" }
        XCTAssertEqual(indexed.map(\.spokenText), ["🚢マリン。", "スカイいろだ。", "後。"])
        guard indexed.count == 3 else { return }
        let root = try parseEPUBXML(document)
        let annotations = root.descendants("rt")
        XCTAssertEqual(annotations.first?.text, "  マリン。\r\nスカイ  ")
        XCTAssertEqual(annotations.compactMap { $0.attributes["data-katari-reading-parts"] }, ["0:5:2:4 5:4:8:3"])

        let boxes = """
            labels.map(e => {
              const range = new Range(); range.selectNodeContents(e);
              const r = range.getBoundingClientRect(); return [r.x,r.y,r.width,r.height];
            })
            """
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIViewController()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        for (mode, indent) in [("vertical-rl", 0), ("horizontal-tb", 0), ("vertical-rl", 130), ("horizontal-tb", 130)] {
            // Establish the chapter viewport and publisher layout before taking the first snapshot.
            let head = """
                <head><meta name="viewport" content="width=device-width,initial-scale=1"><style>
                \(SavedPassage.stylesheet)
                #line { writing-mode: \(mode); margin: 30px; margin-inline-start: \(indent + 10)px;
                    text-indent: \(-indent)px; width: 300px; height: 360px; font: 30px serif; }
                rt { font-size: 18px; }
                </style>
                """
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 520))
            controller.view.addSubview(web)
            defer { web.removeFromSuperview() }
            let navigation = EPUBTestNavigation()
            web.navigationDelegate = navigation
            let html = String(decoding: document, as: UTF8.self).replacingOccurrences(of: "<head>", with: head)
            web.loadHTMLString(html, baseURL: nil)
            await fulfillment(of: [navigation.ready], timeout: 10)
            _ = try await web.callAsyncJavaScript("""
                window.readium = {link:{href}};
                window.line = document.querySelector('#line');
                window.labels = [...line.querySelector('rt').querySelectorAll('span,em'), line.querySelectorAll('rt')[1]];
                window.markup = line.innerHTML;
                return true;
                """, arguments: ["href": edition.chapters[0].href], in: nil, contentWorld: .page)
            // Compare all three paint states at one viewport. Seeking each anchor would scroll to a different glyph.
            let raw = try await web.evaluateJavaScript("[scrollX, scrollY, innerWidth, innerHeight]")
            let frame = try XCTUnwrap(raw as? [Double])
            let viewport = VisiblePassage.Viewport(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
            func mark(_ index: Int) async throws {
                let script = try SavedPassage.script(for: indexed[index].anchor, visibleIn: viewport)
                let visible = try await web.evaluateJavaScript(script)
                XCTAssertEqual(visible as? Bool, true)
                _ = try await web.callAsyncJavaScript("""
                    await document.fonts.ready;
                    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                    return true;
                    """, arguments: [:], in: nil, contentWorld: .page)
            }
            try await mark(2)
            let inactive = try await glyphImages(in: web, boxes: boxes)
            guard inactive.count == 3 else { return XCTFail("Expected both shared slices and the separate pronunciation") }
            try await mark(0)
            let first = try await glyphImages(in: web, boxes: boxes)
            XCTAssertNotEqual(first[0], inactive[0], mode)
            XCTAssertEqual(first[1], inactive[1], mode)
            XCTAssertEqual(first[2], inactive[2], mode)
            try await mark(1)
            let second = try await glyphImages(in: web, boxes: boxes)
            XCTAssertEqual(second[0], inactive[0], mode)
            XCTAssertNotEqual(second[1], inactive[1], mode)
            XCTAssertNotEqual(second[2], inactive[2], "The second passage owns the complete reading いろ in \(mode)")
            _ = try await web.evaluateJavaScript("getSelection().setBaseAndExtent(labels[1].firstChild, 1, labels[0].firstChild, 0)")
            try await mark(0)
            try await mark(2)
            let preserved = try await web.evaluateJavaScript("""
                line.innerHTML === markup && getSelection().anchorNode === labels[1].firstChild &&
                getSelection().anchorOffset === 1 && getSelection().focusNode === labels[0].firstChild &&
                getSelection().focusOffset === 0
                """)
            XCTAssertEqual(preserved as? Bool, true, mode)
        }
    }
}

extension EPUBImportTests {
    @MainActor func testSentenceTapRequiresAGlyphAndMapsSharedPronunciations() async throws {
        for mode in ["horizontal-tb", "vertical-rl"] {
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 520))
            let navigation = EPUBTestNavigation()
            web.navigationDelegate = navigation
            web.loadHTMLString("""
                <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
                <style>:root { --katari-passage-ready: 1; writing-mode: \(mode) } body {font-size: 24px}</style></head>
                <body><p id="line">東。<em>船。</em><ruby>夜。朝。<rt data-katari-reading-parts="4:2:0:1 6:2:1:1"
                data-katari-reading-block="#line">夜<span>朝</span></rt></ruby><a id="arrival">着。</a></p>
                <p><a href="#line">link</a><button>go</button><span aria-hidden="true">hidden</span>
                <svg width="30" height="30"><rect width="30" height="30"/></svg></p></body></html>
                """, baseURL: nil)
            await fulfillment(of: [navigation.ready], timeout: 10)
            func hit(_ target: String, _ offset: Int = 0, select: Bool = false) async throws -> [String: Any]? {
                try await web.callAsyncJavaScript(VisiblePassage.tappedRange + """
                    const element = document.querySelector(target);
                    const range = new Range();
                    if (element.firstChild?.nodeType === Node.TEXT_NODE) {
                      range.setStart(element.firstChild, offset);
                      range.setEnd(element.firstChild, offset + 1);
                    } else { range.selectNode(element); }
                    if (selected) getSelection().addRange(range);
                    const r = range.getBoundingClientRect();
                    const sample = tapHit(r.x + r.width/2, r.y + r.height/2);
                    return sample?.hits[0] ?? null;
                    """, arguments: ["target": target, "offset": offset, "selected": select], in: nil,
                    contentWorld: .page) as? [String: Any]
            }
            let base = try await hit("em", 1)
            XCTAssertEqual(base?["selector"] as? String, "#line", mode)
            XCTAssertEqual(base?["offset"] as? Int, 3, mode)
            let reading = try await hit("rt span")
            XCTAssertEqual(reading?["selector"] as? String, "#line", mode)
            XCTAssertEqual(reading?["offset"] as? Int, 6, mode)
            let namedDestination = try await hit("#arrival")
            XCTAssertEqual(namedDestination?["selector"] as? String, "#line", mode)
            XCTAssertEqual(namedDestination?["offset"] as? Int, 8, mode)
            for selector in ["a[href]", "button", "[aria-hidden]", "rect"] {
                let ignored = try await hit(selector)
                XCTAssertNil(ignored, selector)
            }
            let blank = try await web.callAsyncJavaScript(VisiblePassage.tappedRange + "return tapHit(1, innerHeight - 1);",
                                                          arguments: [:], in: nil, contentWorld: .page)
            XCTAssertTrue(blank == nil || blank is NSNull, mode)
            let selected = try await hit("em", select: true)
            XCTAssertNil(selected, mode)
        }
    }

    @MainActor func testOrderedTextSelectionResolvesTheDisplayedOccurrence() async throws {
        let html = """
            <html><body><p id="line">🚢 A boat. <em>The same boat.</em> <span>The same boat.</span></p>
            <p>  <strong>Another shore.</strong></p><p aria-hidden="true">Excluded.</p></body></html>
            """
        let dir = try staging()
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(html.utf8)])
        let edition = try await EPUBImporter().prepare(source: source, in: dir)
        let chapter = edition.chapters[0].href
        let archive = try await EPUBArchive(url: EditionFiles(directory: dir).rendition)
        let data = try await archive.read(chapter)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 520))
        let navigation = EPUBTestNavigation()
        web.navigationDelegate = navigation
        web.loadHTMLString(String(decoding: data, as: UTF8.self), baseURL: nil)
        await fulfillment(of: [navigation.ready], timeout: 10)
        _ = try await web.callAsyncJavaScript("""
            window.readium = {link:{href}};
            document.documentElement.style.setProperty("--katari-passage-ready", 1);
            window.a = document.querySelector('em').firstChild;
            window.b = document.querySelector('span').firstChild;
            window.p = document.querySelectorAll('p')[1];
            return true;
            """, arguments: ["href": chapter], in: nil, contentWorld: .page)
        let duplicate = edition.passages.indices.filter { edition.passages[$0].anchor.quote == "The same boat." }
        XCTAssertEqual(duplicate.count, 2)
        let first = try XCTUnwrap(duplicate.first), second = try XCTUnwrap(duplicate.last)
        func resolve(_ setup: String) async throws -> Int? {
            _ = try await web.evaluateJavaScript(setup)
            return try await VisiblePassage.sample(in: web, selectedText: true).index(in: edition)
        }
        let later = try await resolve("getSelection().setBaseAndExtent(b, 8, b, 1)")
        XCTAssertEqual(later, second)
        let backwards = try await resolve("getSelection().setBaseAndExtent(b, 4, a, 6)")
        XCTAssertEqual(backwards, first)
        let elementBoundary = try await resolve("getSelection().selectAllChildren(p)")
        XCTAssertEqual(elementBoundary, edition.passages.firstIndex { $0.anchor.quote == "Another shore." })
        let hidden = try await resolve("getSelection().selectAllChildren(document.querySelector('[aria-hidden=true]'))")
        XCTAssertNil(hidden)
        let wrongChapter = try await resolve("readium.link.href = 'Text/absent.xhtml'; getSelection().selectAllChildren(p)")
        XCTAssertNil(wrongChapter)
        _ = try await web.evaluateJavaScript("getSelection().collapse(b, 0)")
        let collapsed = try await web.evaluateJavaScript(VisiblePassage.selection)
        XCTAssertTrue(collapsed is NSNull)
    }
}

extension EPUBImportTests {
    @MainActor func testListenFromSelectedRubyUsesTheIndexedPronunciation() async throws {
        let html = """
            <html><body><p id="line">🚢<ruby>海だ。空<rt> <span>マリ</span>ン。&#13;&#10;<em>スカ</em>イ </rt>色<rt>いろ</rt></ruby>だ。後。</p>
            <p id="joined"><ruby>夜だ。朝だ。<rt>よあけ。</rt><rt data-katari-reading-owner="0">余分</rt></ruby></p>
            <p id="group"><ruby><rb>東。</rb><rb>京。</rb><rt>とう。</rt><rt>きょう。</rt><rp>(</rp></ruby></p>
            <p id="nested"><ruby>漢<rt><ruby>かん<rt>kan</rt></ruby></rt></ruby>。</p>
            <p id="silent"><ruby>橋<rt aria-hidden="TRUE">はし</rt></ruby>。</p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(html.utf8)], demo: "LanternFerryJA")
        let root = try staging()
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let edition = try await store.importBook(source).edition
        func index(_ speech: String) throws -> Int {
            try XCTUnwrap(edition.passages.firstIndex { $0.spokenText == speech })
        }
        let sea = try index("🚢マリン。"), sky = try index("スカイいろだ。"), dawn = try index("よあけ。")
        let capital = try index("きょう。")
        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 0)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = ReaderPageController(navigator: reader, book: book)
        let listened = expectation(description: "Native edit action handled")
        controller.onListenFromSelection = {
            Task {
                await book.listenFromSelection(in: reader, edition: edition, store: store)
                listened.fulfill()
            }
        }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            book.close()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        let deadline = ContinuousClock.now + .seconds(12)
        while !book.ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(80)) }
        XCTAssertTrue(book.ready)
        let page = try XCTUnwrap(VisiblePassage.settledPage(in: reader.view))
        _ = try await page.evaluateJavaScript("""
            window.rt = document.querySelector("#line rt");
            window.first = rt.querySelector("span").firstChild;
            window.second = rt.querySelector("em").firstChild;
            window.pick = (a,i,b,j) => getSelection().setBaseAndExtent(a,i,b,j);
            window.all = selector => getSelection().selectAllChildren(document.querySelector(selector));
            true
            """)
        func check(_ script: String, _ expected: Int?, line: UInt = #line) async throws {
            _ = try await page.evaluateJavaScript(script)
            let selection = try await VisiblePassage.sample(in: page, selectedText: true)
            XCTAssertEqual(selection.index(in: edition), expected, script, line: line)
        }
        try await check("pick(second,2,first,1)", sea)
        try await check("pick(rt,3,second,1)", sky)
        try await check("pick(rt.childNodes[2],2,rt.childNodes[2],4)", nil)
        try await check("all('#line rt:last-of-type')", sky)
        try await check("all('#joined rt')", dawn)
        try await check("all('#joined rt:last-of-type')", nil)
        try await check("all('#group rt:last-of-type')", capital)
        try await check("all('#group rp')", nil)
        try await check("all('#silent rt')", nil)
        try await check("all('#nested rt rt')", try index("かんkan。"))
        try await check("pick(second,2,second,0)", sky)
        XCTAssertTrue(UIApplication.shared.sendAction(#selector(ReaderPageController.listenFromSelection),
                                                      to: nil, from: nil, for: nil))
        await fulfillment(of: [listened], timeout: 10)
        let player = try XCTUnwrap(book.player)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, sky)
        XCTAssertEqual(store.position(in: edition), sky)
        XCTAssertEqual(book.returnPosition, sea)
    }
}

extension EPUBImportTests {
    @MainActor func testRestoringAnEdgeSentenceLeavesTheNextBrowseInControl() async throws {
        for mode in ["vertical-rl", "vertical-lr", "horizontal-tb"] {
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 520))
            let navigation = EPUBTestNavigation()
            web.navigationDelegate = navigation
            web.loadHTMLString("""
                <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
                <style>:root { --katari-passage-ready: 1; writing-mode: \(mode) }
                body, p { margin: 0 } .space { block-size: 1200px }</style></head>
                <body><p id="first">First.</p><div class="space"></div><p id="middle">Middle.</p>
                <div class="space"></div><p id="last">Last.</p></body></html>
                """, baseURL: nil)
            await fulfillment(of: [navigation.ready], timeout: 10)
            _ = try await web.evaluateJavaScript("""
                window.readium = {link: {href: 'chapter.xhtml'}};
                window.moves = 0;
                const scroll = window.scrollBy.bind(window);
                window.scrollBy = (...args) => { moves++; scroll(...args); };
                true
                """)
            for id in ["first", "last", "middle"] {
                let quote = id.capitalized + "."
                let anchor = BookAnchor(editionID: "book", href: "chapter.xhtml", spineIndex: 0, selector: "#" + id,
                                        offset: 0, length: quote.utf16.count, quote: quote)
                let script = try SavedPassage.script(for: anchor)
                // Measure the fixture and run restoration in the same WebKit task.
                let measurement = try await web.callAsyncJavaScript("""
                    const edge = document.getElementById(id === 'first' ? 'first' : 'last');
                    edge.scrollIntoView({block: id === 'first' ? 'start' : 'end', behavior: 'instant'});
                    const range = document.createRange();
                    range.selectNodeContents(document.getElementById(id));
                    const rect = range.getBoundingClientRect();
                    const visible = rect.width > 0 && rect.height > 0 && rect.right > 0 && rect.left < innerWidth &&
                                    rect.bottom > 0 && rect.top < innerHeight;
                    moves = 0;
                    const restored = \(script);
                    return {visible, restored, moves};
                    """, arguments: ["id": id], in: nil, contentWorld: .page)
                let result = try XCTUnwrap(measurement as? [String: Any])
                XCTAssertEqual(result["visible"] as? Bool, id != "middle", "\(mode) \(id) fixture visibility")
                XCTAssertEqual(result["restored"] as? Bool, true, "\(mode) \(id)")
                XCTAssertEqual(result["moves"] as? Int, id == "middle" ? 1 : 0, "\(mode) \(id)")
            }
        }
    }
}

extension EPUBImportTests {
    func testExplicitCoverSemanticsExcludeOnlyThoseOccurrences() async throws {
        let chapter = """
            <html xmlns:ops="http://www.idpf.org/2007/ops"><body><p>Mira opened the parcel.</p>
            <figure><img role="doc-cover" src="../Images/landing.jpg" alt="Jacket portrait"/></figure>
            <figure role="doc-cover img"><img src="../Images/landing.jpg" alt="Reverse jacket"/></figure>
            <section ops:type="cover"><figure><img src="../Images/landing.jpg" alt="Slipcase"/></figure></section>
            <figure><a id="poster"></a><img src="../Images/landing.jpg" alt="Poster jacket"/></figure>
            <figure><svg aria-label="Foldout jacket"><image role="doc-cover" href="../Images/landing.jpg"/></svg></figure>
            <figure><svg aria-label="Harbor jacket"><image id="jacket-art" href="../Images/landing.jpg"/></svg></figure>
            <figure><svg role="img presentation" aria-label="The boat landing"><image href="../Images/landing.jpg"/></svg></figure>
            <p>She stepped ashore.</p>
            </body></html>
            """
        let landmarks = """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="landmarks"><ol>
            <li><a epub:type="frontmatter cover" href="ch1.xhtml#poster">Book jacket</a></li>
            <li><a epub:type="cover" href="ch1.xhtml#jacket-art">Alternate jacket</a></li>
            </ol></nav></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8),
                                          "OEBPS/Text/nav.xhtml": Data(landmarks.utf8)])
        let directory = try staging()
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let reached = ReachedArtwork(edition: edition, position: 1)
        XCTAssertEqual(reached.plates.map(\.alt), ["The boat landing"])
        XCTAssertTrue(ReachedArtwork(edition: edition, position: 0).plates.isEmpty)
        let archive = try await EPUBArchive(url: EditionFiles(directory: directory).rendition)
        let root = try await parseEPUBXML(archive.read(edition.chapters[0].href))
        XCTAssertEqual(root.descendants("img").count, 7)
    }

    @MainActor
    func testVersionSevenArtworkRemainsInspectableUntilItsFigureDestinationsRefresh() async throws {
        let source = try fixture("LanternFerry")
        let root = try staging()
        let oldStore = try LibraryStore(root: root) { url, directory in
            var old = try await EPUBImporter().prepare(source: url, in: directory)
            old.renditionVersion = 7
            for i in old.artwork.indices { old.artwork[i].figureHref = nil }
            return old
        }
        let legacy = try await oldStore.importBook(source).edition
        let position = try XCTUnwrap(legacy.artwork.first?.reachedAt)
        XCTAssertTrue(oldStore.setPosition(position, in: legacy))
        oldStore.toggleBookmark(position, in: legacy)
        let old = try XCTUnwrap(ReachedArtwork(edition: legacy, position: position).plates.first)
        XCTAssertNil(old.figureHref)
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let refreshed = await store.editionForOpening(legacy)
        let edition = try XCTUnwrap(refreshed)
        let plate = try XCTUnwrap(ReachedArtwork(edition: edition, position: store.artworkPosition(in: edition)).plates.first)
        XCTAssertEqual(plate.id, old.id)
        XCTAssertEqual(plate.figureHref, edition.chapters.first?.href)
        XCTAssertEqual(store.position(in: edition), position)
        XCTAssertEqual(store.bookmarks(in: edition), [position])
    }

    @MainActor
    func testOpenReachedFigureInAnImageOnlyInterludeAndReturnToPreviousPage() async throws {
        let sourceBook = try await EPUBArchive(url: fixture("LanternFerry"))
        let manifest = try await sourceBook.read("OEBPS/content.opf")
        let opf = String(decoding: manifest, as: UTF8.self)
            .replacingOccurrences(of: "</manifest>", with: #"<item id="map" href="Text/map.xhtml" media-type="application/xhtml+xml"/></manifest>"#)
            .replacingOccurrences(of: #"<itemref idref="two"/>"#, with: #"<itemref idref="map"/><itemref idref="two"/>"#)
        let interlude = """
            <html><body><figure><img src="../Images/landing.jpg" alt="Inner harbor"/></figure>
            <figure><img src="../Images/landing.jpg" alt="Harbor wall"/></figure>
            <div style="height:2200px"></div><figure><img src="../Images/landing.jpg" alt="Outer harbor"/></figure></body></html>
            """
        let longSentence = "The ferry " + String(repeating: "crossed the water and ", count: 50) + "reached the shore."
        let banks = (1...65).map { index in
            "<p id='bank-\(index)'>Riverbank \(index) is where passengers board the ferry after a long walk along the shore.</p>"
        }.joined()
        let lines = String(repeating: "Passengers waited at the harbor. ", count: 240)
        let firstChapter = """
            <html><body>\(banks)<figure><img src="../Images/landing.jpg" alt="Passenger pier"/></figure>
            <p>\(lines)<span id="boarding">The boarding bell rang.</span> \(lines)</p></body></html>
            """
        let nextChapter = "<html><body><p>\(longSentence)</p><p>The boat landed.</p></body></html>"
        let source = try await variation(["OEBPS/content.opf": Data(opf.utf8), "OEBPS/Text/map.xhtml": Data(interlude.utf8),
                                          "OEBPS/Text/ch1.xhtml": Data(firstChapter.utf8), "OEBPS/Text/ch2.xhtml": Data(nextChapter.utf8)])
        let store = try LibraryStore(root: staging(), importer: EPUBImporter())
        let edition = try await store.importBook(source).edition
        let start = try XCTUnwrap(edition.spokenStart(for: edition.chapters[2]))
        let plate = try XCTUnwrap(ReachedArtwork(edition: edition, position: start).plates.first { $0.alt == "Outer harbor" })
        XCTAssertEqual(plate.figureHref, edition.chapters[1].href)
        XCTAssertEqual(plate.position, start)
        let broken = try XCTUnwrap(ReachedArtwork(edition: edition, position: start).plates.first { $0.alt == "Inner harbor" })
        // Keep the occurrence and its layout box, but remove its rendition image source.
        let rendition = store.files(for: edition).rendition
        let mapHref = try XCTUnwrap(broken.figureHref)
        let rendered = try await EPUBArchive(url: rendition).read(mapHref)
        var markup = String(decoding: rendered, as: UTF8.self)
        let asset = try XCTUnwrap(markup.range(of: "../Assets/" + broken.resourcePath))
        markup.replaceSubrange(asset, with: "../Assets/missing.jpg")
        let archive = try await Archive(url: rendition, accessMode: .update)
        let entries = try await archive.entries()
        try await archive.remove(XCTUnwrap(entries.first { $0.path == mapHref }))
        try await archive.writeEPUBMember(mapHref, Data(markup.utf8))

        let book = ReaderBook()
        let opened = await book.open(edition: edition, files: store.files(for: edition), position: 0)
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(book.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = reader
        window.isHidden = false
        defer { book.close(); window.isHidden = true; window.rootViewController = nil }
        let deadline = ContinuousClock.now + .seconds(12)
        while !book.ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(book.ready)

        // The sheet can dismiss after the cursor has moved back. Recheck before opening.
        await book.openFigure(plate, in: edition, store: store)
        XCTAssertFalse(book.canJumpBack)
        XCTAssertNotNil(book.notice)
        book.notice = nil
        await book.openSearchResult(start, action: .listen, in: edition, store: store, privateLockScreen: true)
        let player = try XCTUnwrap(book.player)
        XCTAssertTrue(player.isPlaying)
        await book.go(to: edition.chapters[0])
        let scrolled = try await reader.evaluateJavaScript("""
            document.getElementById("bank-42").scrollIntoView({block:"start", behavior:"instant"}); window.scrollY
            """).get()
        let offset = try XCTUnwrap(scrolled as? Double)
        XCTAssertGreaterThan(offset, 500)
        let before = try await reader.evaluateJavaScript("window.readium.link.href").get() as? String
        XCTAssertEqual(before, edition.chapters[0].href)
        await book.openFigure(broken, in: edition, store: store)
        XCTAssertNotNil(book.notice)
        book.notice = nil
        let documentAfterFailure = try await reader.evaluateJavaScript("window.readium.link.href").get() as? String
        XCTAssertEqual(documentAfterFailure, before)
        let afterFailure = try await reader.evaluateJavaScript("window.scrollY").get() as? Double
        XCTAssertEqual(try XCTUnwrap(afterFailure), offset, accuracy: 2)
        await book.openFigure(plate, in: edition, store: store)
        XCTAssertNil(book.notice)
        XCTAssertTrue(book.canJumpBack)
        let shown = try await reader.evaluateJavaScript("""
            (() => { const img = [...document.images].find(item => item.alt === 'Outer harbor');
                     const r = img?.getBoundingClientRect();
                     return r && r.top < innerHeight && r.bottom > 0 ? window.readium.link.href : ''; })()
            """).get() as? String
        XCTAssertEqual(shown, plate.figureHref)
        // The companion stays open. Repeating the action or visiting another plate keeps the first return.
        await book.openFigure(plate, in: edition, store: store)
        let wall = try XCTUnwrap(ReachedArtwork(edition: edition, position: start).plates.first { $0.alt == "Harbor wall" })
        await book.openFigure(wall, in: edition, store: store)
        let wallVisible = try await reader.evaluateJavaScript("""
            (() => { const box = document.querySelector('img[alt="Harbor wall"]').getBoundingClientRect();
                     return box.top < innerHeight && box.bottom > 0; })()
            """).get()
        XCTAssertEqual(wallVisible as? Bool, true)
        XCTAssertNil(book.notice)
        XCTAssertEqual(store.position(in: edition), start)
        await book.jumpBack(in: edition, store: store)
        XCTAssertNil(book.notice)
        XCTAssertEqual(book.returnPosition, 0)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, start)
        let returned = try await reader.evaluateJavaScript("window.readium.link.href").get() as? String
        XCTAssertEqual(returned, before)
        let returnOffset = try await reader.evaluateJavaScript("window.scrollY").get() as? Double
        XCTAssertEqual(try XCTUnwrap(returnOffset), offset, accuracy: 2)

        await book.openFigure(plate, in: edition, store: store)
        await book.applyTextSetting(.size, value: 1.75, in: edition)
        await book.jumpBack(in: edition, store: store)
        let readingPlaceVisible = try await reader.evaluateJavaScript("""
            (() => { const box = document.getElementById("bank-42")?.getBoundingClientRect();
                     return !!box && box.top < innerHeight && box.bottom > 0; })()
            """).get()
        XCTAssertEqual(readingPlaceVisible as? Bool, true)
        XCTAssertNil(book.notice)
        XCTAssertEqual(store.position(in: edition), start)

        // Returning across an image reflow must recover a line inside a long paragraph.
        await book.applyTextOnly(true, in: edition) {}
        let scrolledToLine = try await reader.evaluateJavaScript("""
            (() => { const line = document.getElementById("boarding");
                     line.scrollIntoView({block:"start", behavior:"instant"});
                     return line.getBoundingClientRect().top - line.parentElement.getBoundingClientRect().top > innerHeight; })()
            """).get()
        XCTAssertEqual(scrolledToLine as? Bool, true)
        await book.openFigure(plate, in: edition, store: store, showImages: {
            await book.applyTextOnly(false, in: edition) {}
        })
        XCTAssertNil(book.notice)
        await book.jumpBack(in: edition, store: store)
        let lineVisible = try await reader.evaluateJavaScript("""
            (() => { const r = document.getElementById("boarding").getBoundingClientRect();
                     return r.top < innerHeight && r.bottom > 0; })()
            """).get()
        XCTAssertEqual(lineVisible as? Bool, true)
        XCTAssertNil(book.notice)
        XCTAssertEqual(store.position(in: edition), start)
    }

    @MainActor
    func testLegacyCoverIndexRefreshPreservesReadingDataAcrossRelaunch() async throws {
        let chapter = """
            <html><body><p>The train stopped.</p><figure><img role="doc-cover"
            src="../Images/landing.jpg" alt="Jacket"/></figure><figure><img src="../Images/landing.jpg"
            alt="The platform"/></figure><p>Mira saw the station.</p></body></html>
            """
        let source = try await variation(["OEBPS/Text/ch1.xhtml": Data(chapter.utf8)])
        let root = try staging()
        let original = try LibraryStore(root: root) { source, directory in
            var saved = try await EPUBImporter().prepare(source: source, in: directory)
            saved.renditionVersion = 6
            for i in saved.artwork.indices {
                saved.artwork[i].reachedAt = 1
                saved.artwork[i].narrative = true
            }
            return saved
        }
        let legacy = try await original.importBook(source).edition
        original.setPosition(1, in: legacy)
        original.toggleBookmark(1, in: legacy)
        XCTAssertTrue(ReachedArtwork(edition: legacy, position: 1).plates.isEmpty)
        let reopened = try LibraryStore(root: root, importer: EPUBImporter())
        let refreshed = await reopened.editionForOpening(legacy)
        let edition = try XCTUnwrap(refreshed)
        XCTAssertEqual(ReachedArtwork(edition: edition, position: 1).plates.map(\.alt), ["The platform"])
        let relaunched = try LibraryStore(root: root, importer: EPUBImporter())
        XCTAssertEqual(relaunched.editions, [edition])
        XCTAssertEqual(relaunched.position(in: edition), 1)
        XCTAssertEqual(relaunched.bookmarks(in: edition), [1])
        XCTAssertEqual(try Data(contentsOf: relaunched.files(for: edition).original), try Data(contentsOf: source))
    }
}
