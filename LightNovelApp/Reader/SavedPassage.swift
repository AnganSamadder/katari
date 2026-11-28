import Foundation

/// Restores an imported UTF-16 range in the current Readium document.
enum SavedPassage {
    static func script(for anchor: BookAnchor) throws -> String {
        let data = try JSONEncoder().encode(anchor)
        return #"""
        (() => {
          const anchor = \#(String(decoding: data, as: UTF8.self));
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

          const first = ranges[0];
          const rect = first.getClientRects()[0];
          if (!rect) return false;
          const mode = getComputedStyle(document.documentElement).writingMode;
          const vertical = /^(vertical|sideways)/.test(mode);
          const target = vertical ? (rect.left + rect.right - innerWidth) / 2
                                  : (rect.top + rect.bottom - innerHeight) / 2;
          window.scrollBy({left: vertical ? target : 0, top: vertical ? 0 : target, behavior: "instant"});
          const visible = first.getClientRects()[0];
          if (!visible || visible.bottom <= 0 || visible.top >= innerHeight ||
              visible.right <= 0 || visible.left >= innerWidth) return false;

          const style = document.createElementNS("http://www.w3.org/1999/xhtml", "style");
          style.textContent = "::highlight(katari-current) { color: HighlightText; background-color: Highlight; }";
          document.head.appendChild(style);
          const highlight = new Highlight();
          for (const range of ranges) highlight.add(range);
          CSS.highlights.set("katari-current", highlight);
          return true;
        })()
        """#
    }
}
