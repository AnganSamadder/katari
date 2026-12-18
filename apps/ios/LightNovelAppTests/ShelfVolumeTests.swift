import XCTest
@testable import LightNovelApp

final class ShelfVolumeTests: XCTestCase {
    private func book(_ id: String, _ title: String, _ language: String, author: String = "") -> ShelfBook {
        var info = BookInformation()
        info.inferSeries(from: title)
        return ShelfBook(Edition(id: id, title: title, author: author, language: language,
                                 chapters: [], passages: [], artwork: [], information: info))
    }

    func testShelfKeepsNumberedSubtitlesAndSpeaksSeparateVolumeNumbers() {
        let long = book("a", "North, Vol. 2: Room 101", "en")
        let titled = long.shelfTitle(under: nil)
        XCTAssertEqual(titled.title, long.title)
        XCTAssertTrue(titled.caption.isEmpty)
        XCTAssertEqual(titled.accessibility.components(separatedBy: "Vol. 2").count, 2)
        let simple = book("b", "North, Vol. 2", "en").shelfTitle(under: "North")
        XCTAssertEqual(simple.title, "North")
        XCTAssertEqual(simple.caption, "Vol. 2")
        XCTAssertEqual(simple.accessibility.components(separatedBy: "North").count, 2)
        let japanese = book("c", "北の旅 第十二巻", "ja").shelfTitle(under: nil)
        XCTAssertEqual(japanese.title, "北の旅")
        XCTAssertEqual(japanese.caption, "Vol. 12")
        var separate = book("d", "The Ferry", "en", author: "Hana Lake")
        separate.information.series = "North"
        separate.information.volume = "2.5"
        let shown = separate.shelfTitle(under: "North")
        XCTAssertEqual(shown.caption, "Vol. 2.5")
        XCTAssertEqual(shown.accessibility, "The Ferry, North, Volume 2.5, Hana Lake, \(separate.languageName)")
    }

    func testGroupsTheSameVolumeAcrossScriptsButKeepsOtherVolumesAndAuthorsSeparate() {
        let books = [
            book("1", "Re:ZERO -Along the River-, Vol. 1", "en-GB", author: "Hana Lake"),
            book("2", "Re:ゼロ川の道１", "ja", author: "水 花"),
            book("3", "Re:ZERO -Along the River-, Vol. 2", "en"),
            book("4", "Re:ゼロ川の道２", "ja"),
            book("5", "North, Vol. 1", "en", author: "A. River"),
            book("6", "North, Vol. 1", "de", author: "M. Lake")
        ]
        XCTAssertEqual(ShelfVolume.grouped(books).map { $0.books.map(\.id) }, [["1", "2"], ["3", "4"], ["5"], ["6"]])
    }

    func testAliasesAndExplicitPairingDoNotDependOnOrderOrMatchByVolumeAlone() {
        var english = book("a", "Sunrise", "en", author: "Hana")
        english.information.alternateTitles = ["夜明け"]
        let japanese = book("b", "夜明け", "ja")
        let another = book("c", "The Ocean, Vol. 2", "en")
        var different = book("d", "日差し 第2巻", "ja")
        let rows = ShelfVolume.grouped([english, japanese, another, different])
        XCTAssertEqual(rows.map { $0.books.count }, [2, 1, 1])
        XCTAssertEqual(rows.first?.id, ShelfVolume.grouped([japanese, english]).first?.id)
        different.pairing = "manual"
        english.pairing = "manual"
        XCTAssertEqual(ShelfVolume.grouped([english, japanese, another, different]).first?.books.map(\.id), ["a", "d"])
        english.pairing = "separate"
        XCTAssertEqual(ShelfVolume.grouped([english, japanese]).count, 2)
    }

    func testSearchMatchesContributorAndISBNAndPresentsTheMatchingTranslation() {
        var en = book("a", "The Boat, Vol. 1", "en")
        en.information.alternateSeries = ["舟"]
        var ja = book("b", "舟１", "ja-JP")
        ja.information.isbn = "9780306406157"
        ja.information.illustrators = "Lin Lake"
        ja.information.subjects = ["Adventure"]
        ja.information.publisher = "River Press"
        for query in ["Lin Lake", "978-0-306-40615-7", "Adventure", "River Press", "舟１"] {
            XCTAssertEqual(ShelfVolume.grouped([en, ja], search: query).first?.books.map(\.id), ["b", "a"], query)
        }
        XCTAssertTrue(ShelfVolume.grouped([en, ja], search: "Nothing here").isEmpty)
    }

