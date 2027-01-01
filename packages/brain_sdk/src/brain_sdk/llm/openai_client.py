"""OpenAI implementation of the provider-agnostic LLM client (the default)."""

from __future__ import annotations

from typing import cast

from openai import OpenAI
from openai.types.chat import ChatCompletionMessageParam
from shared_config.model_params import completion_kwargs

from brain_sdk.llm.protocol import LLMMessage, as_provider_messages


class OpenAILLMClient:
    """LLMClient backed by the OpenAI Chat Completions API."""

    def __init__(self, api_key: str, model: str = "gpt-6-luna", *, base_url: str | None = None) -> None:
        self._client = OpenAI(api_key=api_key, base_url=base_url)
        self._model = model

    @property
    def model(self) -> str:
        return self._model

    def complete(
        self,
        messages: list[LLMMessage],
        *,
        temperature: float = 0.2,
        max_tokens: int = 1024,
        json_object: bool = False,
    ) -> str:
        payload = cast("list[ChatCompletionMessageParam]", as_provider_messages(messages))
        # Each model's dialect: reasoning models (gpt-5/5.6/6, o-series) refuse max_tokens and a
        # temperature, and want an effort (shared_config.model_params).
        params = completion_kwargs(self._model, max_tokens=max_tokens, temperature=temperature)
        if json_object:
            response = self._client.chat.completions.create(
                model=self._model,
                messages=payload,
                response_format={"type": "json_object"},
                **params,
            )
        else:
            response = self._client.chat.completions.create(
                model=self._model,
                messages=payload,
                **params,
            )
        return response.choices[0].message.content or ""
