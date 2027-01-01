"""Splitting a PDF into upload-ready parts for the Files section of a Claude Project.

Every part stays inside both limits, parts cover the source exactly once, and a boundary
falls on a page that starts a section and does not cut a table, list or figure caption.
Where no such boundary exists the part is flagged in the manifest instead of being moved.
"""

from __future__ import annotations

import re
import shutil
import tempfile
from contextlib import contextmanager
from itertools import pairwise
from pathlib import Path

import pikepdf
import pymupdf

from pdfprep import compress
from pdfprep.config import Config
from pdfprep.extract import blocks_to_markdown, extract_blocks
from pdfprep.files import claim_slug, slug_owner, slugify, source_key
from pdfprep.manifest import INDEX_SUFFIXES, Part, SplitResult, write_manifest
from pdfprep.pdfdoc import MB, DocInfo, open_doc
from pdfprep.sections import Section, continuation_pages
from pdfprep.ui import PdfPrepError, warn
from pdfprep.validation import validate


def _write_range(
    source: Path, first: int, last: int, dst: Path, sections: list[Section] | None = None
) -> int:
    # add_pages_from, not pages.extend: the latter drops AcroForm fields and named
    # destinations, which pikepdf reports as a PageCopyWarning on any document that has them
    with pikepdf.open(source) as src, pikepdf.Pdf.new() as out:
        out.add_pages_from(src, range(first, last + 1))
        out.save(
            dst,
            compress_streams=True,
            object_stream_mode=pikepdf.ObjectStreamMode.generate,
            deterministic_id=True,
        )
    if sections is not None:
        _carry_bookmarks(dst, sections, first, last)
    return dst.stat().st_size


def _carry_bookmarks(part: Path, sections: list[Section], first: int, last: int) -> None:
    """Re-attach the slice of the source outline that falls inside this part."""
    inside = [section for section in sections if first <= section.page <= last]
    if not inside:
        return
    # set_toc rejects an outline that does not start at level 1 or that skips a level,
    # and a slice of a larger document routinely does both
    entries: list[list] = []
    previous = 0
    for section in inside:
        level = 1 if not entries else min(section.level, previous + 1)
        entries.append([max(1, level), section.title, section.page - first + 1])
        previous = max(1, level)
    doc = pymupdf.open(part)
    try:
        doc.set_toc(entries)
        doc.saveIncr()
    except Exception as exc:  # a part without its outline is still a valid deliverable
        warn(f"{part.name}: could not carry the outline ({exc})")
    finally:
        doc.close()


def _largest_fitting(source: Path, start: int, hi: int, limit: int, probe: Path) -> int:
    """Largest last-page index in [start, hi] whose part stays within `limit` bytes."""
    if _write_range(source, start, start, probe) > limit:
        return start
    low, high, best = start, hi, start
    while low <= high:
        mid = (low + high) // 2
        if _write_range(source, start, mid, probe) <= limit:
            best, low = mid, mid + 1
        else:
            high = mid - 1
    return best


def _unique_slug(title: str, used: set[str]) -> str:
    slug = base = slugify(title)
    suffix = 2
    while slug in used:
        slug = f"{base}-{suffix}"
        suffix += 1
    used.add(slug)
    return slug


def _part_sections(sections: list[Section], first: int, last: int) -> list[Section]:
    """Every section opening inside the part; a part that opens mid-section also gets the
    section it continues, first, with that section's own (earlier) start page."""
    inside = [s for s in sections if first <= s.page <= last]
    if inside and inside[0].page == first:
        return inside
    before = [s for s in sections if s.page < first]
    lead = [before[-1]] if before else []
    return (lead + inside) or [Section(first, "Untitled", 1)]


def _plan_parts(
    source: Path,
    total: int,
    section_pages: set[int],
    continues: set[int],
    max_pages: int,
    limit_bytes: int,
    probe: Path,
) -> list[tuple[int, int, bool, bool, str | None, bool]]:
    """-> list of (first, last, section_split, forced_split, forced_reason, cut_inside)."""
    plan: list[tuple[int, int, bool, bool, str | None, bool]] = []
    start = 0
    while start < total:
        hi = min(start + max_pages, total) - 1
        last = _largest_fitting(source, start, hi, limit_bytes, probe)
        section_split = False
        forced = False
        cut_inside = False
        reason: str | None = None

        if last < total - 1:
            snapped = next(
                (
                    page - 1
                    for page in range(last + 1, start, -1)
                    if page not in continues and page in section_pages
                ),
                None,
            )
            if snapped is None:
                snapped = next(
                    (page - 1 for page in range(last + 1, start, -1) if page not in continues),
                    None,
                )
                section_split = snapped is not None
            if snapped is None:
                forced = True
                cut_inside = True
                reason = (
                    "no allowed cut point between the section start and the size/page limit; "
                    "a protected block spans the whole span"
                )
            else:
                last = snapped
                cut_inside = section_split

        if last < start:
            last = start
        if last == start and _write_range(source, start, start, probe) > limit_bytes:
            forced = True
            reason = "a single page exceeds the size limit even after compression"
        plan.append((start, last, section_split, forced, reason, cut_inside))
        start = last + 1
    return plan


