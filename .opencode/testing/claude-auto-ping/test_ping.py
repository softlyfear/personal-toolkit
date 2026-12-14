"""Exercise the local Claude wrapper without a login or any network requests."""

import importlib.util
import subprocess
from pathlib import Path

import pytest

SPEC = importlib.util.spec_from_file_location(
    "claude_auto_ping",
    Path(__file__).resolve().parents[3] / "cli/claude-auto-ping/main.py",
)
ping = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ping)


@pytest.mark.parametrize(
    ("code", "text"), [(0, " "), (1, "private-error"), (0, "private-reply")]
)
def test_reply_and_diagnostics_are_private(tmp_path, monkeypatch, caplog, code, text):
    caplog.set_level("INFO")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "unexpected")
    monkeypatch.setenv("ANTHROPIC_AUTH_TOKEN", "unexpected")
    calls = []

    def run(args, **kwargs):
        calls.append(Path(kwargs["cwd"]))
        assert not {"ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"} & kwargs["env"].keys()
        return subprocess.CompletedProcess(args, code, text, "private-diagnostic")

    monkeypatch.setattr(ping.subprocess, "run", run)
    assert ping.ping("claude", "test-model", tmp_path / "missing") == bool(
        not code and text.strip()
    )
    assert not calls[0].exists()
    assert "private-" not in caplog.text


@pytest.mark.parametrize("data", [b"\xff", b"first\nsecond", b"value\x00"])
def test_bad_token_fails_before_launch(tmp_path, data):
    path = tmp_path / "fixture"
    path.write_bytes(data)
    path.chmod(0o600)
    with pytest.raises(ping.AuthError):
        ping.claude_env(path)
