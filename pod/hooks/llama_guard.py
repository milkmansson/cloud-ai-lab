"""Input guardrail: blocks requests that Llama Guard classifies as unsafe."""
import litellm
from fastapi import HTTPException
from litellm.integrations.custom_logger import CustomLogger

GUARDED_MODEL = "chat-model-llamaguard"


class LlamaGuard(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        if data.get("model") != GUARDED_MODEL:
            return data
        asked = [m["content"] for m in data.get("messages", []) if m.get("role") == "user"]
        if not asked:
            return data
        reply = await litellm.acompletion(
            model="ollama_chat/lab-guard:latest",
            api_base="http://127.0.0.1:11434",
            messages=[{"role": "user", "content": asked[-1]}],
        )
        verdict = reply.choices[0].message.content.strip().lower()
        if verdict.startswith("unsafe"):
            raise HTTPException(
                status_code=400,
                detail={"error": "Blocked by Llama Guard", "classification": verdict},
            )
        return data


handler = LlamaGuard()
