import Foundation
import ReadiumNavigator

/// Restores an imported UTF-16 range in the current Readium document.
enum SavedPassage {
    // Readium installs decoration styles after its initial chapter scroll has finished.
    static let stylesheet = """
        :root { --katari-passage-ready: 1; }
        /* Scale glyphs, including publisher-sized spans, without scaling images or replacing the book's type hierarchy. */
        :root:root[style*="--USER__fontSize"] {
          font-size: 100% !important;
          -webkit-text-size-adjust: var(--USER__fontSize, 100%) !important;
        }
        /* Use the requested leading without enabling Readium's other advanced typography overrides. */
        :root[style*="--USER__lineHeight"],
        :root[style*="--USER__lineHeight"] :where(\(EPUBTimeline.blockNames.replacingOccurrences(of: " ", with: ",")),
            span, em, strong, b, i, a, code, q, u, s, small, cite, abbr, bdi, bdo):not(ruby *):not(sup *):not(sub *) {
          line-height: var(--USER__lineHeight) !important;
        }
        /* Readium's default override skips figures and inline text with a language tag. */
        :root[style*="readium-font-on"][style*="--USER__fontFamily"] body * {
          font-family: var(--USER__fontFamily) !important;
        }
        /* Custom text ink also colors links. Keep local navigation visible against every palette. */
        :root[style*="--USER__textColor"] a[href] { text-decoration-line: underline !important; }
        ::highlight(katari-current) { color: HighlightText; background-color: Highlight; }
        :root:root ruby[data-katari-ruby-current], :root:root ruby[data-katari-ruby-current] * {
          color: HighlightText !important;
          background-color: Highlight !important;
        }
        katari-ruby-base { all: unset !important; }
        """

