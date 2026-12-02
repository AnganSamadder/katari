import WebKit

struct VisiblePassage: Decodable {
    struct Viewport: Codable {
        let x, y, width, height: Double
    }

    struct Hit: Decodable {
        let selector: String
        let offset: Int
        let end: Int?
    }

    let href: String
    let viewport: Viewport
    let hits: [Hit]

    // Readium pages between chapter web views using an outer native scroll view.
    // Its content offset can change even when the old chapter's DOM viewport is still.
    @MainActor
    static func settledPage(in root: UIView, allowCoveredPage: Bool = false) -> WKWebView? {
        func moving(_ scroll: UIScrollView) -> Bool {
            if scroll.isTracking || scroll.isDragging || scroll.isDecelerating { return true }
            if let shown = scroll.layer.presentation()?.bounds.origin {
                return abs(shown.x - scroll.bounds.minX) > 1 || abs(shown.y - scroll.bounds.minY) > 1
            }
            return false
        }
        func search(_ view: UIView) -> WKWebView? {
            guard !view.isHidden, view.isUserInteractionEnabled, view.alpha >= 0.99 else { return nil }
            // During an internal link jump, Readium can cover the incoming web view
            // with the previous chapter's snapshot even at an aligned page offset.
            if !allowCoveredPage, let pager = view as? UIScrollView, pager.isPagingEnabled && !pager.isScrollEnabled { return nil }
            if let scroll = view as? UIScrollView, moving(scroll) { return nil }
            if let web = view as? WKWebView {
                let box = web.convert(web.bounds, to: root)
                guard !web.isLoading, !moving(web.scrollView), web.scrollView.alpha > 0.01,
                      abs(box.midX - root.bounds.midX) <= 1, box.width >= root.bounds.width - 1,
                      box.minY < root.bounds.midY, box.maxY > root.bounds.midY else { return nil }
                return web
            }
            for child in view.subviews {
                if let web = search(child) { return web }
            }
            return nil
        }
        guard root.window != nil, !root.bounds.isEmpty else { return nil }
        return search(root)
    }

    @MainActor
    static func sample(in page: WKWebView, selectedText: Bool = false) async throws -> Self {
        try await decode(page.evaluateJavaScript(selectedText ? selection : sample))
    }

    static let pageMediaSelector = "img, svg, picture, video, canvas, [data-katari-svg-fallback]"

