"""Discover input documents, reserve output names and stage file replacements."""

from __future__ import annotations

import contextlib
import re
import tempfile
import unicodedata
from pathlib import Path

from pdfprep.ui import PdfPrepError

ARTIFACT_MARKERS = ("--part_", "--manifest.", "--document", "--translated")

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