def _branch_b(doc: pymupdf.Document, result: SplitResult, cfg: Config) -> None:
    blocks = extract_blocks(doc)
    markdown = blocks_to_markdown(blocks, result.info.path.stem)
    limit = int(cfg.max_part_mb * MB)
    single = result.result_dir / f"{result.info.slug}--document.md"
    payload = markdown.encode("utf-8")
    if len(payload) <= limit:
        single.write_bytes(payload)
        result.parts.append(
            Part(
                file=single.name,
                first_page=0,
                last_page=doc.page_count - 1,
                size_bytes=len(payload),
                sections=_part_sections(result.info.sections, 0, doc.page_count - 1),
            )
        )
        return

    lines = markdown.splitlines()
    # The document title is the only H1, so splitting on "# " alone would yield one file:
    # cut on the shallowest heading level that actually repeats in the text.
    # Lines inside a code fence are source text, not headings, even when they start with "# ".
    visible = _lines_outside_fences(lines)
    marker = next(
        (m for m in ("# ", "## ", "### ") if sum(line.startswith(m) for line in visible) > 1),
        "# ",
    )
    chunks: list[tuple[str, list[str]]] = []
    current_title, current_lines = result.info.path.stem, []
    fenced = False
    for line in lines:
        if line.startswith("```"):
            fenced = not fenced
            current_lines.append(line)
            continue
        if not fenced and line.startswith(marker):
            if current_lines:
                chunks.append((current_title, current_lines))
            current_title, current_lines = line[len(marker) :].strip(), [line]
        else:
            current_lines.append(line)
    chunks.append((current_title, current_lines))

    used: set[str] = set()
    for index, (title, lines) in enumerate(chunks, start=1):
        name = f"{result.info.slug}--{index:02d}_{_unique_slug(title, used)}.md"
        path = result.result_dir / name
        data = ("\n".join(lines).strip() + "\n").encode("utf-8")
        path.write_bytes(data)
        result.parts.append(
            Part(
                file=name,
                first_page=0,
                last_page=doc.page_count - 1,
                size_bytes=len(data),
                sections=[Section(0, title, 1)],
            )
        )


def _lines_outside_fences(lines: list[str]) -> list[str]:
    visible: list[str] = []
    fenced = False
    for line in lines:
        if line.startswith("```"):
            fenced = not fenced
            continue
        if not fenced:
            visible.append(line)
    return visible


def _previous_outputs(result_dir: Path, slug: str) -> list[Path]:
    prefix = f"{slug}--"
    fixed = {"document.md", *(f"manifest.{suffix}" for suffix in INDEX_SUFFIXES)}
    numbered = re.compile(r"(?:part_[0-9]{3,}_[a-z0-9-]+\.pdf|[0-9]{2,}_[a-z0-9-]+\.md)")
    return [
        path
        for path in result_dir.glob(f"{prefix}*")
        if path.is_file()
        and ((name := path.name.removeprefix(prefix)) in fixed or numbered.fullmatch(name))
    ]


@contextmanager
def _held_previous_run(result_dir: Path, slug: str, source: Path):
    """Move this slug's previous output aside until the new run finishes.

    Deleting first meant a failed re-run left neither the old set nor a new one.
    A slug owned by a different source is not ours to move.
    """
    owner = slug_owner(result_dir, slug)
    if owner and owner != source_key(source):
        raise PdfPrepError(f"{source.name}: result slug {slug!r} belongs to another document")
    stash = Path(tempfile.mkdtemp(prefix=f".{slug}-previous-", dir=result_dir))
    moved = 0
    ready = False
    try:
        for path in _previous_outputs(result_dir, slug):
            path.rename(stash / path.name)
            moved += 1
        ready = True
        yield moved
    except BaseException:
        if ready:
            for path in _previous_outputs(result_dir, slug):
                path.unlink()
        for path in stash.iterdir():
            path.replace(result_dir / path.name)
        stash.rmdir()
        raise
    else:
        shutil.rmtree(stash, ignore_errors=True)


