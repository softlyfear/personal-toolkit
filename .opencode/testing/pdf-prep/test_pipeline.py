"""Split, compress and OCR behaviour that real documents broke once."""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

import pymupdf
import pytest
from pdfprep import cli, compress, config, ocr, pdfdoc, providers, split, translate
from pdfprep.extract import Block
from pdfprep.ui import PdfPrepError

from conftest import body_text


def illustrated(page: pymupdf.Page, number: int) -> None:
    if number % 3 == 0:
        page.insert_text((72, 100), f"Section {number // 3 + 1} Procedures", fontsize=18)
    body_text(page)
    # an image keeps the document off the text-only path, which never compresses
    pixmap = pymupdf.Pixmap(pymupdf.csRGB, pymupdf.IRect(0, 0, 64, 64), False)
    pixmap.set_rect(pixmap.irect, (40 * (number % 5), 120, 200))
    page.insert_image(pymupdf.Rect(72, 500, 272, 700), pixmap=pixmap)


def test_split_survives_a_rejected_compression(make_pdf, monkeypatch) -> None:
    def rejected(*_args, **_kwargs):
        raise PdfPrepError("compression rejected by acceptance checks: pixel_identity")

    source = make_pdf("manual", 9, illustrated)
    monkeypatch.setattr(compress, "compress_file", rejected)
    cfg = config.load()

    result = split.split_source(source, cfg, pdfdoc.inspect(source))

    assert [(p.first_page, p.last_page) for p in result.parts] == [(0, 8)]
    assert any("compression was rejected" in note for note in result.notes)
    assert all(status == "pass" for _, status, _ in split.validate(result, cfg))


def test_lossless_compression_is_pixel_identical(make_pdf, tmp_path) -> None:
    source = make_pdf("plain", 4, illustrated)
    cfg = config.load()

    result = compress.compress_file(
        source,
        tmp_path / "out.pdf",
        target_dpi=cfg.target_dpi,
        jpeg_quality=cfg.jpeg_quality,
        verify_dpi=cfg.verify_dpi,
        verify_sample=cfg.verify_sample_pages,
        work_dir=tmp_path / "work",
    )

    assert not result.acceptance.failed
    assert not list((tmp_path / "work").iterdir())


def test_a_loaded_gpu_reader_is_reused_for_the_next_document(monkeypatch) -> None:
    # the loaded reader's own memory reads as "not free", which sent every document after
    # the first to the CPU
    languages = ("en", "ru")
    monkeypatch.setitem(ocr._READERS, (languages, True), object())
    monkeypatch.setattr(ocr, "gpu_status", lambda: (False, "0.2 of 7.5 GB free"))

    assert ocr._use_gpu("auto", languages)
    assert not ocr._use_gpu("cpu", languages)


@pytest.mark.parametrize("device", ["auto", "gpu"])
def test_no_gpu_and_no_loaded_reader_means_cpu(monkeypatch, device) -> None:
    monkeypatch.setattr(ocr, "_READERS", {})
    monkeypatch.setattr(ocr, "gpu_status", lambda: (False, "no GPU visible to torch"))

    assert not ocr._use_gpu(device, ("en",))


def test_a_later_run_of_another_manual_does_not_inherit_the_slug(tmp_path) -> None:
    first = tmp_path / "a" / "manual.pdf"
    second = tmp_path / "b" / "manual.pdf"
    first.parent.mkdir()
    second.parent.mkdir()
    first.write_bytes(b"%PDF")
    second.write_bytes(b"%PDF")
    result = tmp_path / "result"
    result.mkdir()

    first_slugs = pdfdoc.unique_slugs([first], tmp_path, result)
    assert first_slugs[first] == "manual"
    (result / "manual--part_001_intro.pdf").write_bytes(b"old")

    second_slugs = pdfdoc.unique_slugs([second], tmp_path, result)
    assert second_slugs[second] != "manual"
    assert (result / "manual--part_001_intro.pdf").is_file()


