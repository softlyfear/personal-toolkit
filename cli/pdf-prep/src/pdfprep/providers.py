"""LLM providers.

The rule, in one place: every model call in this project goes through `Provider.complete`.
Claude is the default and needs no API key — it drives the `claude` CLI on the user's
subscription. Any other backend is opt-in through config/flags and reads its key from an
environment variable only, never from a file or a command line.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

from pdfprep.config import ANTHROPIC_API, CLAUDE_CLI, OPENAI_COMPATIBLE, LlmConfig
from pdfprep.ui import PdfPrepError

# Resolved to the family's newest model, the way the `claude` CLI treats these aliases
CLAUDE_FAMILIES = ("opus", "sonnet", "haiku")


@dataclass
class Provider:
    name: str
    model: str

    # Only the Anthropic API enforces `schema`; other providers rely on the prompt and the parser
    def complete(self, system: str, user: str, schema: dict | None = None) -> str:
        raise NotImplementedError

    def check(self) -> str:
        reply = self.complete("Answer with the single word: ready", "ready?")
        if not reply.strip():
            raise PdfPrepError(f"{self.name} returned an empty reply")
        return f"{self.name} · model {self.model} · reply received"


class ClaudeCliProvider(Provider):
    def __init__(self, cfg: LlmConfig) -> None:
        super().__init__(CLAUDE_CLI, cfg.model)
        self.timeout_s = cfg.timeout_s

    def _binary(self) -> str:
        binary = shutil.which("claude")
        if not binary:
            raise PdfPrepError(
                "The `claude` CLI is not on PATH. Install it with "
                "`curl -fsSL https://claude.ai/install.sh | bash`, run `claude` once to log in, "
                "or switch provider with --provider anthropic-api"
            )
        return binary

    def complete(self, system: str, user: str, schema: dict | None = None) -> str:
        command = [
            self._binary(),
            "-p",
            "--model",
            self.model,
            # Replace Claude Code's agent prompt, tools, MCP, skills and user settings: ~30k
            # tokens of subscription limit per call otherwise, and the user's `language`
            # setting would compete with the target language
            "--system-prompt-file",
            "system.txt",
            "--tools",
            "",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--setting-sources",
            "project",
            # Translation runs hundreds of one-shot calls; persisted sessions would pile up
            "--no-session-persistence",
        ]
        try:
            with tempfile.TemporaryDirectory(prefix="pdfprep-") as cwd:
                # The prompt can include the user's private glossary.
                Path(cwd, "system.txt").write_text(system, encoding="utf-8")
                done = subprocess.run(
                    command,
                    input=user,
                    cwd=cwd,
                    capture_output=True,
                    text=True,
                    timeout=self.timeout_s,
                    check=False,
                )
        except subprocess.TimeoutExpired as exc:
            raise PdfPrepError(f"claude CLI timed out after {self.timeout_s}s") from exc
        if done.returncode != 0:
            raise PdfPrepError(f"claude CLI exited {done.returncode}")
        return done.stdout.strip()


class AnthropicApiProvider(Provider):
    def __init__(self, cfg: LlmConfig) -> None:
        super().__init__(ANTHROPIC_API, cfg.model)
        self.cfg = cfg

    def _client(self):
        try:
            from anthropic import Anthropic
        except ImportError as exc:
            raise PdfPrepError("The `anthropic` package is not installed — run `uv sync`") from exc
        key = os.environ.get(self.cfg.api_key_env or "ANTHROPIC_API_KEY", "")
        if not key:
            raise PdfPrepError(
                f"Environment variable {self.cfg.api_key_env or 'ANTHROPIC_API_KEY'} is empty"
            )
        kwargs = {"api_key": key, "timeout": float(self.cfg.timeout_s)}
        if self.cfg.base_url:
            kwargs["base_url"] = self.cfg.base_url
        return Anthropic(**kwargs)

    def _resolve_model(self, client) -> str:
        if self.model in CLAUDE_FAMILIES:
            prefix = f"claude-{self.model}-"
            family = [m for m in client.models.list() if m.id.startswith(prefix)]
            if not family:
                raise PdfPrepError(f"No {self.model} model is available to this API key")
            self.model = max(family, key=lambda m: m.created_at).id
        return self.model

    def complete(self, system: str, user: str, schema: dict | None = None) -> str:
        extra = (
            {"output_config": {"format": {"type": "json_schema", "schema": schema}}}
            if schema
            else {}
        )
        with self._client() as client:
            from anthropic import AnthropicError

            try:
                message = client.messages.create(
                    model=self._resolve_model(client),
                    max_tokens=self.cfg.max_tokens,
                    system=system,
                    messages=[{"role": "user", "content": user}],
                    **extra,
                )
            except AnthropicError as exc:
                raise PdfPrepError(f"Anthropic request failed: {type(exc).__name__}") from exc
        return "".join(block.text for block in message.content if block.type == "text").strip()


class OpenAiCompatibleProvider(Provider):
    def __init__(self, cfg: LlmConfig) -> None:
        super().__init__(OPENAI_COMPATIBLE, cfg.model)
        self.cfg = cfg

    def _client(self):
        try:
            from openai import OpenAI
        except ImportError as exc:
            raise PdfPrepError("The `openai` package is not installed — run `uv sync`") from exc
        key = os.environ.get(self.cfg.api_key_env or "OPENAI_API_KEY", "")
        if not key:
            raise PdfPrepError(
                f"Environment variable {self.cfg.api_key_env or 'OPENAI_API_KEY'} is empty"
            )
        kwargs = {"api_key": key, "timeout": float(self.cfg.timeout_s)}
        if self.cfg.base_url:
            kwargs["base_url"] = self.cfg.base_url
        return OpenAI(**kwargs)

    def complete(self, system: str, user: str, schema: dict | None = None) -> str:
        with self._client() as client:
            from openai import OpenAIError

            try:
                response = client.chat.completions.create(
                    model=self.model,
                    max_tokens=self.cfg.max_tokens,
                    messages=[
                        {"role": "system", "content": system},
                        {"role": "user", "content": user},
                    ],
                )
            except OpenAIError as exc:
                raise PdfPrepError(f"OpenAI request failed: {type(exc).__name__}") from exc
        if not response.choices:
            raise PdfPrepError("OpenAI returned no choices")
        return (response.choices[0].message.content or "").strip()


def build(cfg: LlmConfig) -> Provider:
    if cfg.provider == CLAUDE_CLI:
        return ClaudeCliProvider(cfg)
    if cfg.provider == ANTHROPIC_API:
        return AnthropicApiProvider(cfg)
    if cfg.provider == OPENAI_COMPATIBLE:
        return OpenAiCompatibleProvider(cfg)
    raise PdfPrepError(f"Unknown provider {cfg.provider!r}")
