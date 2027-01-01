"""Split output records and their JSON, Markdown and plain-text indexes."""

from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path

from pdfprep.pdfdoc import DocInfo
from pdfprep.sections import Section


@dataclass
class Part:
    file: str
    first_page: int  # 0-based inclusive
    last_page: int  # 0-based inclusive
    size_bytes: int
    sections: list[Section]
    forced_split: bool = False
    forced_split_reason: str | None = None
    section_split: bool = False
    # The boundary after this part cuts a section or a protected block in two
    cut_inside: bool = False
    continues_from: str | None = None
    continues_in: str | None = None

    @property
    def chapters(self) -> list[str]:
        return [section.title for section in self.sections]


@dataclass
class SplitResult:
    info: DocInfo
    branch: str
    result_dir: Path
    parts: list[Part] = field(default_factory=list)
    replaced: int = 0
    notes: list[str] = field(default_factory=list)
    ocr_applied: bool = False
    ocr_engine: str | None = None
    compressed_from: int = 0
    compressed_to: int = 0
    checks: list[tuple[str, str, str]] = field(default_factory=list)


# The index is read by Claude inside a Project, after upload: there are no folders there, and
# the size of a part matters only before upload. So it carries what helps to find and cite
# content — sections with their pages, cut boundaries, text-quality caveats — and nothing
# about the local disk. The console validation table still reports sizes.

INDEX_SUFFIXES = ("json", "md", "txt")


def _page(section: Section, branch: str) -> int | None:
    return None if branch == "B" else section.page + 1


def _manifest_payload(result: SplitResult) -> dict:
    return {
        "source_file": result.info.path.name,
        "total_pages": result.info.pages,
        "toc_source": result.info.toc_source,
        "ocr_applied": result.ocr_applied,
        "parts": [
            {
                "file": part.file,
                "pages_original": (
                    None if result.branch == "B" else [part.first_page + 1, part.last_page + 1]
                ),
                "chapters": [
                    {"title": s.title, "page": _page(s, result.branch)} for s in part.sections
                ],
                "forced_split": part.forced_split,
                "forced_split_reason": part.forced_split_reason,
                "section_split": part.section_split,
                "continues_from": part.continues_from,
                "continues_in": part.continues_in,
            }
            for part in result.parts
        ],
    }


def _page_ranges(pages: tuple[int, ...]) -> str:
    """0-based pages -> "12, 40–47" in original 1-based numbering."""
    spans: list[list[int]] = []
    for page in sorted(pages):
        if spans and page == spans[-1][1] + 1:
            spans[-1][1] = page
        else:
            spans.append([page, page])
    return ", ".join(f"{a + 1}" if a == b else f"{a + 1}–{b + 1}" for a, b in spans)


def _caveats(result: SplitResult) -> list[str]:
    info = result.info
    lines: list[str] = []
    if info.toc_source == "bookmarks":
        line = "Section titles come from the PDF's bookmarks."
        if info.renamed_sections:
            line += (
                f" {info.renamed_sections} of them were file names and were replaced with the"
                " heading printed on their page; a bare number or drawing code is a bookmark"
                " whose page has no readable heading."
            )
        lines.append(line)
    elif info.toc_source == "contents":
        lines.append(
            "Section titles come from the document's printed table of contents; entries whose"
            " title was not found on their page were left out."
        )
    elif info.toc_source == "heuristic":
        lines.append(
            "Section titles were inferred from font size: expect some to be missing and a few"
            " to be figure labels rather than headings."
        )
    else:
        lines.append("Section titles come from a supplied toc.json.")
    if info.undecoded_pages and not result.ocr_applied:
        lines.append(
            f"Pages {_page_ranges(info.undecoded_pages)} have a text layer that does not decode"
            " to readable text (fonts without a Unicode map): read them from the page image,"
            " their extracted text is noise."
        )
    if result.ocr_applied:
        lines.append(
            f"The text layer was produced by OCR ({result.ocr_engine}): numbers, part codes,"
            " units and quoted wording may be misrecognised — check the page image before"
            " relying on them."
        )
    return lines