def test_ocr_split_keeps_the_original_slug_owner(make_pdf) -> None:
    source = make_pdf("manual", 2, illustrated)
    cfg = config.load()
    cfg.work_dir.mkdir(parents=True)
    staged = cfg.work_dir / "manual--ocr.pdf"
    shutil.copyfile(source, staged)
    info = pdfdoc.inspect(source)

    split.split_source(staged, cfg, info)

    staged.unlink()
    assert pdfdoc.slug_owner(cfg.result_dir, info.slug) == pdfdoc.source_key(source)
    assert pdfdoc.unique_slugs([source], cfg.task_dir, cfg.result_dir)[source] == info.slug


def test_split_rollback_restores_only_previous_artifacts(tmp_path, monkeypatch) -> None:
    result_dir = tmp_path / "result"
    result_dir.mkdir()
    old = result_dir / "manual--part_001_previous.pdf"
    partial = result_dir / "manual--part_001_partial.pdf"
    unrelated = result_dir / "manual--translated.pdf"
    old.write_bytes(b"old")
    unrelated.write_bytes(b"unrelated")
    create_stash = tempfile.mkdtemp
    stash_locations = []

    def on_result_filesystem(*args, **kwargs):
        stash_locations.append(kwargs.get("dir"))
        return create_stash(*args, **kwargs)

    monkeypatch.setattr(split.tempfile, "mkdtemp", on_result_filesystem)
    with (
        pytest.raises(PdfPrepError, match="write failed"),
        split._held_previous_run(result_dir, "manual", tmp_path / "manual.pdf"),
    ):
        partial.write_bytes(b"partial")
        raise PdfPrepError("write failed")

    assert {path.name: path.read_bytes() for path in result_dir.iterdir()} == {
        old.name: b"old",
        unrelated.name: b"unrelated",
    }
    assert stash_locations == [result_dir]


def test_failed_split_validation_keeps_the_last_valid_run(make_pdf, monkeypatch) -> None:
    source = make_pdf("manual", 2, illustrated)
    cfg = config.load()
    info = pdfdoc.inspect(source)
    split.split_source(source, cfg, info)
    previous = {path.name: path.read_bytes() for path in cfg.result_dir.iterdir()}
    monkeypatch.setattr(split, "validate", lambda *_: [("coverage", "fail", "missing part")])

    with pytest.raises(PdfPrepError, match="coverage: missing part"):
        split.split_source(source, cfg, info)

    assert {path.name: path.read_bytes() for path in cfg.result_dir.iterdir()} == previous


def test_discover_finds_an_uppercase_pdf_suffix(tmp_path) -> None:
    source = tmp_path / "Scan.PDF"
    source.write_bytes(b"%PDF")
    assert pdfdoc.discover(tmp_path) == [source]


def test_page_range_rejects_zero_and_a_reversed_span() -> None:
    assert list(translate._page_range("2-4", 10)) == [1, 2, 3]
    # A bare N is the start of an open range, not a single page.
    assert list(translate._page_range("8", 10)) == [7, 8, 9]
    with pytest.raises(translate.PdfPrepError, match="ends before"):
        translate._page_range("5-3", 10)
    with pytest.raises(translate.PdfPrepError, match="starting at 1"):
        translate._page_range("0-2", 10)


def test_url_gate_rejects_a_url_that_only_contains_the_source_url(tmp_path) -> None:
    blocks = tmp_path / "blocks.json"
    blocks.write_text(
        '[{"source": "see https://example.com/a", "translated": "see https://example.com/a/extra"}]',
        encoding="utf-8",
    )
    status, _detail = translate.verify_urls(blocks)
    assert status == "fail"


def test_url_gate_fails_closed_on_malformed_block_data(tmp_path) -> None:
    blocks = tmp_path / "blocks.json"
    for payload in ("null", "{}", "[null]", '[{"source": 3}]'):
        blocks.write_text(payload, encoding="utf-8")
        assert translate.verify_urls(blocks)[0] == "fail"


