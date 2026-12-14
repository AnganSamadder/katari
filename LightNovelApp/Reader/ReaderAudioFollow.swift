import KatariEPUBNavigator
import UIKit
import WebKit

/// Moves the visible page to the player's position without seeking the player.
@MainActor @Observable
final class ReaderAudioFollow: NSObject, UIGestureRecognizerDelegate {
    private(set) var active = false
    private(set) var jumpingChapter = false
    private(set) var message: String?
    @ObservationIgnored private(set) var attachment = 0
    @ObservationIgnored private(set) var browseRevision = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var rendering: Task<Void, Never>?
    @ObservationIgnored private var pending: Request?
    @ObservationIgnored private weak var narratedPage: WKWebView?
    @ObservationIgnored private weak var lastPage: WKWebView?
    @ObservationIgnored private var lastViewport: [Double]?
    @ObservationIgnored private var movementCheck: Task<Void, Never>?

    private struct Request {
        let reader: EPUBNavigatorViewController
        let player: PlaybackCoordinator
        let index: Int
        let recenter: Bool
        let narrating: Bool
        let markWhenPaused: Bool
        let attachment: Int
        let revision: Int
    }

    func observeBrowsing(in reader: EPUBNavigatorViewController) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(didPan))
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = .all
        pan.cancelsTouchesInView = false
        pan.delegate = self
        reader.view.addGestureRecognizer(pan)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { beginBrowsing() }
    }

    @discardableResult func beginBrowsing() -> Task<Void, Never>? {
        browseRevision += 1
        return detach()
    }

    @discardableResult func detach() -> Task<Void, Never>? {
        clearNarrationMark()
        active = false
        message = nil
        revision += 1
        attachment += 1
        pending = nil
        movementCheck?.cancel()
        movementCheck = nil
        lastPage = nil
        lastViewport = nil
        return rendering
    }

    var focusInk = SavedPassage.FocusInk(.paper, darkSystem: false, increasedContrast: false) {
        didSet {
            guard focusInk != oldValue else { return }
            narratedPage?.evaluateJavaScript("""
                if (document.documentElement.classList.contains("katari-quiet")) {
                    \(focusInk.apply)
                }
                """, completionHandler: nil)
        }
    }

    func clearNarrationMark() {
        // A later Read Here or bookmark action may already own this page's highlight.
        narratedPage?.evaluateJavaScript("""
            (() => {
                const mark = window.katariNarrationMark;
                if (mark && CSS.highlights.get("katari-current") === mark) {
                    mark.clear();
                    CSS.highlights.delete("katari-current");
                    window.katariClearRubyPaint?.();
                    \(SavedPassage.clearFocus)
                }
                delete window.katariNarrationMark;
            })()
            """, completionHandler: nil)
        narratedPage = nil
    }

    // WebKit can round the offset by one CSS pixel after a programmatic scroll settles.
    private static let offsetTolerance = 1.0
    private static var nextDocumentID = 0

    static var viewportScript: String {
        // Store the ID on the document so it survives scrolling but changes when WebKit reuses the view.
        // A clock reading can vary by a millisecond even within the same loaded document.
        nextDocumentID += 1
        return "[scrollX, scrollY, innerWidth, innerHeight, (document.katariFollowDocumentID ??= \(nextDocumentID))]"
    }

    private func movedWithinViewport(_ current: [Double], since previous: [Double]) -> Bool {
        guard current.count == 5, previous.count == 5 else { return false }
        if current[4] != previous[4] { return true }
        guard current[2] == previous[2], current[3] == previous[3] else { return false }
        return abs(current[0] - previous[0]) > Self.offsetTolerance || abs(current[1] - previous[1]) > Self.offsetTolerance
    }

    func locationChanged(in reader: EPUBNavigatorViewController) {
        guard active else { return }
        movementCheck?.cancel()
        movementCheck = Task {
            // Readium also reports page turns made by keyboard and accessibility actions.
            // Compare the settled viewport after any move we issued has recorded its result.
            await rendering?.value
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, active, rendering == nil, let lastPage, let lastViewport else { return }
                guard let page = VisiblePassage.settledPage(in: reader.view) else { continue }
                let observedRevision = revision
                let current = try? await page.evaluateJavaScript(Self.viewportScript) as? [Double]
                guard !Task.isCancelled, revision == observedRevision, let current else { return }
                if page !== lastPage || movedWithinViewport(current, since: lastViewport) {
                    detach()
                }
                return
            }
        }
    }

    @discardableResult
    func update(in reader: EPUBNavigatorViewController, player: PlaybackCoordinator, reattach: Bool = false,
                markWhenPaused: Bool = true) -> Task<Void, Never>? {
        guard active || reattach else { return nil }
        if reattach {
            attachment += 1
            active = true
            message = nil
            lastPage = nil
            lastViewport = nil
        }
        revision += 1
        // Pause remains available while a part loads, but it has no audible text yet.
        if player.isLoadingAudiobook {
            pending = nil
            clearNarrationMark()
            return nil
        }
        pending = Request(reader: reader, player: player, index: player.position,
                          recenter: lastViewport == nil, narrating: player.isPlaying, markWhenPaused: markWhenPaused,
                          attachment: attachment, revision: revision)
        if let rendering { return rendering }
        rendering = Task {
            // Readium chapter jumps can suspend. Finish one before starting the newest request.
            while let request = pending {
                pending = nil
                await render(request)
            }
            rendering = nil
        }
        return rendering
    }

    private func render(_ request: Request) async {
        let reader = request.reader
        let edition = request.player.edition
        guard let chapter = ReaderBook.startingChapter(in: reader.publication, edition: edition, position: request.index)
        else { fail(request); return }
        let anchor = edition.passages[request.index].anchor
        var jumped = false
        for _ in 0..<80 {
            guard request.revision == revision, request.player.position == request.index,
                  request.player.isPlaying == request.narrating else { return }
            if let page = VisiblePassage.settledPage(in: reader.view) {
                // A keyboard or accessibility scroll can move the page without starting a pan.
                if let lastViewport, !request.recenter, !jumped {
                    let current = try? await page.evaluateJavaScript(Self.viewportScript) as? [Double]
                    guard request.revision == revision else { return }
                    if page !== lastPage || (current.map { movedWithinViewport($0, since: lastViewport) } == true) {
                        detach()
                        return
                    }
                }
                let href = try? await page.evaluateJavaScript("window.readium?.link?.href") as? String
                guard request.revision == revision, request.player.position == request.index,
                      request.player.isPlaying == request.narrating else { return }
                if href == anchor.href {
                    if let script = try? SavedPassage.script(for: anchor, highlight: request.narrating || request.markWhenPaused,
                                                            keepingInBand: !request.recenter, focus: request.narrating ? focusInk : nil) {
                        // Check the viewport in the same WebKit turn that may move it.
                        let viewportJS = Self.viewportScript
                        let expected = lastViewport?.description ?? "null"
                        let move = """
                        (() => {
                          const expected = \(expected), now = \(viewportJS);
                          if (expected && expected[4] !== now[4]) return "browsing";
                          if (expected && expected[2] === now[2] && expected[3] === now[3] &&
                              (Math.abs(expected[0] - now[0]) > \(Self.offsetTolerance) || Math.abs(expected[1] - now[1]) > \(Self.offsetTolerance))) return "browsing";
                          if (!(\(script))) return null;
                          if (\(request.narrating)) window.katariNarrationMark = CSS.highlights.get("katari-current");
                          return \(viewportJS);
                        })()
                        """
                        if narratedPage !== page { clearNarrationMark() }
                        // Record before submitting paint: a pan can arrive while WebKit is replying.
                        if request.narrating { narratedPage = page }
                        let result = try? await page.evaluateJavaScript(move)
                        guard request.attachment == attachment else { return }
                        if request.narrating && !request.player.isPlaying { clearNarrationMark() }
                        if result as? String == "browsing" { detach(); return }
                        if let result = result as? [Double], result.count == 5 {
                            // Even a superseded spoken index may have moved this page.
                            lastPage = page
                            lastViewport = result
                            return
                        }
                    }
                } else if href != nil, !jumped {
                    clearNarrationMark()
                    lastPage = nil
                    lastViewport = nil
                    jumpingChapter = true
                    jumped = await reader.go(to: chapter)
                    jumpingChapter = false
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        fail(request)
    }

    private func fail(_ request: Request) {
        guard request.revision == revision else { return }
        detach()
        message = "The reader couldn’t locate the narrated sentence. Try Follow audio again."
    }
}
