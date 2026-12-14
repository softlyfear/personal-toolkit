"""Inspection: slugs, document classification, section map, protected-block continuations."""

from __future__ import annotations

import contextlib
import json
import re
import tempfile
import unicodedata
from dataclasses import dataclass, replace
from itertools import pairwise
from pathlib import Path

import pymupdf

from pdfprep.ui import PdfPrepError, warn

MB = 1_000_000
TEXT_PAGE_MIN_CHARS = 20
ARTIFACT_MARKERS = ("--part_", "--manifest.", "--document", "--translated")

# OCR swaps Latin letters for their Cyrillic twins at random: "TCHK" and "ТCHK" are one header
_LOOKALIKES = str.maketrans("аеорсухтнмвк", "aeopcyxthmbk")
_FILE_NAME = re.compile(r"^[\w .()-]+\.(pdf|docx?|xlsx?|pptx?|txt)$", re.IGNORECASE)
_CAPTION = re.compile(r"^(рис|fig|табл|tab)\w*\b", re.IGNORECASE)
_LEADER = re.compile(r"(\.\s?){4,}|_{3,}")
# A font embedded without a Unicode map extracts as control codes and private-use glyphs
_UNDECODED = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ue000-\uf8ff\ufffd]")
UNDECODED_MAX_RATIO = 0.1

_CYRILLIC = {
    "а": "a",
    "б": "b",
    "в": "v",
    "г": "g",
    "д": "d",
    "е": "e",
    "ё": "e",
    "ж": "zh",
    "з": "z",
    "и": "i",
    "й": "y",
    "к": "k",
    "л": "l",
    "м": "m",
    "н": "n",
    "о": "o",
    "п": "p",
    "р": "r",
    "с": "s",
    "т": "t",
    "у": "u",
    "ф": "f",
    "х": "h",
    "ц": "ts",
    "ч": "ch",
    "ш": "sh",
    "щ": "sch",
    "ъ": "",
    "ы": "y",
    "ь": "",
    "э": "e",
    "ю": "yu",
    "я": "ya",
}


def slugify(text: str, limit: int = 40) -> str:
    lowered = "".join(_CYRILLIC.get(char, char) for char in text.lower())
    ascii_text = unicodedata.normalize("NFKD", lowered).encode("ascii", "ignore").decode()
    cleaned = re.sub(r"[^a-z0-9]+", "-", ascii_text).strip("-")
    return (cleaned[:limit].rstrip("-")) or "untitled"


def source_key(path: Path) -> str:
    """Stable identity for a source file. Output ownership is compared against this."""
    return str(path.resolve())


@contextlib.contextmanager
def staged_output(dst: Path):
    """Publish only a completely written file, even for an in-place replacement."""
    with tempfile.TemporaryDirectory(dir=dst.parent, prefix=".pdfprep-") as directory:
        staged = Path(directory) / dst.name
        yield staged
        staged.replace(dst)


def slug_owner(result_dir: Path, slug: str) -> str | None:
    marker = result_dir / f"{slug}--source"
    if not marker.is_file():
        return None
    text = marker.read_text(encoding="utf-8").strip()
    return text or None


def claim_slug(result_dir: Path, slug: str, source: Path) -> None:
    result_dir.mkdir(parents=True, exist_ok=True)
    marker = result_dir / f"{slug}--source"
    try:
        with marker.open("x", encoding="utf-8") as handle:
            handle.write(source_key(source) + "\n")
    except FileExistsError:
        if slug_owner(result_dir, slug) != source_key(source):
            raise PdfPrepError(f"{source.name}: slug {slug!r} is already in use") from None