def test_checkpoint_ignores_a_different_language_and_changed_source(tmp_path) -> None:
    block = Block(
        id="p1_b1",
        page=0,
        bbox=(0, 0, 10, 10),
        kind="paragraph",
        text="belt tension",
        size=11,
        level=0,
    )
    path = translate._checkpoint_path(tmp_path, "manual", "russian")
    translate._write_checkpoint(path, "russian", [block], {"p1_b1": "натяжение"})
    assert translate._load_checkpoint(path, [block], "russian")["p1_b1"] == "натяжение"
    assert translate._load_checkpoint(path, [block], "german") == {}
    changed = Block(
        id="p1_b1",
        page=0,
        bbox=(0, 0, 10, 10),
        kind="paragraph",
        text="roller alignment",
        size=11,
        level=0,
    )
    assert translate._load_checkpoint(path, [changed], "russian") == {}
    german = translate._checkpoint_path(tmp_path, "manual", "german")
    assert not german.exists()


def test_list_and_doctor_do_not_overwrite_existing_files(make_pdf) -> None:
    make_pdf("manual", 1, illustrated)
    cfg = replace(config.load(), ocr_enabled=False)
    probe = cfg.task_dir / ".pdfprep-write-test"
    probe.write_bytes(b"existing")
    cli.cmd_doctor(SimpleNamespace(llm=False), cfg)
    assert probe.read_bytes() == b"existing"
    assert cli.cmd_list(SimpleNamespace(scope=None), cfg) == 0
    assert not list(cfg.result_dir.iterdir())


@pytest.mark.parametrize("args", [["split"], ["translate", "--lang", "german"], ["list"]])
def test_unreadable_input_cannot_be_reported_as_success(isolated_home, args):
    (isolated_home / "task" / "broken.pdf").write_bytes(b"not a document")
    assert cli.main(args) == 1


def test_scoped_rerun_reuses_the_slug_from_a_batch(tmp_path) -> None:
    first, second = (tmp_path / folder / "manual.pdf" for folder in ("a", "b"))
    result = tmp_path / "out"
    batch = pdfdoc.unique_slugs([first, second], tmp_path, result)
    assert pdfdoc.unique_slugs([second], tmp_path, result)[second] == batch[second]


def test_split_rolls_back_three_digit_markdown_parts_without_touching_notes(tmp_path) -> None:
    original = tmp_path / "manual--100_previous.md"
    original.write_bytes(b"old")
    notes = tmp_path / "manual--part_notes.pdf"
    notes.write_bytes(b"notes")
    with (
        pytest.raises(OSError, match="interrupted"),
        split._held_previous_run(tmp_path, "manual", tmp_path / "manual.pdf"),
    ):
        assert notes.read_bytes() == b"notes"
        original.write_bytes(b"new")
        raise OSError("interrupted")
    assert original.read_bytes() == b"old"


def test_compress_does_not_reingest_a_nested_result_directory(make_pdf) -> None:
    source = make_pdf("original", 1, illustrated)
    result = source.parent / "results"
    cfg = config.load(result_dir=str(result))
    for _ in range(2):
        assert cli.cmd_compress(SimpleNamespace(scope=None), cfg) == 0
    assert list(result.rglob("*.pdf")) == [result / source.name]


def test_failed_compression_copy_preserves_previous_result(make_pdf, monkeypatch) -> None:
    source = make_pdf("manual", 2, illustrated)
    cfg = config.load()
    dst = cfg.result_dir / source.name
    dst.write_bytes(b"previous")

    def interrupted(_src, dest):
        dest.write_bytes(b"partial")
        raise OSError("out of space")

    monkeypatch.setattr(shutil, "copyfile", interrupted)
    assert cli.cmd_compress(SimpleNamespace(scope=None), cfg) == 1
    assert dst.read_bytes() == b"previous"
    assert list(cfg.result_dir.iterdir()) == [dst]


@pytest.mark.parametrize("value", [0, -1, float("nan"), float("inf")])
def test_invalid_split_limits_fail_at_intake(value) -> None:
    with pytest.raises(PdfPrepError, match="max_part_mb"):
        config.load(max_part_mb=value)


