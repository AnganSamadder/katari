"""Generate an original, deterministic illustrated EPUB for the Release QA run."""

import struct
import sys
import zipfile
import zlib


def illustration(chapter):
    size = 1024

    def chunk(kind, payload):
        return (struct.pack(">I", len(payload)) + kind + payload
                + struct.pack(">I", zlib.crc32(kind + payload)))

    pixels = b"".join(
        b"\x00" + bytes(
            ((x + y * chapter) % 256, (y + chapter * 17) % 256, (x ^ y) % 256)[channel]
            for x in range(size) for channel in range(3)
        )
        for y in range(size)
    )
    header = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def write_book(path):
    chapters = range(1, 11)
    with zipfile.ZipFile(path, "w") as book:
        def add(name, contents, compression=zipfile.ZIP_DEFLATED):
            book.writestr(zipfile.ZipInfo(name), contents, compress_type=compression)

        add("mimetype", "application/epub+zip", zipfile.ZIP_STORED)
        add("META-INF/container.xml", """<?xml version="1.0"?>
<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
<rootfiles><rootfile full-path="EPUB/book.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>""")
        items = "".join(
            f'<item id="c{n}" href="c{n}.xhtml" media-type="application/xhtml+xml"/>'
            f'<item id="i{n}" href="i{n}.png" media-type="image/png"/>'
            for n in chapters
        )
        spine = "".join(f'<itemref idref="c{n}"/>' for n in chapters)
        add("EPUB/book.opf", f"""<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book-id">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:identifier id="book-id">urn:reader-qa:performance:1</dc:identifier>
<dc:title>Harbor Performance Fixture</dc:title><dc:creator>Reader QA</dc:creator>
<dc:language>en</dc:language><meta property="dcterms:modified">2026-01-01T00:00:00Z</meta>
</metadata><manifest>
<item id="nav" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>
{items}</manifest><spine>{spine}</spine></package>""")
        links = "".join(f'<li><a href="c{n}.xhtml">Harbor {n:02d}</a></li>' for n in chapters)
        add("EPUB/nav.xhtml", f"""<html xmlns="http://www.w3.org/1999/xhtml"
xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head>
<body><nav epub:type="toc"><ol>{links}</ol></nav></body></html>""")
        for n in chapters:
            paragraphs = "".join(
                f"<p>Log entry {entry} records the tide along the empty pier. "
                "A silver boat circles the rocks before returning to the quiet harbor.</p>"
                for entry in range(1, 33)
            )
            add(f"EPUB/c{n}.xhtml", f"""<html xmlns="http://www.w3.org/1999/xhtml"
xml:lang="en"><head><title>Harbor {n:02d}</title></head>
<body><p>Harbor marker {n:02d} stands beside the morning ferry.</p>
<p><img src="i{n}.png" alt="Harbor chart {n:02d}" style="width: 100%; max-width: 240px; height: auto"/></p>
{paragraphs}</body></html>""")
            add(f"EPUB/i{n}.png", illustration(n))


if __name__ == "__main__":
    write_book(sys.argv[1])