def unique_slugs(paths: list[Path], root: Path, result_dir: Path | None = None) -> dict[Path, str]:
    """Slug per source. result/ is flat and every output name starts with the slug, so two
    `manual.pdf` in different folders would overwrite each other's parts — and a re-run's
    cleanup would delete the other's. Clashing names take their folder path into the slug.

    A clash in a later, separate invocation is the same bug: `{slug}--source` records which
    file owns that slug, and a different file is given a qualified slug instead of inheriting it.
    """
    by_stem: dict[str, list[Path]] = {}
    for path in paths:
        by_stem.setdefault(slugify(path.stem), []).append(path)
    slugs: dict[Path, str] = {}
    used: set[str] = set()
    # A scoped rerun must find its old batch name, and vice versa.
    if result_dir is not None:
        owners = {}
        for marker in sorted(result_dir.glob("*--source")):
            slug = marker.name.removesuffix("--source")
            if re.fullmatch(r"[a-z0-9][a-z0-9-]*", slug):
                used.add(slug)
                owners.setdefault(slug_owner(result_dir, slug), slug)
        for path in paths:
            if (previous := owners.get(source_key(path))) is not None:
                slugs[path] = previous
    for stem_slug, group in by_stem.items():
        for path in group:
            if path in slugs:
                continue
            if len(group) == 1 and stem_slug not in used:
                slug = stem_slug
            else:
                slug = slugify(str(path.relative_to(root).with_suffix("")), limit=60)
            base, suffix = slug, 2
            while slug in used:
                slug, suffix = f"{base}-{suffix}", suffix + 1
            used.add(slug)
            slugs[path] = slug
    if result_dir is not None:
        for path, slug in slugs.items():
            claim_slug(result_dir, slug, path)
    return slugs


def is_artifact(path: Path) -> bool:
    name = path.name.lower()
    return name.endswith("--ocr.pdf") or any(marker in name for marker in ARTIFACT_MARKERS)


def discover(task_dir: Path, scope: list[str] | None = None) -> list[Path]:
    """Every source PDF under task_dir, artifacts of earlier runs excluded."""
    if not task_dir.is_dir():
        raise PdfPrepError(f"Task directory does not exist: {task_dir}")
    # Linux globs are case-sensitive: rglob("*.pdf") silently skips Manual.PDF.
    found = sorted(
        p
        for p in task_dir.rglob("*")
        if p.is_file() and p.suffix.lower() == ".pdf" and not is_artifact(p)
    )
    if not scope:
        return found
    wanted = [s.lower() for s in scope]
    return [
        p
        for p in found
        if any(w in p.name.lower() or w in str(p.relative_to(task_dir)).lower() for w in wanted)
    ]


@dataclass
class Section:
    page: int  # 0-based
    title: str
    level: int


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


def _sections_from_toc_json(path: Path) -> list[Section] | None:
    """A toc.json next to the source: [{"page": 1, "title": "...", "level": 1}, ...]."""
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        warn(f"{path.name}: ignored, cannot parse ({exc})")
        return None
    entries = data.get("sections", data) if isinstance(data, dict) else data
    if not isinstance(entries, list):
        return None
    out: list[Section] = []
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        try:
            page = int(entry.get("page", entry.get("page_number", 0))) - 1
        except (TypeError, ValueError):
            continue
        title = str(entry.get("title", entry.get("name", ""))).strip()
        if page >= 0 and title:
            out.append(Section(page, title, int(entry.get("level", 1) or 1)))
    return out or None


def _sections_from_bookmarks(doc: pymupdf.Document) -> list[Section] | None:
    toc = doc.get_toc(simple=True)
    out = [
        Section(int(page) - 1, str(title).strip(), int(level))
        for level, title, page in toc
        if int(page) >= 1 and str(title).strip()
    ]
    return out or None


def _is_letter_spaced(text: str) -> bool:
    tokens = text.split()
    return len(tokens) >= 4 and all(len(token) == 1 for token in tokens)