def _span(part: Part) -> str:
    return f"{part.first_page + 1}–{part.last_page + 1}"


def _continuation_note(part: Part) -> str | None:
    if not part.continues_in:
        return None
    what = "a table, list or figure" if part.forced_split else "a section"
    return f"The last page cuts {what} in two; it continues in `{part.continues_in}`."


def _index_markdown(result: SplitResult) -> str:
    info, branch = result.info, result.branch
    count = len(result.parts)
    kind = ("PDF part" if branch == "A" else "Markdown file") + ("s" if count != 1 else "")
    out = [f"# {info.path.name} — index", ""]
    intro = f"{info.pages} pages, split into {count} {kind} for this Project."
    if branch == "A":
        intro += (
            " All page numbers are those of the original document: page K inside a part is"
            " original page (the part's first page + K − 1)."
        )
    out += [intro, "", *(f"- {line}" for line in _caveats(result)), ""]

    if branch == "A":
        out += ["| Part | Pages | Opens with | File |", "|---:|---|---|---|"]
        for number, part in enumerate(result.parts, start=1):
            out.append(f"| {number} | {_span(part)} | {part.chapters[0]} | `{part.file}` |")
        out.append("")

    for number, part in enumerate(result.parts, start=1):
        heading = f"## Part {number}"
        if branch == "A":
            heading += f" · pages {_span(part)}"
        out += [heading, "", f"`{part.file}`", ""]
        for section in part.sections:
            indent = "  " * (max(1, section.level) - 1)
            if branch == "B":
                out.append(f"{indent}- {section.title}")
            elif section.page < part.first_page:
                out.append(f"{indent}- {section.title} — continued from p. {section.page + 1}")
            else:
                out.append(f"{indent}- p. {section.page + 1} — {section.title}")
        if part.continues_from:
            out += ["", f"> Opens mid-way: the first page continues `{part.continues_from}`."]
        if note := _continuation_note(part):
            out += ["", f"> {note}"]
        out.append("")
    return "\n".join(out).rstrip() + "\n"


def _index_text(result: SplitResult) -> str:
    """The same index as plain text: no markup, one line per section, easy to grep."""
    info, branch = result.info, result.branch
    out = [f"{info.path.name} — index", ""]
    count = len(result.parts)
    out.append(f"{info.pages} pages, {count} part{'s' if count != 1 else ''}.")
    if branch == "A":
        out.append(
            "Page numbers are the original document's; page K inside a part ="
            " the part's first page + K - 1."
        )
    out += [*_caveats(result), ""]
    for number, part in enumerate(result.parts, start=1):
        span = f"  pages {part.first_page + 1}-{part.last_page + 1}" if branch == "A" else ""
        out.append(f"PART {number}{span}  {part.file}")
        for section in part.sections:
            indent = "  " * max(1, section.level)
            if branch == "B":
                out.append(f"{indent}{section.title}")
            elif section.page < part.first_page:
                out.append(f"{indent}(continued from p.{section.page + 1}) {section.title}")
            else:
                out.append(f"{indent}p.{section.page + 1:<5} {section.title}")
        if part.continues_from:
            out.append(f"  <- opens mid-way, continues {part.continues_from}")
        if part.continues_in:
            out.append(f"  -> cut at the end, continues in {part.continues_in}")
        out.append("")
    return "\n".join(out).rstrip() + "\n"


def write_manifest(result: SplitResult) -> None:
    """Three renderings of one index; which to upload is the operator's call.

    json for structured lookup, md for Claude to read as a table of contents, txt for the
    same content without markup.
    """
    renderings = {
        "json": json.dumps(_manifest_payload(result), ensure_ascii=False, indent=2) + "\n",
        "md": _index_markdown(result),
        "txt": _index_text(result),
    }
    for suffix, text in renderings.items():
        (result.result_dir / f"{result.info.slug}--manifest.{suffix}").write_text(
            text, encoding="utf-8"
        )