    @MainActor
    static func restore(_ anchor: BookAnchor, in reader: EPUBNavigatorViewController) async throws -> Bool {
        let script = try script(for: anchor)
        for _ in 0..<100 {
            try Task.checkCancellation()
            let result = try await reader.evaluateJavaScript(script).get()
            if let restored = result as? Bool { return restored }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    static func script(for anchor: BookAnchor, visibleIn viewport: VisiblePassage.Viewport? = nil,
                       highlight: Bool = true, keepingInBand: Bool = false) throws -> String {
        let data = try JSONEncoder().encode(anchor)
        let frame = try JSONEncoder().encode(viewport)
        return #"""
        (() => {
          const anchor = \#(String(decoding: data, as: UTF8.self));
          const viewport = \#(String(decoding: frame, as: UTF8.self));
          if (viewport && (viewport.x !== scrollX || viewport.y !== scrollY ||
                           viewport.width !== innerWidth || viewport.height !== innerHeight)) return false;
          const rootStyle = getComputedStyle(document.documentElement);
          if (rootStyle.getPropertyValue("--katari-passage-ready").trim() !== "1") return null;
          if (window.readium?.link?.href !== anchor.href) return false;
          const matches = document.querySelectorAll(anchor.selector);
          if (matches.length !== 1 || anchor.length <= 0 || anchor.quote.length !== anchor.length) return false;

          // The importer counts base text across inline markup and omits ruby annotations.
          const walker = document.createTreeWalker(matches[0], NodeFilter.SHOW_TEXT);
          const ranges = [];
          const end = anchor.offset + anchor.length;
          let offset = 0, node;
          while (offset < end && (node = walker.nextNode())) {
            if (node.parentElement.closest("rt,rp,rtc")) continue;
            const startInNode = Math.max(0, anchor.offset - offset);
            const endInNode = Math.min(node.length, end - offset);
            if (endInNode > startInNode) {
              const range = new Range();
              range.setStart(node, startInNode);
              range.setEnd(node, endInNode);
              ranges.push(range);
            }
            offset += node.length;
          }
          if (ranges.map(String).join("") !== anchor.quote) return false;

          const intersects = r => r.width > 0 && r.height > 0 && r.bottom > 0 && r.top < innerHeight &&
                                  r.right > 0 && r.left < innerWidth;
          if (viewport) {
            if (!ranges.some(range => Array.from(range.getClientRects()).some(intersects))) return false;
          } else {
            const first = ranges[0];
            const rect = first.getClientRects()[0];
            if (!rect) return false;
            const vertical = /^(vertical|sideways)/.test(rootStyle.writingMode);
            const target = vertical ? (rect.left + rect.right - innerWidth) / 2
                                    : (rect.top + rect.bottom - innerHeight) / 2;
            const extent = vertical ? innerWidth : innerHeight;
            const originX = scrollX, originY = scrollY;
            if (!\#(keepingInBand ? "true" : "false") || !intersects(rect) || Math.abs(target) > extent * 0.2) {
              window.scrollBy({left: vertical ? target : 0, top: vertical ? 0 : target, behavior: "instant"});
            }
            const visible = first.getClientRects()[0];
            if (!visible || !intersects(visible)) {
              window.scrollTo({left: originX, top: originY, behavior: "instant"});
              return false;
            }
          }
          if (!\#(highlight ? "true" : "false")) return true;
          \#(paintRuby)
          const highlight = new Highlight();
          for (const range of ranges) highlight.add(range);
          CSS.highlights.set("katari-current", highlight);
          return true;
        })()
        """#
    }
    // WebKit skips custom highlights on text directly inside ruby. Paint a whole ruby group
    // with its reading, or give just the active raw base an inline parent for a partial range.
    private static let paintRuby = """
        const state = window.katariRubyFocus ??= {whole: new Set(), parents: new Map()};
        const whole = new Set(), partial = new Set(), touched = new Set();
        for (const range of ranges) {
          let ruby = range.startContainer.parentElement.closest("ruby");
          while (ruby) {
            touched.add(ruby);
            ruby = ruby.parentElement?.closest("ruby");
          }
        }
        if (touched.size) {
          const passage = ranges[0].cloneRange();
          const last = ranges[ranges.length - 1];
          passage.setEnd(last.endContainer, last.endOffset);
          for (const ruby of touched) {
            const text = document.createTreeWalker(ruby, NodeFilter.SHOW_TEXT);
            let node, complete = true;
            while ((node = text.nextNode())) {
              if (!node.length || node.parentElement.closest("rt,rp,rtc")) continue;
              if (!passage.isPointInRange(node, 0) || !passage.isPointInRange(node, node.length)) {
                complete = false;
                break;
              }
            }
            if (complete) whole.add(ruby);
          }
          for (const range of ranges) {
            const node = range.startContainer;
            const parent = state.parents.get(node)?.parentElement ?? node.parentElement;
            if (parent.localName === "ruby" && !whole.has(parent)) partial.add(node);
          }
        }
        for (const ruby of state.whole) {
          if (!whole.has(ruby)) ruby.removeAttribute("data-katari-ruby-current");
        }
        for (const ruby of whole) {
          if (!state.whole.has(ruby)) ruby.setAttribute("data-katari-ruby-current", "");
        }
        state.whole = whole;

        const remove = [...state.parents.keys()].filter(node => !partial.has(node));
        const add = [...partial].filter(node => !state.parents.has(node));
        if (add.length || remove.length) {
          // Moving a Text node relocates live Range and selection endpoints to its old parent.
          const pieces = ranges.map(r => [r.startContainer, r.startOffset, r.endOffset]);
          const selection = getSelection();
          const endpoint = (node, offset) => node.localName === "katari-ruby-base"
            ? [node.firstChild, offset ? node.firstChild.length : 0] : [node, offset];
          const saved = selection.rangeCount && [
            ...endpoint(selection.anchorNode, selection.anchorOffset), ...endpoint(selection.focusNode, selection.focusOffset)
          ];
          for (const node of remove) {
            state.parents.get(node).replaceWith(node);
            state.parents.delete(node);
          }
          for (const node of add) {
            const parent = document.createElementNS(document.documentElement.namespaceURI, "katari-ruby-base");
            node.replaceWith(parent);
            parent.appendChild(node);
            state.parents.set(node, parent);
          }
          pieces.forEach(([node, start, end], i) => {
            ranges[i].setStart(node, start);
            ranges[i].setEnd(node, end);
          });
          if (saved && (selection.anchorNode !== saved[0] || selection.anchorOffset !== saved[1] ||
                        selection.focusNode !== saved[2] || selection.focusOffset !== saved[3])) {
            selection.setBaseAndExtent(...saved);
          }
        }
        """

}