    /// When a plate fills the viewport, retain the neighboring prose as it collapses.
    @MainActor func besideMedia(in page: WKWebView, edition: Edition) async throws -> Self {
        var ranges: [String: [[Int]]] = [:]
        for passage in edition.passages {
            let anchor = passage.anchor
            guard anchor.href == href, anchor.editionID == edition.id, anchor.version == 1 else { continue }
            ranges[anchor.selector, default: []].append([anchor.offset, anchor.offset + anchor.length])
        }
        let result = try await page.callAsyncJavaScript(#"""
            \#(Self.documentOffsets)
            if (href !== expectedHref) return null;
            const selectorForMedia = "\#(Self.pageMediaSelector)";
            const x = innerWidth / 2, y = innerHeight / 2;
            let media = document.elementFromPoint(x, y)?.closest(selectorForMedia);
            if (!media) {
                // A tall, narrow plate can fill the reading band without crossing its center.
                let nearest = Infinity;
                for (const element of document.querySelectorAll(selectorForMedia)) {
                    const r = element.getBoundingClientRect();
                    if (!r.width || !r.height || r.bottom <= 0 || r.right <= 0 || r.top >= innerHeight || r.left >= innerWidth) continue;
                    const distance = Math.hypot(Math.max(0, r.left - x, x - r.right), Math.max(0, r.top - y, y - r.bottom));
                    if (distance < nearest) { nearest = distance; media = element; }
                }
            }
            if (!media) return null;
            const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            for (const forward of [true, false]) {
                walker.currentNode = media;
                let node;
                while ((node = forward ? walker.nextNode() : walker.previousNode())) {
                    const parent = node.parentElement;
                    if (!node.textContent.trim() || parent.closest("rt,rp,rtc,[aria-hidden=true],\#(Self.pageMediaSelector)")) continue;
                    const block = parent.closest(blockNames);
                    const range = new Range();
                    range.selectNodeContents(node);
                    if (!block || !range.getClientRects().length) continue;
                    const base = baseOffset(block, node);
                    if (base === undefined) continue;
                    const key = selector(block);
                    const intervals = ranges[key];
                    if (!Array.isArray(intervals)) continue;
                    const start = base + node.length - node.data.trimStart().length;
                    const end = base + node.data.trimEnd().length;
                    const overlaps = ([first, last]) => first < end && last > start;
                    const match = forward ? intervals.find(overlaps) : intervals.findLast(overlaps);
                    if (!match) continue;
                    hits.push({selector: key, offset: forward ? Math.max(start, match[0]) : Math.min(end, match[1]) - 1});
                    break;
                }
            }
            return {href, viewport: {x: scrollX, y: scrollY, width: innerWidth, height: innerHeight}, hits};
            """#, arguments: ["ranges": ranges, "expectedHref": href], in: nil, contentWorld: .page)
        return try Self.decode(result)
    }

    static func decode(_ result: Any?) throws -> Self {
        guard let object = result as? [String: Any] else { throw CocoaError(.coderReadCorrupt) }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func index(in edition: Edition) -> Int? {
        match(in: edition)?.index
    }

    func characterAnchor(in edition: Edition) -> BookAnchor? {
        guard let hit = match(in: edition) else { return nil }
        var anchor = edition.passages[hit.index].anchor
        let quote = anchor.quote as NSString
        let offset = hit.offset - anchor.offset
        guard offset < quote.length else { return nil }
        let range = quote.rangeOfComposedCharacterSequence(at: offset)
        anchor.offset += range.location
        anchor.length = range.length
        anchor.quote = quote.substring(with: range)
        return anchor
    }

    private func match(in edition: Edition) -> (index: Int, offset: Int)? {
        let selectors = Set(hits.map(\.selector))
        let eligible = edition.passages.indices.filter {
            let anchor = edition.passages[$0].anchor
            return anchor.href == href && anchor.editionID == edition.id && anchor.version == 1 &&
                selectors.contains(anchor.selector)
        }
        let byBlock = Dictionary(grouping: eligible) { edition.passages[$0].anchor.selector }
        for hit in hits {
            if let match = byBlock[hit.selector]?.first(where: {
                let anchor = edition.passages[$0].anchor
                let beginsBeforeEnd = hit.end.map { anchor.offset < $0 } ?? (anchor.offset <= hit.offset)
                return beginsBeforeEnd && hit.offset - anchor.offset < anchor.length
            }) { return (match, max(hit.offset, edition.passages[match].anchor.offset)) }
        }
        return nil
    }

    private static let documentOffsets = #"""
      const href = window.readium?.link?.href;
      if (!href || getComputedStyle(document.documentElement).getPropertyValue("--katari-passage-ready").trim() !== "1") return null;
      \#(textOffsets)
    """#

    private static let textOffsets = #"""
      const blockNames = "\#(EPUBTimeline.blockNames.replacingOccurrences(of: " ", with: ","))";
      const selectors = new Map(), runs = new Map(), hits = [];
      function selector(element) {
        if (selectors.has(element)) return selectors.get(element);
        const id = element.id;
        let path;
        if (/^[A-Za-z_][A-Za-z0-9_-]*$/.test(id) && id.length <= 128 &&
            document.querySelectorAll("#" + id).length === 1) {
          path = "#" + id;
        } else if (element === document.body) {
          path = "body";
        } else {
          let ordinal = 1;
          for (let prev = element.previousElementSibling; prev; prev = prev.previousElementSibling) {
            if (prev.localName === element.localName) ordinal++;
          }
          path = selector(element.parentElement) + " > " + element.localName + ":nth-of-type(" + ordinal + ")";
        }
        selectors.set(element, path);
        return path;
      }
      function baseOffset(block, node) {
        if (!runs.has(block)) {
          const offsets = new Map(), walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
          let text, offset = 0;
          while ((text = walker.nextNode())) {
            if (text.parentElement.closest("rt,rp,rtc")) continue;
            offsets.set(text, offset);
            offset += text.length;
          }
          runs.set(block, offsets);
        }
        return runs.get(block).get(node);
      }
    """#

    // Map a DOM range to the imported base text and pronunciation slices.
    private static let rangeHits = #"""
      const recorded = new Set(), shared = new Map();
      function recordReading(rt, node, start, end) {
        if (recorded.has(rt) || !node.data.slice(start, end).trim()) return;
        if (rt.hasAttribute("data-katari-reading-owner")) {
          const block = rt.parentElement.closest(blockNames);
          if (block) hits.push({selector: selector(block), offset: Number(rt.dataset.katariReadingOwner)});
        } else if (rt.hasAttribute("data-katari-reading-parts")) {
          if (!shared.has(rt)) {
            const offsets = new Map(), text = document.createTreeWalker(rt, NodeFilter.SHOW_TEXT);
            let child, offset = 0;
            while ((child = text.nextNode())) {
              offsets.set(child, offset);
              offset += child.length;
            }
            const parts = rt.dataset.katariReadingParts.split(" ").map(part => part.split(":").map(Number));
            shared.set(rt, {offsets, parts, next: 0});
          }
          const reading = shared.get(rt), base = reading.offsets.get(node);
          // Text nodes and importer slices are both in document order.
          while (reading.next < reading.parts.length) {
            const [offset, , from, count] = reading.parts[reading.next];
            if (from >= base + end) return;
            if (from + count > base + start) {
              hits.push({selector: rt.dataset.katariReadingBlock, offset});
              break;
            }
            reading.next++;
          }
        }
        recorded.add(rt);
      }
      function record(node) {
        const parent = node.parentElement;
        if (!parent || parent.closest("rp,rtc,[aria-hidden=true i]")) return;
        const start = node === range.startContainer ? range.startOffset : 0;
        const end = node === range.endContainer ? range.endOffset : node.length;
        if (start >= end) return;
        const rt = parent.closest("rt");
        if (rt) {
          // Nested ruby text contributes to the outer indexed pronunciation.
          const owner = rt.closest("rt[data-katari-reading-owner],rt[data-katari-reading-parts]");
          if (owner) recordReading(owner, node, start, end);
          return;
        }
        const block = parent.closest(blockNames);
        if (!block) return;
        const base = baseOffset(block, node);
        if (base === undefined) return;
        const key = selector(block), previous = hits.at(-1);
        if (previous?.selector === key && previous.end === base + start) previous.end = base + end;
        else hits.push({selector: key, offset: base + start, end: base + end});
      }
      const root = range.commonAncestorContainer;
      if (root.nodeType === Node.TEXT_NODE) record(root);
      else {
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
          acceptNode(node) {
            if (!range.intersectsNode(node) || node.matches?.("rp,rtc,[aria-hidden=true i]")) return NodeFilter.FILTER_REJECT;
            return node.nodeType === Node.TEXT_NODE ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
          }
        });
        let node;
        while ((node = walker.nextNode())) record(node);
      }
    """#

    // Resolve the ordered native selection against the imported base text and pronunciations.
    static let selection = #"""
    (() => {
      \#(documentOffsets)
      const selected = getSelection();
      if (!selected?.rangeCount || selected.isCollapsed) return null;
      const range = selected.getRangeAt(0);
      \#(rangeHits)
      return {href, viewport: {x: scrollX, y: scrollY, width: innerWidth, height: innerHeight}, hits};
    })()
    """#

    // Hit-test inside the document so native insets and vertical writing do not shift the point.
    static let tappedRange = #"""
      function tapHit(x, y) {
        if (!getSelection()?.isCollapsed ||
            getComputedStyle(document.documentElement).getPropertyValue("--katari-passage-ready").trim() !== "1") return null;
        const target = document.elementFromPoint(x, y);
        const excluded = "a[href],button,input,select,textarea,label,summary,[contenteditable]:not([contenteditable=false]),audio,rp,rtc,[aria-hidden=true i],\#(pageMediaSelector)";
        if (!target || target.closest(excluded)) return null;
        function glyph(node, offset) {
          if (node?.nodeType !== Node.TEXT_NODE || !target.contains(node) || node.parentElement.closest(excluded) ||
              offset < 0 || offset >= node.length || !node.data[offset].trim()) return null;
          const range = new Range();
          range.setStart(node, offset);
          range.setEnd(node, offset + 1);
          return [...range.getClientRects()].some(r => x >= r.left && x < r.right && y >= r.top && y < r.bottom) ? range : null;
        }
        const caret = document.caretRangeFromPoint(x, y);
        let range = caret && (glyph(caret.startContainer, caret.startOffset) || glyph(caret.startContainer, caret.startOffset - 1));
        // WebKit can place the caret in the base even when the point is on its pronunciation.
        const rt = target.closest("rt");
        if (!range && rt) {
          const walker = document.createTreeWalker(target, NodeFilter.SHOW_TEXT);
          let node;
          while (!range && (node = walker.nextNode())) {
            for (let i = 0; !range && i < node.length; i++) range = glyph(node, i);
          }
        }
        if (!range) return null;
        \#(textOffsets)
        \#(rangeHits)
        if (!hits.length) return null;
        return {documentURL: location.href, viewport: {x: scrollX, y: scrollY, width: innerWidth, height: innerHeight}, hits};
      }
    """#

    static let tapListener = #"""
    (() => {
      \#(tappedRange)
      let dismissingSelection = false;
      document.addEventListener("pointerdown", () => { dismissingSelection = !getSelection()?.isCollapsed; }, true);
      document.addEventListener("click", event => {
        if (!event.isTrusted || event.detail !== 1 || dismissingSelection) return;
        const tap = tapHit(event.clientX, event.clientY);
        if (tap) webkit.messageHandlers.readerSentenceTapped.postMessage(tap);
      }, true);
    })()
    """#

    @MainActor static func tapped(_ message: WKScriptMessage, in page: WKWebView) async throws -> Self? {
        guard var snapshot = message.body as? [String: Any], let source = snapshot["documentURL"] as? String else { return nil }
        // Readium publishes the spine href in its own JavaScript world.
        guard let href = try await page.callAsyncJavaScript("return location.href === source ? window.readium?.link?.href : null",
                                                            arguments: ["source": source], in: message.frameInfo, contentWorld: .page) as? String
        else { return nil }
        snapshot["href"] = href
        return try decode(snapshot)
    }

    // Rank visible base characters by distance from the reading band.
    static let sample = sampleScript(nearReadingStart: false)
    static let readingStart = sampleScript(nearReadingStart: true)

    private static func sampleScript(nearReadingStart: Bool) -> String {
        #"""
    (() => {
      \#(documentOffsets)
      const vertical = /^(vertical|sideways)/.test(getComputedStyle(document.documentElement).writingMode);
      const target = \#(nearReadingStart ? "(vertical && getComputedStyle(document.documentElement).writingMode.endsWith('-rl') ? 0.96 : 0.04)" : "(vertical ? 0.5 : 0.57)");
      for (const axis of [target, 0.42, 0.65, 0.3, 0.78, 0.16, 0.9, 0.04, 0.97]) {
        for (const cross of [0.5, 0.25, 0.75, 0.08, 0.92]) {
          const caret = document.caretRangeFromPoint(innerWidth * (vertical ? axis : cross),
                                                     innerHeight * (vertical ? cross : axis));
          const node = caret?.startContainer;
          if (node?.nodeType !== Node.TEXT_NODE || !document.body.contains(node) ||
              node.parentElement.closest("rt,rp,rtc,[aria-hidden=true]")) continue;
          const block = node.parentElement.closest(blockNames);
          if (!block) continue;
          for (const offset of [caret.startOffset, caret.startOffset - 1]) {
            if (offset < 0 || offset >= node.length || !node.data[offset].trim()) continue;
            const range = new Range();
            range.setStart(node, offset);
            range.setEnd(node, offset + 1);
            const rect = range.getBoundingClientRect();
            if (!rect.width || !rect.height || rect.bottom <= 0 || rect.top >= innerHeight ||
                rect.right <= 0 || rect.left >= innerWidth) continue;
            const base = baseOffset(block, node);
            if (base === undefined) continue;
            const x = (rect.left + rect.right) / 2 / innerWidth, y = (rect.top + rect.bottom) / 2 / innerHeight;
            hits.push({selector: selector(block), offset: base + offset,
                       distance: Math.abs((vertical ? x : y) - target), cross: Math.abs((vertical ? y : x) - 0.5)});
          }
        }
      }
      hits.sort((a,b) => a.distance - b.distance || a.cross - b.cross);
      return {href, viewport: {x: scrollX, y: scrollY, width: innerWidth, height: innerHeight}, hits};
    })()
    """#
    }
}
