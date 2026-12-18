import Foundation
import KatariEPUBNavigator

/// Restores an imported UTF-16 range in the current Readium document.
enum SavedPassage {
    struct FocusInk: Equatable {
        let surface: String
        let active: String
        let context: String

        init(_ theme: ReaderTheme, darkSystem: Bool, increasedContrast: Bool) {
            let colors = theme.colors(darkSystem: darkSystem, increasedContrast: increasedContrast)
            surface = colors.surface
            active = colors.ink
            context = colors.context
        }

        var apply: String {
            """
            document.documentElement.style.setProperty("--katari-paper", "\(surface)");
            document.documentElement.style.setProperty("--katari-ink", "\(active)");
            document.documentElement.style.setProperty("--katari-context", "\(context)");
            document.documentElement.classList.add("katari-quiet");
            """
        }
    }

    static let clearFocus = """
        document.documentElement.classList.remove("katari-quiet");
        document.documentElement.style.removeProperty("--katari-paper");
        document.documentElement.style.removeProperty("--katari-ink");
        document.documentElement.style.removeProperty("--katari-context");
        """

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
        :root:not(.katari-quiet) ruby[data-katari-ruby-current], :root:not(.katari-quiet) ruby[data-katari-ruby-current] * {
          color: HighlightText !important;
          background-color: Highlight !important;
        }
        /* Keep the theme surface behind glyphs even in chapters with prose directly under body. */
        :root.katari-quiet[style] { background-color: var(--katari-paper) !important; }
        :root.katari-quiet[style], html.katari-quiet body, html.katari-quiet body :is(\(EPUBTimeline.blockNames.replacingOccurrences(of: " ", with: ",")), span, em, strong, i, b, a, ruby, rt, rb, small, sup, sub, code, cite, q) {
          color: var(--katari-context) !important;
        }
        :root.katari-quiet::highlight(katari-current), :root.katari-quiet *::highlight(katari-current) {
          color: var(--katari-ink); background-color: transparent;
        }
        :root.katari-quiet[style] ruby[data-katari-ruby-current],
        :root.katari-quiet[style] ruby[data-katari-ruby-current] * {
          color: var(--katari-ink) !important;
        }
        /* Keep a local filter available to WebKit without inserting siblings of head or body. */
        :root.katari-quiet head:has(> svg[data-katari-focus-filter]) { display: contents !important; }
        :root.katari-quiet [data-katari-focus-glyphs] {
          filter: var(--katari-ink-filter) !important;
          background-color: transparent !important;
        }
        [data-katari-ruby-bands] {
          position: relative !important;
          isolation: isolate;
        }
        :root [data-katari-ruby-bands]::before {
          content: "";
          position: absolute;
          pointer-events: none;
          z-index: -1;
          top: var(--katari-ruby-top);
          left: var(--katari-ruby-left);
          /* Publisher rules for ::before can otherwise move or constrain the paint. */
          margin: 0 !important;
          padding: 0 !important;
          max-width: none !important;
          max-height: none !important;
          width: var(--katari-ruby-width) !important;
          height: var(--katari-ruby-height) !important;
          background-image: var(--katari-ruby-images) !important;
          background-size: var(--katari-ruby-sizes) !important;
          background-position: var(--katari-ruby-positions) !important;
          background-repeat: no-repeat !important;
          background-origin: border-box !important;
        }
        """

    @MainActor
    static func restore(_ anchor: BookAnchor, in reader: EPUBNavigatorViewController) async throws -> Bool {
        let script = try script(for: anchor, highlight: false)
        for _ in 0..<100 {
            try Task.checkCancellation()
            let result = try await reader.evaluateJavaScript(script).get()
            if let restored = result as? Bool { return restored }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    static func script(for anchor: BookAnchor, visibleIn viewport: VisiblePassage.Viewport? = nil,
                       highlight: Bool = true, keepingInBand: Bool = false, focus: FocusInk? = nil) throws -> String {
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
              // Even a scroll clamped at the chapter edge can reach the native view after the next browse.
              const scroller = document.scrollingElement ?? document.documentElement;
              const overflow = Math.max(0, (vertical ? scroller.scrollWidth : scroller.scrollHeight) - extent);
              const min = vertical && rootStyle.writingMode.endsWith("-rl") ? -overflow : 0;
              const offset = vertical ? originX : originY;
              const destination = Math.max(min, Math.min(min + overflow, offset + target));
              if (destination !== offset) {
                window.scrollBy({left: vertical ? target : 0, top: vertical ? 0 : target, behavior: "instant"});
              }
            }
            const visible = first.getClientRects()[0];
            if (!visible || !intersects(visible)) {
              window.scrollTo({left: originX, top: originY, behavior: "instant"});
              return false;
            }
          }
          if (!\#(highlight ? "true" : "false")) return true;
          CSS.highlights.get("katari-current")?.clear();
          window.katariClearRubyPaint?.();
          const quiet = \#(focus != nil ? "true" : "false");
          \#(focus?.apply ?? clearFocus)
          \#(paintRuby)
          const highlight = new Highlight();
          for (const range of ranges) highlight.add(range);
          CSS.highlights.set("katari-current", highlight);
          return true;
        })()
        """#
    }

    // WebKit skips custom highlights on raw ruby bases. A complete group can take the
    // system highlight colors. For a partial base, paint its range behind the original text.
    private static let paintRuby = """
        const touched = new Set();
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
          const whole = new Set();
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
            if (complete) {
              whole.add(ruby);
              ruby.setAttribute("data-katari-ruby-current", "");
            }
          }
          const partial = ranges.filter(r => {
            const ruby = r.startContainer.parentElement.closest("ruby");
            return ruby && !whole.has(ruby);
          });
          // The importer's UTF-16 slices use the same sentence boundaries as playback.
          // Keep separate ranges for inline text nodes so their parent boxes are never painted.
          for (const ruby of touched) {
            if (whole.has(ruby)) continue;
            // A single ruby can contain both a shared reading and a separate, fully owned rt.
            for (const rt of ruby.querySelectorAll(':scope > rt[data-katari-reading-owner="' + anchor.offset + '"]')) {
              if (ruby.closest("\(EPUBTimeline.blockNames.replacingOccurrences(of: " ", with: ","))") !== matches[0]) continue;
              const text = document.createTreeWalker(rt, NodeFilter.SHOW_TEXT);
              let node;
              while ((node = text.nextNode())) {
                const range = new Range();
                range.selectNodeContents(node);
                partial.push(range);
              }
            }
            for (const rt of ruby.querySelectorAll(":scope > rt[data-katari-reading-parts]")) {
              if (rt.dataset.katariReadingBlock !== anchor.selector) continue;
              for (const part of rt.dataset.katariReadingParts.split(" ")) {
                const [offset, length, start, count] = part.split(":").map(Number);
                if (offset !== anchor.offset || length !== anchor.length) continue;
                const text = document.createTreeWalker(rt, NodeFilter.SHOW_TEXT);
                let node, position = 0;
                while (position < start + count && (node = text.nextNode())) {
                  const from = Math.max(0, start - position);
                  const to = Math.min(node.length, start + count - position);
                  if (from < to) {
                    const range = new Range();
                    range.setStart(node, from);
                    range.setEnd(node, to);
                    partial.push(range);
                  }
                  position += node.length;
                }
              }
            }
          }
          const block = matches[0];
          let observer, preferences;
          const hadStyle = block.hasAttribute("style");
          // Native CSS highlights skip raw ruby bases in WebKit. Recolor only the
          // existing glyph alpha in the selected regions, preserving the publisher's tree.
          let svg, filter;
          function svgElement(name, attributes = {}) {
            const element = document.createElementNS("http://www.w3.org/2000/svg", name);
            for (const [key, value] of Object.entries(attributes)) element.setAttribute(key, value);
            return element;
          }
          if (quiet && partial.length) {
            // A reused fragment URL can leave WebKit displaying the previous sentence's cached filter.
            let id;
            do {
              window.katariFocusFilterSerial = (window.katariFocusFilterSerial ?? 0) + 1;
              id = "katari-focus-ink-" + window.katariFocusFilterSerial;
            } while (document.getElementById(id));
            svg = svgElement("svg", {width: 0, height: 0, "aria-hidden": "true", "data-katari-focus-filter": ""});
            // Publisher svg sizing and margins must not add scrollable content to the chapter.
            svg.style.cssText = "all:initial!important;position:fixed!important;top:0!important;left:0!important;" +
                "width:0!important;height:0!important;overflow:hidden!important;pointer-events:none!important";
            filter = svgElement("filter", {id, primitiveUnits: "objectBoundingBox", "color-interpolation-filters": "sRGB",
                x: "0%", y: "0%", width: "100%", height: "100%"});
            svg.append(filter);
            // Outside body so Text only can hide publisher SVGs without hiding this filter.
            document.head.append(svg);
            block.style.setProperty("--katari-ink-filter", "url(#" + id + ")");
            block.setAttribute("data-katari-focus-glyphs", "");
          }
          function paintGlyphs() {
            // WebKit's filter reference box includes hanging text outside the CSS border box.
            const bounds = block.getBoundingClientRect();
            const contents = new Range(); contents.selectNodeContents(block);
            const overflow = contents.getBoundingClientRect();
            const left = Math.min(bounds.left, overflow.left), top = Math.min(bounds.top, overflow.top);
            const width = Math.max(bounds.right, overflow.right) - left;
            const height = Math.max(bounds.bottom, overflow.bottom) - top;
            if (!width || !height) return;
            const rects = partial.flatMap(r => [...r.getClientRects()]).filter(r => r.width && r.height);
            const mask = svgElement("feMerge", {result: "mask"});
            const shapes = rects.map((r, index) => {
              const result = "rect-" + index;
              mask.append(svgElement("feMergeNode", {in: result}));
              return svgElement("feFlood", {x: (r.left-left)/width, y: (r.top-top)/height,
                  width: r.width/width, height: r.height/height, "flood-color": "var(--katari-ink)", result});
            });
            const merged = svgElement("feMerge");
            merged.append(svgElement("feMergeNode", {in: "context"}), svgElement("feMergeNode", {in: "spoken"}));
            filter.replaceChildren(...shapes, mask,
                svgElement("feComposite", {in: "SourceGraphic", in2: "mask", operator: "out", result: "context"}),
                svgElement("feComposite", {in: "mask", in2: "SourceAlpha", operator: "in", result: "spoken"}), merged);
          }
          function paintBands() {
            const box = block.getBoundingClientRect();
            const rects = partial.flatMap(r => [...r.getClientRects()]).filter(r => r.width && r.height);
            // A hanging line may extend outside the paragraph. The paint layer covers the actual ink.
            let left = Infinity, top = Infinity, right = -Infinity, bottom = -Infinity;
            for (const r of rects) {
              left = Math.min(left, r.left); top = Math.min(top, r.top);
              right = Math.max(right, r.right); bottom = Math.max(bottom, r.bottom);
            }
            if (!rects.length) left = right = top = bottom = 0;
            block.style.setProperty("--katari-ruby-left", `${left - box.left - block.clientLeft + block.scrollLeft}px`);
            block.style.setProperty("--katari-ruby-top", `${top - box.top - block.clientTop + block.scrollTop}px`);
            block.style.setProperty("--katari-ruby-width", `${right - left}px`);
            block.style.setProperty("--katari-ruby-height", `${bottom - top}px`);
            const tint = "color-mix(in srgb, Highlight 55%, transparent)";
            block.style.setProperty("--katari-ruby-images", rects.map(() => `linear-gradient(${tint}, ${tint})`).join(","));
            block.style.setProperty("--katari-ruby-sizes", rects.map(r => `${r.width}px ${r.height}px`).join(","));
            block.style.setProperty("--katari-ruby-positions", rects.map(r => `${r.left-left}px ${r.top-top}px`).join(","));
          }
          const repaint = quiet ? paintGlyphs : paintBands;
          if (partial.length) {
            if (!quiet) block.setAttribute("data-katari-ruby-bands", "");
            repaint();
            observer = new ResizeObserver(repaint);
            observer.observe(block);
            // Readium can change the glyphs inside a fixed-size block without resizing it.
            preferences = new MutationObserver(repaint);
            preferences.observe(document.documentElement, {attributes: true, attributeFilter: ["class", "style"]});
            block.addEventListener("load", repaint, true);
            window.addEventListener("resize", repaint);
            document.fonts.addEventListener("loadingdone", repaint);
          }
          window.katariClearRubyPaint = () => {
            if (svg) {
              block.removeAttribute("data-katari-focus-glyphs");
              block.style.removeProperty("--katari-ink-filter");
              if (!hadStyle && !block.style.length) block.removeAttribute("style");
              svg.remove();
            }
            window.katariClearRubyPaint = null;
            for (const ruby of whole) ruby.removeAttribute("data-katari-ruby-current");
            if (observer) {
              observer.disconnect();
              preferences.disconnect();
              block.removeEventListener("load", repaint, true);
              window.removeEventListener("resize", repaint);
              document.fonts.removeEventListener("loadingdone", repaint);
              if (quiet) return;
              block.removeAttribute("data-katari-ruby-bands");
              for (const property of ["left","top","width","height","images","sizes","positions"]) {
                block.style.removeProperty("--katari-ruby-" + property);
              }
              if (!hadStyle && !block.style.length) block.removeAttribute("style");
            }
          };
        }
        """
}