def split_source(
    source: Path,
    cfg: Config,
    doc_info: DocInfo,
    *,
    ocr_pages: int = 0,
    ocr_engine: str | None = None,
) -> SplitResult:
    result_dir = cfg.result_dir
    result_dir.mkdir(parents=True, exist_ok=True)
    with _held_previous_run(result_dir, doc_info.slug, doc_info.path) as replaced:
        result = _split_prepared(source, cfg, doc_info, replaced)
        if ocr_engine:
            result.ocr_applied = True
            result.ocr_engine = ocr_engine
            result.notes.append(f"OCR text layer added to {ocr_pages} pages")
        write_manifest(result)
        result.checks = validate(result, cfg)
        failed = [f"{name}: {detail}" for name, status, detail in result.checks if status == "fail"]
        if failed:
            raise PdfPrepError(
                f"{doc_info.path.name}: split validation failed: " + "; ".join(failed)
            )
        if not slug_owner(result_dir, doc_info.slug):
            claim_slug(result_dir, doc_info.slug, doc_info.path)
        return result


def _split_prepared(source: Path, cfg: Config, doc_info: DocInfo, replaced: int) -> SplitResult:
    result_dir = cfg.result_dir
    result = SplitResult(info=doc_info, branch="A", result_dir=result_dir)
    result.replaced = replaced

    branch_b = doc_info.kind == "TextBased" and not doc_info.has_tables and not doc_info.has_images
    if branch_b:
        result.branch = "B"
        doc = open_doc(source)
        try:
            _branch_b(doc, result, cfg)
        finally:
            doc.close()
        return result

    cfg.work_dir.mkdir(parents=True, exist_ok=True)
    limit_bytes = int(cfg.max_part_mb * MB)
    staged = cfg.work_dir / f"{doc_info.slug}--staged.pdf"
    try:
        compressed = compress.compress_file(
            source,
            staged,
            target_dpi=cfg.target_dpi,
            jpeg_quality=cfg.jpeg_quality,
            verify_dpi=cfg.verify_dpi,
            verify_sample=cfg.verify_sample_pages,
            work_dir=cfg.work_dir,
        )
    # compression is an optimisation: a rejected one must not cost the whole split
    except PdfPrepError as exc:
        warn(f"{exc} — splitting the uncompressed source")
        shutil.copyfile(source, staged)
        compressed = None
    result.compressed_from = source.stat().st_size
    result.compressed_to = staged.stat().st_size
    if compressed is None:
        result.notes.append("compression was rejected by its checks; parts carry the source as is")
    elif compressed.lossy_applied:
        result.notes.append(
            f"lossy pass applied before splitting: {compressed.images_recoded} images "
            f"downsampled to {cfg.target_dpi} dpi / JPEG q{cfg.jpeg_quality}"
        )

    doc = open_doc(staged)
    try:
        continues = continuation_pages(doc)
        total = doc.page_count
    finally:
        doc.close()
    section_pages = {s.page for s in doc_info.sections} | {0}

    probe = cfg.work_dir / f"{doc_info.slug}--probe.pdf"
    plan = _plan_parts(
        staged, total, section_pages, continues, cfg.max_part_pages, limit_bytes, probe
    )
    if probe.exists():
        probe.unlink()

    used: set[str] = set()
    for index, (first, last, section_split, forced, reason, cut_inside) in enumerate(plan, start=1):
        sections = _part_sections(doc_info.sections, first, last)
        # named after the first section that opens here, not the one it merely continues
        opener = next((s for s in sections if s.page >= first), sections[0])
        name = f"{doc_info.slug}--part_{index:03d}_{_unique_slug(opener.title, used)}.pdf"
        path = result_dir / name
        size = _write_range(staged, first, last, path, doc_info.sections)

        if size > limit_bytes and not forced:
            # The staged source is already downsampled, so this pass only restructures the part;
            # it still helps, because a slice drops resources the whole document shared.
            try:
                size = compress.compress_file(
                    path,
                    path,
                    target_dpi=cfg.target_dpi,
                    jpeg_quality=cfg.jpeg_quality,
                    verify_dpi=cfg.verify_dpi,
                    verify_sample=cfg.verify_sample_pages,
                    work_dir=cfg.work_dir,
                ).size_out
            except PdfPrepError as exc:
                warn(str(exc))
            if size > limit_bytes:
                forced = True
                reason = f"part still {size / MB:.2f} MB after recompression"
            else:
                result.notes.append(f"{name}: recompressed to fit {cfg.max_part_mb} MB")

        result.parts.append(
            Part(
                file=name,
                first_page=first,
                last_page=last,
                size_bytes=size,
                sections=sections,
                forced_split=forced,
                forced_split_reason=reason,
                section_split=section_split,
                cut_inside=cut_inside,
            )
        )

    for part, following in pairwise(result.parts):
        if part.cut_inside:
            part.continues_in = following.file
            following.continues_from = part.file

    if staged.exists():
        staged.unlink()
    return result