    func testOnlyLearnsAnUnambiguousCreditFromTheSameSeriesAndLanguage() {
        let first = book("a", "Night, Vol. 1", "en-GB", author: "Aki Mori")
        let second = book("b", "Night, Vol. 2", "en")
        let other = book("c", "Night, Vol. 3", "ja")
        let conflict = book("d", "Night, Vol. 4", "en", author: "Ben Sky")
        let results = ShelfVolume.grouped([first, second, other])
        XCTAssertEqual(results[1].books.first?.author, "Aki Mori")
        XCTAssertTrue(results[1].books[0].learnedAuthor)
        XCTAssertEqual(results[2].books.first?.author, "")
        XCTAssertEqual(ShelfVolume.grouped([first, second, other, conflict])[1].books.first?.author, "")
    }

    func testSearchCanCombineSeriesNumberAndLearnedAuthorAcrossFields() {
        let first = book("1", "High Tide, Vol. 1", "en", author: "Mira Moon")
        var second = book("2", "High Tide, Vol. 2", "en")
        second.information.publisher = "Hazel Press"
        let twelfth = book("12", "High Tide, Vol. 12", "en")
        let books = [first, second, twelfth]
        for query in ["moon   tide vol. 2", "High Tide 2", "Hazel Moon", "Tide ２"] {
            XCTAssertEqual(ShelfVolume.grouped(books, search: query).map(\.id), ["2"], query)
        }
        XCTAssertTrue(ShelfVolume.grouped(books, search: "Tide vol. 3").isEmpty)
    }

    func testNumberInTheTitleIsNotTheVolume() {
        let volume = book("1", "86 Eighty-Six, Vol. 2", "en")
        for query in ["86 Eighty-Six", "86 Vol. 2", "Eighty-Six 2"] {
            XCTAssertTrue(volume.matches(ShelfQuery(query)), query)
        }
        XCTAssertFalse(volume.matches(ShelfQuery("Eighty-Six Vol. 86")))
    }

    func testVolumeSearchUnderstandsCompactNumbersAndRepeatedDigitsWithoutMixingVolumes() {
        let books = ["2", "2.5", "12", "20"].map { book($0, "High Tide, Vol. \($0)", "en") }
        for query in ["tide #2", "# 2", "book 02", "vol.2", "High Tide v02", "Ｖｏｌ．２", "第２巻", "第二巻"] {
            XCTAssertEqual(ShelfVolume.grouped(books, search: query).map(\.id), ["2"], query)
        }
        for query in ["2.5 Tide", "High Tide 2.50", "Volume 2.5", "Tide #2.5"] {
            XCTAssertEqual(ShelfVolume.grouped(books, search: query).map(\.id), ["2.5"], query)
        }
        XCTAssertTrue(book("novel", "The Book Thief", "en").matches(ShelfQuery("book thief")))
    }

    func testSeriesOrderUsesTheKnownVolumeEvenIfTheLastOpenedEditionLacksIt() {
        var japanese = book("1", "夜", "ja")
        japanese.information.series = "Night"
        japanese.pairing = "pair"
        var english = book("2", "Night, Vol. 1", "en")
        english.pairing = "pair"
        let later = book("3", "Night, Vol. 2", "en")
        let groups = ShelfVolume.sections([japanese, later, english], sort: .series)
        XCTAssertEqual(groups.first?.volumes.map(\.id), ["1", "3"])
        XCTAssertEqual(groups.first?.volumes.first?.books.first?.language, "ja")
    }

    func testSwitchingLanguagesBetweenVolumesKeepsOneSeriesAndAuthorSection() {
        var first = book("a", "River Almanac, Vol. 1", "en", author: "Aki Mori")
        var second = book("c", "River Almanac, Vol. 2", "en", author: "Aki Mori")
        first.information.alternateSeries = ["川の暦"]
        second.information.alternateSeries = ["川の暦"]
        let firstJA = book("b", "川の暦 第1巻", "ja", author: "森 明")
        let secondJA = book("d", "川の暦 第2巻", "ja", author: "森 明")
        for order in [ShelfSort.series, .author] {
            let mixed = ShelfVolume.sections([secondJA, first, second, firstJA], sort: order)
            let english = ShelfVolume.sections([second, first, secondJA, firstJA], sort: order)
            XCTAssertEqual(mixed.map(\.id), english.map(\.id))
            XCTAssertEqual(mixed.count, 1)
            let volume = mixed.flatMap(\.volumes).first { $0.id == "c" }
            XCTAssertEqual(volume?.books.first?.id, "d", "Headings must not change the active edition")
        }
    }

    func testMultipleCopiesMakeTheAutomaticChoiceAmbiguous() {
        let copies = [book("a", "Night, Vol. 1", "en"), book("b", "Night, Vol. 1", "en"),
                      book("c", "Night, Vol. 1", "ja")]
        XCTAssertEqual(ShelfVolume.grouped(copies).count, 3)
    }