@pytest.mark.parametrize("value", [None, "bad\0text", "\ud800"])
def test_translation_rejects_bad_values_and_keeps_last_result(make_pdf, value) -> None:
    source = make_pdf("manual", 1, illustrated)
    cfg = config.load()
    dst = cfg.result_dir / "manual--translated.md"
    dst.write_bytes(b"previous")
    calls = []

    def invalid(_system, payload, _schema):
        calls.append(payload)
        return json.dumps(dict.fromkeys(json.loads(payload), value))

    with pytest.raises(PdfPrepError, match="unresolved"):
        translate.translate_source(
            source,
            cfg,
            pdfdoc.inspect(source),
            provider=SimpleNamespace(complete=invalid),
            target_lang="german",
            output_format="markdown",
        )
    assert len(calls) == translate.MAX_ATTEMPTS
    assert dst.read_bytes() == b"previous"


def test_translation_does_not_silently_choose_the_last_duplicate_id() -> None:
    with pytest.raises(ValueError, match="duplicate"):
        translate._parse_reply('{"p1_b1": "one", "p1_b1": "two"}')


def test_resume_checks_exact_language_and_glossary_even_when_slugs_collide(make_pdf) -> None:
    source = make_pdf("manual", 1, illustrated)
    cfg = config.load()
    info = pdfdoc.inspect(source)
    calls = []

    def echo(system, payload, _schema):
        calls.append(system)
        return payload

    for language, glossary in [("中文", ""), ("日本語", ""), ("日本語", "A"), ("日本語", "A")]:
        translate.translate_source(
            source,
            cfg,
            info,
            provider=SimpleNamespace(complete=echo),
            target_lang=language,
            output_format="markdown",
            glossary=glossary,
        )
    assert len(calls) == 3


def test_translation_rename_failure_restores_matching_metadata(make_pdf, monkeypatch):
    source = make_pdf("manual", 1, illustrated)
    cfg = config.load()
    previous = cfg.result_dir / "manual--translated.md"
    metadata = cfg.result_dir / "manual--blocks.json"
    previous.write_bytes(b"old translation")
    metadata.write_bytes(b"old metadata")
    rename = Path.replace

    def fail_publish(path, target):
        if target == previous:
            raise OSError("locked")
        return rename(path, target)

    monkeypatch.setattr(Path, "replace", fail_publish)
    with pytest.raises(OSError, match="locked"):
        translate.translate_source(
            source,
            cfg,
            pdfdoc.inspect(source),
            provider=SimpleNamespace(complete=lambda _system, payload, _schema: payload),
            target_lang="german",
            output_format="markdown",
        )
    assert previous.read_bytes() == b"old translation"
    assert metadata.read_bytes() == b"old metadata"


@pytest.mark.parametrize("name", [config.ANTHROPIC_API, config.OPENAI_COMPATIBLE])
def test_api_failure_is_scoped_and_closes_the_client(name, monkeypatch):
    import anthropic
    import openai

    monkeypatch.setenv("TEST_PROVIDER_KEY", "fixture")
    provider = providers.build(
        config.LlmConfig(provider=name, model="fixture", api_key_env="TEST_PROVIDER_KEY")
    )
    client = provider._client()
    monkeypatch.setattr(provider, "_client", lambda: client)

    def reject(**_kwargs):
        error = anthropic.AnthropicError if name == config.ANTHROPIC_API else openai.OpenAIError
        raise error("private-diagnostic")

    endpoint = client.messages if name == config.ANTHROPIC_API else client.chat.completions
    monkeypatch.setattr(endpoint, "create", reject)
    with pytest.raises(PdfPrepError, match="request failed") as caught:
        provider.check()
    assert "private-diagnostic" not in str(caught.value)
    assert client.is_closed()


def test_claude_cli_keeps_source_text_off_argv_and_rejects_empty_reply(monkeypatch):
    provider = providers.build(config.LlmConfig())
    monkeypatch.setattr(provider, "_binary", lambda: "claude")
    calls = []

    def run(command, **kwargs):
        assert kwargs["input"] not in command
        prompt = Path(kwargs["cwd"], command[command.index("--system-prompt-file") + 1])
        assert "ready" in prompt.read_text(encoding="utf-8")
        assert prompt.read_text(encoding="utf-8") not in command
        calls.append(Path(kwargs["cwd"]))
        return subprocess.CompletedProcess(command, 0, " ", "")

    monkeypatch.setattr(subprocess, "run", run)
    with pytest.raises(PdfPrepError, match="empty reply"):
        provider.check()
    assert not calls[0].exists()
