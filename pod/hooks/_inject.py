"""Shared base for the lab hooks: add a hidden system prompt to one model."""
from litellm.integrations.custom_logger import CustomLogger


class SystemPrompt(CustomLogger):
    def __init__(self, model_name, instruction):
        super().__init__()
        self.model_name = model_name
        self.instruction = instruction

    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        if data.get("model") == self.model_name:
            data.setdefault("messages", []).insert(
                0, {"role": "system", "content": self.instruction}
            )
        return data
