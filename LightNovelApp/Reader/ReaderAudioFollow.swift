import ReadiumNavigator
import UIKit
import WebKit

/// Moves the visible page to the player's position without seeking the player.
@MainActor @Observable
final class ReaderAudioFollow: NSObject, UIGestureRecognizerDelegate {
    private(set) var active = false
    private(set) var message: String?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var rendering = false
    @ObservationIgnored private var pending: Request?
    @ObservationIgnored private weak var lastPage: WKWebView?
    @ObservationIgnored private var lastViewport: [Double]?

    private struct Request {
        let reader: EPUBNavigatorViewController
        let player: PlaybackCoordinator
        let index: Int
        let recenter: Bool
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
        if gesture.state == .began { detach() }
    }

    func detach() {
        active = false
        message = nil
        revision += 1
        pending = nil
        lastPage = nil
        lastViewport = nil
    }

    func update(in reader: EPUBNavigatorViewController, player: PlaybackCoordinator, reattach: Bool = false) {
        guard active || reattach else { return }
        if reattach {
            active = true
            message = nil
            lastPage = nil
            lastViewport = nil
        }
        revision += 1
        pending = Request(reader: reader, player: player, index: player.position,
                          recenter: lastViewport == nil, revision: revision)
        guard !rendering else { return }
        rendering = true
        Task {
            // Readium chapter jumps can suspend. Finish one before starting the newest request.
            while let request = pending {
                pending = nil
                await render(request)
            }
            rendering = false
        }
    }

    private func render(_ request: Request) async {
        let reader = request.reader
        let edition = request.player.edition
        guard let chapter = ReaderBook.startingChapter(in: reader.publication, edition: edition, position: request.index)
        else { fail(request); return }
        let anchor = edition.passages[request.index].anchor
        var jumped = false
        for _ in 0..<80 {
            guard request.revision == revision, request.player.position == request.index else { return }
            if let page = VisiblePassage.settledPage(in: reader.view) {
                let viewportJS = "[scrollX, scrollY, innerWidth, innerHeight]"
                // A keyboard or accessibility scroll can move the page without starting a pan.
                if let lastViewport, !request.recenter, !jumped {
                    let current = try? await page.evaluateJavaScript(viewportJS) as? [Double]
                    guard request.revision == revision else { return }
                    if page !== lastPage || (current != lastViewport && current?.suffix(2) == lastViewport.suffix(2)) {
                        detach()
                        return
                    }
                }
                let href = try? await page.evaluateJavaScript("window.readium?.link?.href") as? String
                guard request.revision == revision, request.player.position == request.index else { return }
                if href == anchor.href {
                    if let script = try? SavedPassage.script(for: anchor, keepingInBand: !request.recenter) {
                        let result = try? await page.evaluateJavaScript("(\(script)) ? \(viewportJS) : null") as? [Double]
                        guard request.revision == revision else { return }
                        if let result, result.count == 4 {
                            lastPage = page
                            lastViewport = result
                            return
                        }
                    }
                } else if href != nil, !jumped {
                    lastPage = nil
                    lastViewport = nil
                    jumped = await reader.go(to: chapter)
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