    func testAConfirmedTranslationTeachesTheNextVolumeWithoutChangingIdentifiersOrOverridingSeparation() {
        var en = book("a", "River Almanac, Vol. 1", "en", author: "Aki Mori")
        var ja = book("b", "川の暦 第1巻", "ja", author: "森 明")
        en.pairing = "pair"
        ja.pairing = "pair"
        let next = book("c", "River Almanac, Vol. 2", "en")
        var translation = book("d", "川の暦 第2巻", "ja")
        let rows = ShelfVolume.grouped([en, next, ja, translation])
        XCTAssertEqual(rows.map { $0.books.map(\.id) }, [["a", "b"], ["c", "d"]])
        XCTAssertEqual(rows.last?.books.map(\.author), ["Aki Mori", "森 明"])
        XCTAssertEqual(rows.last?.books.last?.information.series, "川の暦")
        let browse = ShelfVolume.sections([translation, en, ja, next], sort: .series)
        XCTAssertEqual(browse.map { $0.volumes.map(\.id) }, [["a", "c"]])
        let collection = ShelfVolume.sections([translation, en, ja, next], sort: .series, members: ["a", "d"])
        XCTAssertEqual(collection.map { $0.volumes.map(\.id) }, [["a", "d"]])
        translation.pairing = translation.id
        XCTAssertEqual(ShelfVolume.grouped([en, ja, next, translation]).count, 3)
        XCTAssertEqual(ShelfVolume.grouped([next, translation]).count, 2)
    }

    func testAmbiguousAssociationsOrPlaceholderTitlesNeverTeachAnEditionPair() {
        var english = book("a", "River, Vol. 1", "en")
        var japanese = book("b", "川 第1巻", "ja")
        var another = book("c", "Other River, Vol. 3", "en")
        var partner = book("d", "川 第3巻", "ja")
        english.pairing = "first"
        japanese.pairing = "first"
        another.pairing = "conflict"
        partner.pairing = "conflict"
        let next = book("e", "River, Vol. 2", "en")
        let translation = book("f", "川 第2巻", "ja")
        let rows = ShelfVolume.grouped([english, japanese, another, partner, next, translation])
        XCTAssertEqual(rows.map { $0.books.count }, [2, 2, 1, 1])
        XCTAssertEqual(ShelfVolume.grouped([book("g", "Untitled", "en"), book("h", "Untitled", "ja")]).count, 2)
    }

    func testGroupedBrowsingCountsVolumesOnceSortsNumericallyAndUsesCreditsOutsideACollection() {
        let ten = book("10", "Night, Vol. 10", "en", author: "Aki Mori")
        let two = book("2", "Night, Vol. 2", "en")
        let other = book("a", "Unnumbered", "en")
        let translation = book("b", "Night, Vol. 2", "ja")
        let half = book("x", "Night, Vol. 2.5", "en")
        let books = [other, half, ten, two, translation]
        let series = ShelfVolume.sections(books, sort: .series)
        XCTAssertEqual(series.map(\.name), ["Night", "Other books"])
        XCTAssertEqual(series.first?.volumes.map(\.id), ["2", "x", "10"])
        XCTAssertEqual(series.first?.volumes.first?.books.count, 2)
        let authors = ShelfVolume.sections(books, sort: .author, members: ["2"])
        XCTAssertEqual(authors.map(\.name), ["Aki Mori"])
        XCTAssertEqual(authors.first?.volumes.first?.books.map(\.id), ["2"])
        XCTAssertEqual(ShelfVolume.sections(books, sort: .recent).first?.volumes.map(\.id), ["a", "x", "10", "2"])
    }

    func testBridgingTitleAliasesWorkInEverySortOrder() {
        let en = book("a", "Dawn", "en")
        let fr = book("b", "Aube", "fr")
        var ja = book("c", "夜明け", "ja")
        ja.information.alternateTitles = ["Dawn", "Aube"]
        for editions in [[en, fr, ja], [ja, en, fr], [fr, ja, en]] {
            let rows = ShelfVolume.grouped(editions)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.books.map(\.id), editions.map(\.id))
        }
    }

    func testPreservePairedDashesOnATranslatedSeriesTitle() {
        let title = "Re:ZERO -Along the River-, Vol. 1"
        XCTAssertEqual(BookInformation.numberedTitle(title)?.series, "Re:ZERO -Along the River-")
        XCTAssertEqual(BookInformation.numberedTitle("Tides - Vol. 2")?.series, "Tides")
    }
}
