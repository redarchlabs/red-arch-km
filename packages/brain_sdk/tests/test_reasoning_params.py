"""The brain's own LLM calls speak each model's dialect (shared_config.model_params).

With gpt-6-luna as the default, every chunk summary, fact extraction and document profile
400'd with "Unsupported parameter: 'max_tokens'": the SDK passed max_tokens and a temperature
straight through, which reasoning models refuse. Ingest still completed, with no summaries and
no facts.
"""

from __future__ import annotations

from types import SimpleNamespace

import pytest
from brain_sdk.extraction.triplet_extractor import TripletExtractor
from brain_sdk.llm.openai_client import OpenAILLMClient
from brain_sdk.llm.protocol import LLMMessage
from brain_sdk.summarization.chunk_summarizer import ChunkSummarizer


class _Completions:
    def __init__(self, reply: str = "ok") -> None:
        self.calls: list[dict] = []
        self.reply = reply

    def create(self, **kwargs):
        self.calls.append(kwargs)
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content=self.reply))])


def _fake(obj, reply: str = "ok") -> _Completions:
    comp = _Completions(reply)
    obj._client = SimpleNamespace(chat=SimpleNamespace(completions=comp))
    return comp


@pytest.mark.parametrize("json_object", [False, True])
def test_the_shared_client_speaks_reasoning(json_object: bool):
    client = OpenAILLMClient("k", model="gpt-6-luna")
    comp = _fake(client)
    client.complete([LLMMessage("user", "hi")], temperature=0.2, max_tokens=100, json_object=json_object)
    sent = comp.calls[0]
    assert "max_tokens" not in sent and "temperature" not in sent
    assert sent["max_completion_tokens"] > 100 and sent["reasoning_effort"] == "low"
    assert ("response_format" in sent) is json_object


def test_the_shared_client_leaves_an_ordinary_model_alone():
    client = OpenAILLMClient("k", model="gpt-4.1-mini")
    comp = _fake(client)
    client.complete([LLMMessage("user", "hi")], temperature=0.2, max_tokens=100)
    assert comp.calls[0]["max_tokens"] == 100 and comp.calls[0]["temperature"] == 0.2


def test_chunk_summaries_speak_reasoning():
    s = ChunkSummarizer("k", model="gpt-6-luna")
    comp = _fake(s)
    s.summarize_chunk("text")
    assert "max_tokens" not in comp.calls[0] and "temperature" not in comp.calls[0]
    assert comp.calls[0]["reasoning_effort"] == "low"


def test_triplet_extraction_speaks_reasoning():
    t = TripletExtractor("k", model="gpt-6-luna")
    comp = _fake(t, reply="[]")
    t.extract("text")
    assert "max_tokens" not in comp.calls[0] and "temperature" not in comp.calls[0]