def _unspaced(page: pymupdf.Page, bbox: tuple[float, float, float, float]) -> str:
    """Rejoin letter-spaced text: "O P E R A T I N G M A N U A L" reads "OPERATING MANUAL".

    The extracted text has one space between letters and between words alike, so the word
    breaks come from the glyph positions: the gap between words is several letter gaps wide.
    """
    chars = [
        char
        for block in page.get_text("rawdict", clip=pymupdf.Rect(bbox)).get("blocks", [])
        for line in block.get("lines", [])
        for span in line.get("spans", [])
        for char in span.get("chars", [])
        if char["c"].strip()
    ]
    if len(chars) < 2:
        return ""
    gaps = [right["bbox"][0] - left["bbox"][2] for left, right in pairwise(chars)]
    typical = sorted(gaps)[len(gaps) // 2]
    words = [chars[0]["c"]]
    for gap, char in zip(gaps, chars[1:], strict=True):
        if gap > 2 * max(typical, 0.5):
            words.append("")
        words[-1] += char["c"]
    return " ".join(words)


def _page_lines(page: pymupdf.Page) -> list[tuple[float, str]]:
    """Lines in reading order, each with its largest span size rounded to 0.5 pt.

    Rounding matters for OCR'd pages: every word gets a float size from its own box, so
    two lines of one wrapped title never compare equal without it.
    """
    lines: list[tuple[float, str]] = []
    for block in page.get_text("dict").get("blocks", []):
        for line in block.get("lines", []):
            spans = line.get("spans", [])
            text = " ".join("".join(span.get("text", "") for span in spans).split())
            if _is_letter_spaced(text):
                text = _unspaced(page, line["bbox"]) or text
            if text:
                size = max((span.get("size", 0.0) for span in spans), default=0.0)
                lines.append((round(size * 2) / 2, text))
    return lines


# shorter repeated keys are part numbers and section labels, not headers worth prefix-matching
_RUNNING_PREFIX = 12


def _line_key(text: str) -> str:
    return "".join(text.lower().translate(_LOOKALIKES).split())


def _running_keys(pages: list[list[tuple[float, str]]]) -> set[str]:
    """Headers, footers and logos: text repeated on a quarter of the pages or more.

    A logo is often the largest text on every page; left in, it would open a section on
    each of them.
    """
    counts: dict[str, int] = {}
    for lines in pages:
        for key in {_line_key(text) for _, text in lines}:
            counts[key] = counts.get(key, 0) + 1
    threshold = max(3, len(pages) // 4)
    return {key for key, count in counts.items() if count >= threshold}


def _is_running(text: str, running: set[str]) -> bool:
    """A running line, or one that starts with it: a footer and its page number ("…Proprietary"
    + "Page 84 of 119") are one line on some pages and two on others, so the merged form is
    unique on every page and never reaches the repeat count on its own."""
    key = _line_key(text)
    return key in running or any(
        len(prefix) >= _RUNNING_PREFIX and key.startswith(prefix) for prefix in running
    )


def _never_a_title(text: str) -> bool:
    return bool(_LEADER.search(text) or _CAPTION.match(text) or re.search(r"[;:©]", text))


def _is_title(text: str) -> bool:
    letters = [char for char in text if char.isalpha()]
    return len(letters) >= 3 and letters[0].isupper() and text[0].isalnum()


def _opens_lower(text: str) -> bool:
    return next((char.islower() for char in text if char.isalpha()), False)


# "2.1 Title": at most two digits a level, so a year or a quantity never passes for a number
_NUMBERED_HEADING = re.compile(r"^(?P<number>\d{1,2}(?:\.\d{1,2}){0,3}\.?)\s*[-–—)]?\s+[^\W\d_]")
# more numbered lines than this on one page are a list, a diagram or a contents page
_NUMBERED_PER_PAGE = 4
_NUMBERED_MIN_CHAIN = 3
_WORD = re.compile(r"^[^\W\d_]+(?:-[^\W\d_]+)*$")
_LONG_WORD = re.compile(r"[^\W\d_]{3,}")


def _number_depth(number: str) -> int:
    """Outline level of a section number: "1.0" is a chapter, "1.1" a level below it."""
    return max(1, len([part for part in number.split(".") if part.strip("0")]))


def _heading_level(title: str) -> int:
    match = _NUMBERED_HEADING.match(title)
    return _number_depth(match["number"]) if match else 1


def _title_candidates(lines: list[tuple[float, str]], running: set[str]) -> list[tuple[float, str]]:
    return [
        (size, text)
        for size, text in lines
        if len(text) <= 90
        and sum(char.isalpha() for char in text) >= 3
        and not _is_running(text, running)
        and not _never_a_title(text)
    ]


def _numbered_candidates(
    lines: list[tuple[float, str]], running: set[str], body: float
) -> list[str]:
    # an author's numbered heading only has to be larger than the body: numbered list items
    # are set at body size
    found = [
        text
        for size, text in _title_candidates(lines, running)
        if size > body
        and _NUMBERED_HEADING.match(text)
        and _is_title(text)
        and _reads_as_words(text)
    ]
    return found if len(found) <= _NUMBERED_PER_PAGE else []


def _reads_as_words(title: str) -> bool:
    """Whether a numbered line is a title ("2.1 Maintenance of drives") rather than a wiring
    callout ("5 WHBK =COU+010-P4", "24 V DC"): two real words, or one word of four letters or
    more that is not an all-caps code."""
    words = [
        token
        for token in (raw.strip(".,:;()") for raw in title.split()[1:])
        if _WORD.match(token) and sum(char.isalpha() for char in token) >= 3
    ]
    return len(words) >= 2 or any(len(w) >= 4 and not w.isupper() for w in words)


def _number_key(title: str) -> tuple[int, ...]:
    match = _NUMBERED_HEADING.match(title)
    return tuple(int(part) for part in match["number"].rstrip(".").split(".")) if match else ()


def _longest_ascending(keys: list[tuple[int, ...]]) -> list[int]:
    """Positions of the longest strictly increasing run of keys, in order (patience sorting)."""
    tails: list[int] = []
    previous = [-1] * len(keys)
    for position, key in enumerate(keys):
        low, high = 0, len(tails)
        while low < high:
            middle = (low + high) // 2
            if keys[tails[middle]] < key:
                low = middle + 1
            else:
                high = middle
        previous[position] = tails[low - 1] if low else -1
        if low == len(tails):
            tails.append(position)
        else:
            tails[low] = position
    chain: list[int] = []
    position = tails[-1] if tails else -1
    while position >= 0:
        chain.append(position)
        position = previous[position]
    return chain[::-1]


def _numbered_outline(
    pages: list[list[tuple[float, str]]], running: set[str], body: float
) -> dict[int, list[str]]:
    """Numbered headings that form one ascending outline across the document, per page.

    The longest strictly increasing chain of numbers wins: procedure steps restart at "1."
    and diagram callouts come in any order, so neither survives next to a real outline.
    """
    found = [
        (index, title)
        for index, lines in enumerate(pages)
        for title in _numbered_candidates(lines, running, body)
    ]
    chain = _longest_ascending([_number_key(title) for _, title in found])
    if len(chain) < _NUMBERED_MIN_CHAIN:
        return {}
    outline: dict[int, list[str]] = {}
    for position in chain:
        index, title = found[position]
        outline.setdefault(index, []).append(title)
    return outline


def _page_headings(
    lines: list[tuple[float, str]],
    running: set[str],
    body: float,
    numbered: list[str] | None = None,
) -> list[str]:
    """Headings on a page, largest size first; an empty list rather than a guess.

    Size groups are tried top-down while they stand out from the body text, because the
    largest text on a page is often a figure label or a stray OCR fragment and the real
    heading sits one size below it. A wrong title in the index misleads more than a
    missing one, hence every filter here errs towards returning nothing.
    """
    # "2", "2.1", "2.2" at one size on one page are headings of one outline, not a paragraph
    if numbered:
        return numbered
    # Filtered before grouping: a bullet glyph or a part number set at the heading's size
    # would otherwise inflate its group into a "paragraph" and hide the heading.
    lines = _title_candidates(lines, running)
    for size in sorted({size for size, _ in lines}, reverse=True):
        if size < body * 1.15:
            break
        at_size = [index for index, (s, _) in enumerate(lines) if s == size]
        # three or more lines at one size are a paragraph or a table, not a title
        if len(at_size) > 2:
            continue
        texts = [lines[index][1] for index in at_size]
        wraps = (
            len(at_size) == 2
            and at_size[1] == at_size[0] + 1
            and (_opens_lower(texts[1]) or (texts[0].isupper() and texts[1].isupper()))
            # "5 MAINTENANCE" / "6 APPENDIX": a numbered line opens its own heading
            and not _NUMBERED_HEADING.match(texts[1])
        )
        # "HI-" / "SCAN 5180i": a trailing hyphen is a wrap whatever the next line's case
        hyphenated = len(at_size) == 2 and at_size[1] == at_size[0] + 1 and texts[0][-1] == "-"
        if hyphenated:
            texts = ["".join(texts)]
        elif wraps:
            texts = [" ".join(texts)]
        titles = [text.rstrip(" -–—") for text in texts if _is_title(text)]
        if titles:
            return titles
    return []


def _body_size(pages: list[list[tuple[float, str]]]) -> float:
    weighted = sorted((size, len(text)) for lines in pages for size, text in lines)
    half, seen = sum(weight for _, weight in weighted) / 2, 0
    for size, weight in weighted:
        seen += weight
        if seen >= half:
            return size
    return 0.0


def _doc_lines(doc: pymupdf.Document) -> tuple[list[list[tuple[float, str]]], set[str], float]:
    """Per-page lines, the running header/footer keys, and the body text size.

    The body size is the median weighted by characters, not by lines: counted per line,
    footers and drawing labels outnumber the body text and every label looks like a heading.
    """
    pages = [_page_lines(page) for page in doc]
    return pages, _running_keys(pages), _body_size(pages)


def _sections_heuristic(doc: pymupdf.Document) -> list[Section]:
    pages, running, body = _doc_lines(doc)
    outline = _numbered_outline(pages, running, body)
    out: list[Section] = []
    for index, lines in enumerate(pages):
        for title in _page_headings(lines, running, body, outline.get(index)):
            # a heading repeated on the next page continues its section, it does not open one
            if out and _line_key(out[-1].title) == _line_key(title):
                continue
            out.append(Section(index, title, _heading_level(title)))
    if not out or out[0].page != 0:
        out.insert(0, Section(0, (doc.metadata or {}).get("title") or "Document", 1))
    return out


def resolve_file_titles(doc: pymupdf.Document, sections: list[Section]) -> int:
    """A merged document often carries bookmarks named after the files it was built from
    (`95587112.pdf`). Each one is replaced with the heading printed on its page, or with the
    bare file stem when the page has none. Returns how many bookmarks were renamed."""
    targets = [section for section in sections if _FILE_NAME.match(section.title)]
    if not targets:
        return 0
    pages, running, body = _doc_lines(doc)
    for section in targets:
        headings = []
        if 0 <= section.page < len(pages):
            headings = _page_headings(pages[section.page], running, body)
        section.title = (headings[0] if headings else None) or re.sub(
            r"\.[a-z0-9]{1,4}$", "", section.title, flags=re.IGNORECASE
        )
    return len(targets)


_CONTENTS_ENTRY = re.compile(r"^(?P<title>.*?\S)\s*(?:\.\s?){3,}\s*(?P<page>\d{1,4})$")
_SECTION_NUMBER = re.compile(r"^\d+(?:\.\d+)*\.?$")


# a line ending in one of these words ("PROCEDURE OF THE") visibly continues on the next
_CONNECTIVES = frozenset(
    {"a", "an", "and", "at", "by", "for", "from", "in", "of", "on", "or", "the", "to", "with"}
    | {"в", "во", "и", "или", "к", "на", "о", "об", "от", "по", "при", "с", "со", "для", "из"}
)


def _wrapped_head(head: list[str], tail: str, numbered: bool) -> bool:
    """Whether `head` lines and the leader-carrying `tail` are one wrapped entry."""
    if not head or _SECTION_NUMBER.match(tail.split()[0]):
        return False
    if _opens_lower(tail):
        return True
    # a capitalised tail may just as well be the next entry, or a running header sits in
    # `head`; only a numbered entry whose head visibly continues is joined
    last = head[-1]
    continues = (
        (all(line.isupper() for line in head) and tail.isupper())
        or last.endswith("-")
        or last.split()[-1].lower() in _CONNECTIVES
    )
    return numbered and continues


def _contents_entries(doc: pymupdf.Document) -> list[tuple[str, str, int]]:
    """(number, title, printed page) from a printed table of contents with dot leaders.

    The number often sits on a line of its own ("1.0" / "Introduction .... 12"), and a long
    entry wraps over up to three lines before the one that carries the leader and the page
    ("3.1" / "PRELIMINARY LAYOUT INSPECTION" / "AND POSITIONING .... 11").
    """
    entries: list[tuple[str, str, int]] = []
    for page in doc.pages(0, min(doc.page_count, 20)):
        number_line = ""
        head: list[str] = []
        for raw in page.get_text("text").splitlines():
            line = " ".join(raw.split())
            if not line:
                continue
            match = _CONTENTS_ENTRY.match(line)
            if not match:
                if _SECTION_NUMBER.match(line):
                    number_line, head = line, []
                else:
                    head = [*head, line][-3:]
                continue
            title = match["title"]
            number = ""
            if _wrapped_head(head, title, bool(number_line)):
                # "PANEL-" / "SHAPE VERSION" is one word broken at its hyphen
                title = "".join(part if part.endswith("-") else f"{part} " for part in head) + title
                number = number_line
            elif not head:
                number = number_line
            first, _, rest = title.partition(" ")
            if not number and _SECTION_NUMBER.match(first) and rest:
                number, title = first, rest
            if not _CAPTION.match(title) and sum(char.isalpha() for char in title) >= 3:
                entries.append((number, title, int(match["page"])))
            number_line, head = "", []
    return entries


def _sections_from_contents(doc: pymupdf.Document) -> list[Section] | None:
    """Sections from the printed contents, each one kept only if its title is found on the
    page it points to. The offset between printed and physical page numbers is the one
    that verifies the most entries; under 60% verified, the contents are not trusted."""
    entries = _contents_entries(doc)
    if len(entries) < 5:
        return None
    printed = [page for _, _, page in entries]
    if sum(b < a for a, b in pairwise(printed)) > len(printed) // 10:
        return None
    page_keys = [_line_key(page.get_text("text")) for page in doc]
    title_keys = [_line_key(title)[:30] for _, title, _ in entries]

    def verified(offset: int) -> list[int]:
        found = []
        for index, (key, page) in enumerate(zip(title_keys, printed, strict=True)):
            physical = page - 1 + offset
            if 0 <= physical < doc.page_count and key in page_keys[physical]:
                found.append(index)
        return found

    best = max((verified(offset) for offset in range(-10, 31)), key=len)
    if len(best) < 0.6 * len(entries):
        return None
    offset = next(o for o in range(-10, 31) if verified(o) == best)
    # the contents of one volume in a merged document would put the rest into its last section
    if printed[best[-1]] - 1 + offset < doc.page_count // 2:
        return None
    out: list[Section] = []
    numbered_level = 0
    for index in best:
        number, title, page = entries[index]
        if number:
            numbered_level = _number_depth(number)
            level = numbered_level
        else:
            # an unnumbered entry sits under the numbered one before it
            level = numbered_level + 1 if numbered_level else 1
        out.append(Section(page - 1 + offset, f"{number} {title}".strip(), level))
    out.sort(key=lambda section: section.page)
    return _with_front_matter(doc, out)


def _with_front_matter(doc: pymupdf.Document, sections: list[Section]) -> list[Section]:
    """Name the pages before the first section after the largest heading on the first page."""
    if sections and sections[0].page == 0:
        return sections
    # the first few pages are enough to tell a running footer from the cover's title
    opening = [_page_lines(page) for page in doc.pages(0, min(doc.page_count, 8))]
    running = _running_keys(opening) if len(opening) >= 3 else set()
    # the cover's own body size: measured across several pages, a company name or logo wins
    headings = _page_headings(opening[0], running, _body_size(opening[:1]))
    title = (headings[0] if headings else None) or (doc.metadata or {}).get("title")
    return [Section(0, title or "Front matter", 1), *sections]


def _sections_from_listing(doc: pymupdf.Document) -> list[Section] | None:
    """A printed outline without page numbers ("2.1 - Safety Labels Used", no leader).

    Each entry is looked up as a line of its own on the pages after the list, in order, so
    a mention inside a paragraph never counts. The same bars as the printed contents hold:
    60% of the entries found, and the last one in the second half of the document.
    """
    best_page, entries = -1, []
    for index in range(min(doc.page_count, 20)):
        found = [
            text
            for _, text in _page_lines(doc[index])
            # one word is enough here ("1 - INTRODUCTION"): five ascending numbers on one page,
            # each found again as a line of its own, already rule out stray labels
            if _NUMBERED_HEADING.match(text)
            and _LONG_WORD.search(text.split(maxsplit=1)[-1])
            and not _LEADER.search(text)
        ]
        chain = _longest_ascending([_number_key(text) for text in found])
        if len(chain) >= 5 and len(chain) >= 0.8 * len(found) and len(chain) > len(entries):
            best_page, entries = index, [found[position] for position in chain]
    if best_page < 0:
        return None
    page_keys = [{_line_key(text) for _, text in _page_lines(page)} for page in doc]
    out: list[Section] = []
    cursor = best_page + 1
    for title in entries:
        key = _line_key(title)
        hit = next((i for i in range(cursor, doc.page_count) if key in page_keys[i]), None)
        if hit is not None:
            out.append(Section(hit, title, _heading_level(title)))
            cursor = hit
    if len(out) < 0.6 * len(entries) or out[-1].page < doc.page_count // 2:
        return None
    return _with_front_matter(doc, out)


def section_map(
    doc: pymupdf.Document, source: Path, toc_json: Path | None
) -> tuple[list[Section], str]:
    candidate = toc_json if toc_json else source.with_name("toc.json")
    sections = _sections_from_toc_json(candidate)
    if sections:
        return sections, "toc_json"
    sections = _sections_from_bookmarks(doc)
    if sections:
        return sections, "bookmarks"
    sections = _sections_from_contents(doc) or _sections_from_listing(doc)
    if sections:
        return sections, "contents"
    return _sections_heuristic(doc), "heuristic"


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


_LIST_MARKER = re.compile(r"^\s*([-•*‣◦]|\(?\d{1,3}[.)]|[a-z][.)])\s+")


def _placed_lines(page: pymupdf.Page) -> list[tuple[float, float, str]]:
    """(top, bottom, text) per line, top to bottom."""
    lines = []
    for block in page.get_text("dict").get("blocks", []):
        for line in block.get("lines", []):
            text = " ".join("".join(s.get("text", "") for s in line.get("spans", [])).split())
            if text:
                lines.append((line["bbox"][1], line["bbox"][3], text))
    return sorted(lines)


def continuation_pages(doc: pymupdf.Document) -> set[int]:
    """0-based pages that continue a protected block from the previous page.

    Cutting immediately before such a page would split a table, a list or a figure from
    its caption, so these page indexes are not allowed cut points. Running headers and
    footers are left out of every test: they sit at the edge of each page, so counting them
    made a third of all pages look like continuations and blocked real section starts.
    """
    placed = [_placed_lines(page) for page in doc]
    running = _running_keys([[(0.0, text) for _, _, text in lines] for lines in placed])
    bottom_table: list[bool] = []
    top_table: list[bool] = []
    bottom_image: list[bool] = []
    first_line: list[str] = []
    last_line: list[str] = []

    for page, lines in zip(doc, placed, strict=True):
        rect = page.rect
        height = rect.height or 1.0
        body = [
            (top, bottom, text)
            for top, bottom, text in lines
            if not _is_running(text, running) and sum(char.isalpha() for char in text) >= 3
        ]
        tables = []
        try:
            tables = [t.bbox for t in page.find_tables().tables]
        except Exception:  # heuristic detector; an unparsable page simply has no tables
            tables = []
        # a drawing border is detected as one page-sized table on every sheet
        tables = [
            bbox
            for bbox in tables
            if not (bbox[2] - bbox[0] >= rect.width * 0.88 and bbox[3] - bbox[1] >= height * 0.88)
        ]
        bottom_table.append(any(bbox[3] >= height * 0.90 for bbox in tables))
        # text above the table means the page opens with something else, e.g. a new heading
        top_table.append(
            any(
                bbox[1] <= height * 0.18 and not any(bottom <= bbox[1] for _, bottom, _ in body)
                for bbox in tables
            )
        )
        bottom_image.append(
            any(
                box.y1 >= height * 0.80
                for xref in (image[0] for image in page.get_images(full=True))
                for box in page.get_image_rects(xref)
            )
        )
        first_line.append(body[0][2] if body else "")
        last_line.append(body[-1][2] if body else "")

    continues: set[int] = set()
    for index in range(1, doc.page_count):
        if bottom_table[index - 1] and top_table[index]:
            continues.add(index)
            continue
        if bottom_image[index - 1] and _CAPTION.match(first_line[index]):
            continues.add(index)
            continue
        if _LIST_MARKER.match(first_line[index]) and _LIST_MARKER.match(last_line[index - 1]):
            continues.add(index)
    return continues
