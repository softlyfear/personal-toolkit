"""Validate delivered parts, page coverage, bookmarks and index consistency."""

from __future__ import annotations

import json

import pymupdf

from pdfprep.config import Config
from pdfprep.manifest import INDEX_SUFFIXES, SplitResult
from pdfprep.pdfdoc import MB


def _check_index(result: SplitResult, names: list[str]) -> tuple[str, str, str]:
    """All three renderings exist, the json lists exactly the delivered files, and the md
    and txt mention every one of them."""
    paths = {s: result.result_dir / f"{result.info.slug}--manifest.{s}" for s in INDEX_SUFFIXES}
    missing = [s for s, path in paths.items() if not path.is_file()]
    if missing:
        return ("index files", "fail", f"missing manifest.{', manifest.'.join(missing)}")
    try:
        listed = [p["file"] for p in json.loads(paths["json"].read_text("utf-8"))["parts"]]
    except (ValueError, KeyError, TypeError) as exc:
        return ("index files", "fail", f"manifest.json unreadable ({exc})")
    if listed != names:
        return ("index files", "fail", "manifest.json parts differ from the delivered files")
    for suffix in ("md", "txt"):
        text = paths[suffix].read_text("utf-8")
        absent = [name for name in names if name not in text]
        if absent:
            return ("index files", "fail", f"manifest.{suffix} omits {absent[0]}")
    return ("index files", "pass", f"json, md, txt list all {len(names)} files")


def validate(result: SplitResult, cfg: Config) -> list[tuple[str, str, str]]:
    checks: list[tuple[str, str, str]] = []
    limit = cfg.max_part_mb * MB
    oversized = [p.file for p in result.parts if p.size_bytes > limit and not p.forced_split]
    checks.append(
        (
            "size limit",
            "pass" if not oversized else "fail",
            f"max {max((p.size_bytes for p in result.parts), default=0) / MB:.2f} MB "
            f"of {cfg.max_part_mb} MB",
        )
    )
    if result.branch == "A":
        long_parts = [
            p.file
            for p in result.parts
            if (p.last_page - p.first_page + 1) > cfg.max_part_pages and not p.forced_split
        ]
        pages_max = max(
            (p.last_page - p.first_page + 1 for p in result.parts),
            default=0,
        )
        checks.append(
            (
                "page limit",
                "pass" if not long_parts else "fail",
                f"max {pages_max} of {cfg.max_part_pages} pages",
            )
        )
        covered = sum(p.last_page - p.first_page + 1 for p in result.parts)
        ordered = all(
            result.parts[i].last_page + 1 == result.parts[i + 1].first_page
            for i in range(len(result.parts) - 1)
        )
        checks.append(
            (
                "coverage",
                "pass" if covered == result.info.pages and ordered else "fail",
                f"{covered} of {result.info.pages} pages, "
                f"{'no gaps or overlaps' if ordered else 'gap or overlap detected'}",
            )
        )
        expected_marks = sum(
            1
            for section in result.info.sections
            for part in result.parts
            if part.first_page <= section.page <= part.last_page
        )
        carried = 0
        for part in result.parts:
            path = result.result_dir / part.file
            if not path.is_file():
                continue
            doc = pymupdf.open(path)
            carried += len(doc.get_toc(simple=True))
            doc.close()
        checks.append(
            (
                "outline carried",
                "pass" if carried >= expected_marks else "fail",
                f"{carried} of {expected_marks} bookmarks re-attached to the parts",
            )
        )
    else:
        checks.append(("page limit", "n/a", "Branch B, Markdown output"))
        checks.append(("coverage", "n/a", "Branch B, pages_original is null"))
        checks.append(("outline carried", "n/a", "Branch B, Markdown output"))

    names = [p.file for p in result.parts]
    checks.append(
        (
            "unique names",
            "pass" if len(names) == len(set(names)) else "fail",
            f"{len(names)} files",
        )
    )
    present = [name for name in names if (result.result_dir / name).is_file()]
    checks.append(
        (
            "files in place",
            "pass" if len(present) == len(names) else "fail",
            f"{len(present)} of {len(names)} in {result.result_dir}",
        )
    )
    checks.append(_check_index(result, names))
    checks.append(
        (
            "source intact",
            "pass" if result.info.path.stat().st_size == result.info.size_bytes else "fail",
            f"{result.info.size_bytes} bytes at intake",
        )
    )
    return checks
