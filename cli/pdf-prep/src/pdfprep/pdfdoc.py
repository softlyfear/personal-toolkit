"""Open and classify documents and assemble inspection results."""

from __future__ import annotations

import contextlib
import re
from dataclasses import dataclass, replace
from pathlib import Path

import pymupdf

# Preserve existing pdfdoc imports for callers of the extracted helpers.
from pdfprep.files import ARTIFACT_MARKERS as ARTIFACT_MARKERS
from pdfprep.files import claim_slug as claim_slug
from pdfprep.files import discover as discover
from pdfprep.files import is_artifact as is_artifact
from pdfprep.files import slug_owner as slug_owner
from pdfprep.files import slugify
from pdfprep.files import source_key as source_key
from pdfprep.files import staged_output as staged_output
from pdfprep.files import unique_slugs as unique_slugs
from pdfprep.sections import Section, resolve_file_titles, section_map
from pdfprep.sections import continuation_pages as continuation_pages
from pdfprep.ui import PdfPrepError

MB = 1_000_000
TEXT_PAGE_MIN_CHARS = 20
# A font embedded without a Unicode map extracts as control codes and private-use glyphs
_UNDECODED = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ue000-\uf8ff\ufffd]")
UNDECODED_MAX_RATIO = 0.1


@dataclass
class DocInfo:
    path: Path
    slug: str
    pages: int
    size_bytes: int
    kind: str  # TextBased | Scanned | ImageBased | Mixed
    has_tables: bool
    has_images: bool
    text_pages: int
    sections: list[Section]
    toc_source: str  # toc_json | bookmarks | contents | heuristic
    renamed_sections: int = 0  # bookmarks named after files, replaced with the page heading
    undecoded_pages: tuple[int, ...] = ()  # 0-based; a text layer that is not readable text


def text_layer(page: pymupdf.Page) -> str:
    """ "readable" when the page carries text, "undecoded" when it carries only glyph codes
    (as unreadable as a scan, and it needs OCR just the same), else "none"."""
    text = "".join(page.get_text("text").split())
    if len(text) < TEXT_PAGE_MIN_CHARS:
        return "none"
    if len(_UNDECODED.findall(text)) / len(text) >= UNDECODED_MAX_RATIO:
        return "undecoded"
    return "readable"


def open_doc(path: Path) -> pymupdf.Document:
    try:
        doc = pymupdf.open(path)
    except Exception as exc:
        raise PdfPrepError(f"{path.name}: cannot open ({exc})") from exc
    if doc.needs_pass:
        doc.close()
        raise PdfPrepError(f"{path.name}: encrypted, no password supplied")
    if doc.page_count == 0:
        doc.close()
        raise PdfPrepError(f"{path.name}: no pages")
    return doc


def classify(doc: pymupdf.Document) -> tuple[str, bool, bool, int, tuple[int, ...]]:
    text_pages = 0
    undecoded: list[int] = []
    has_images = False
    has_tables = False
    for page in doc:
        # Same test as ocr.pages_without_text, so classification and OCR agree on a page
        layer = text_layer(page)
        if layer == "readable":
            text_pages += 1
        elif layer == "undecoded":
            undecoded.append(page.number)
        if not has_images and page.get_images(full=True):
            has_images = True
        if not has_tables:
            # find_tables is heuristic and raises on odd content streams
            with contextlib.suppress(Exception):
                has_tables = bool(page.find_tables().tables)
    total = doc.page_count
    if text_pages == 0:
        kind = "Scanned" if has_images else "ImageBased"
    elif text_pages == total and not has_images and not has_tables:
        kind = "TextBased"
    elif text_pages == total:
        kind = "TextBased" if not has_images else "Mixed"
    else:
        kind = "Mixed"
    return kind, has_tables, has_images, text_pages, tuple(undecoded)


def _mapped_sections(
    doc: pymupdf.Document, source: Path, toc_json: Path | None
) -> tuple[list[Section], str, int]:
    sections, toc_source = section_map(doc, source, toc_json)
    renamed = resolve_file_titles(doc, sections) if toc_source == "bookmarks" else 0
    return sections, toc_source, renamed


def remap_sections(info: DocInfo, text_copy: Path) -> DocInfo:
    """Rebuild the section map from a copy that gained a text layer through OCR.

    The map built at intake came from a scan with no text, so it holds one section at most.
    Identity fields (path, size, slug) stay the original source's: they drive the
    source-intact check and the output names.
    """
    doc = open_doc(text_copy)
    try:
        sections, toc_source, renamed = _mapped_sections(doc, info.path, None)
    finally:
        doc.close()
    return replace(info, sections=sections, toc_source=toc_source, renamed_sections=renamed)


def inspect(path: Path, toc_json: Path | None = None) -> DocInfo:
    doc = open_doc(path)
    try:
        kind, has_tables, has_images, text_pages, undecoded = classify(doc)
        sections, toc_source, renamed = _mapped_sections(doc, path, toc_json)
        return DocInfo(
            path=path,
            slug=slugify(path.stem),
            pages=doc.page_count,
            size_bytes=path.stat().st_size,
            kind=kind,
            has_tables=has_tables,
            has_images=has_images,
            text_pages=text_pages,
            sections=sections,
            toc_source=toc_source,
            renamed_sections=renamed,
            undecoded_pages=undecoded,
        )
    finally:
        doc.close()
