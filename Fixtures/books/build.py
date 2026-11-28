"""Build the two original Katari fixtures with deterministic ZIP metadata."""
import argparse
from pathlib import Path
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED, ZIP_STORED

HERE = Path(__file__).resolve().parent
CONTAINER = """<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"""


def build(japanese, destination):
    lang = "ja" if japanese else "en"
    title = "灯の渡し舟" if japanese else "The Lantern Ferry"
    chapters = ["最後の渡し", "朝の切符"] if japanese else ["The last crossing", "The morning ticket"]
    alt = "船着き場の提灯。" if japanese else "A lantern at the ferry landing."
    figure = f'<figure><img src="../Images/landing.jpg" alt="{alt}"/></figure>'
    if japanese:
        scenes = [
            '<p id="ticket"><ruby>提灯<rt>ちょうちん</rt></ruby>の下に、折り畳んだ切符があった。</p>'
            + figure + '<p>向こう岸から<em>鐘の音</em>がした。ミラは、その余韻が水を渡るのを待った。</p>',
            '<p>翌朝、ミラは切符の裏を見た。「A便」と書いてある。</p>' + figure + '<p>舟はまだそこにいた。</p>'
        ]
    else:
        scenes = [
            '<p id="ticket">A folded ticket lay beneath the lantern.</p>' + figure
            + '<p id="bell">From the <em>far bank</em> came the sound of a bell. Mira waited until its echo had crossed the water.</p>',
            '<p>In the morning, Mira unfolded the ticket. A neat blue stamp marked the return crossing.</p>'
            + figure + '<p>The water held its breath. The water held its breath.</p>'
        ]

    def xhtml(name, body):
        return f'''<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="{lang}" xml:lang="{lang}">
<head><title>{name}</title><link rel="stylesheet" href="../Styles/book.css" type="text/css"/></head><body>{body}</body></html>'''

    nav_items = "".join(f'<li><a href="ch{i}.xhtml">{chapter}</a></li>' for i, chapter in enumerate(chapters, 1))
    direction = ' page-progression-direction="rtl"' if japanese else ""
    package = f'''<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">urn:katari:lantern-ferry:{lang}</dc:identifier>
<dc:title>{title}</dc:title><dc:creator>Aki Mori</dc:creator><dc:language>{lang}</dc:language>
<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>
<manifest><item id="one" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
<item id="two" href="Text/ch2.xhtml" media-type="application/xhtml+xml"/>
<item id="nav" href="Text/nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
<item id="plate" href="Images/landing.jpg" media-type="image/jpeg"/>
<item id="css" href="Styles/book.css" media-type="text/css"/></manifest>
<spine{direction}><itemref idref="one"/><itemref idref="two"/></spine></package>'''
    book = destination / ("LanternFerryJA.epub" if japanese else "LanternFerry.epub")
    with ZipFile(book, "w") as archive:
        def add(path, data):
            entry = ZipInfo(path)
            entry.compress_type = ZIP_STORED if path == "mimetype" else ZIP_DEFLATED
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, data)

        add("mimetype", "application/epub+zip")
        add("META-INF/container.xml", CONTAINER)
        add("OEBPS/content.opf", package)
        add("OEBPS/Text/nav.xhtml", xhtml(title, f'<nav epub:type="toc"><ol>{nav_items}</ol></nav>'))
        for i, (chapter, scene) in enumerate(zip(chapters, scenes), 1):
            add(f"OEBPS/Text/ch{i}.xhtml", xhtml(chapter, f'<section epub:type="chapter"><h1>{chapter}</h1>{scene}</section>'))
        css = "figure { margin: 1em; } img { max-width: 100%; }"
        if japanese:
            css += " html { writing-mode: vertical-rl; -webkit-writing-mode: vertical-rl; }"
        add("OEBPS/Styles/book.css", css)
        add("OEBPS/Images/landing.jpg", (HERE / "lantern-landing.jpg").read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    destination = parser.parse_args().destination
    destination.mkdir(parents=True, exist_ok=True)
    build(False, destination)
    build(True, destination)
