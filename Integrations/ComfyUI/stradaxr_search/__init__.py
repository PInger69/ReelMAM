"""Local image and text encoders for the StradaXR MAM catalog."""
import base64
import io
import json
from functools import lru_cache
from pathlib import Path

import folder_paths
import torch
from PIL import Image

REVISION = "3d74acf9a28c67741b2f4f2ea7635f0aaf6f0268"
MODEL_ID = "clip-b32:" + REVISION + ":v1"


@lru_cache(maxsize=1)
def load_encoder():
    from transformers import CLIPImageProcessor, CLIPModel, CLIPTokenizerFast
    folder = Path(folder_paths.models_dir) / "stradaxr-clip-b32" / REVISION
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    model = CLIPModel.from_pretrained(folder, local_files_only=True, weights_only=True)
    return (model.eval().to(device), CLIPImageProcessor.from_pretrained(folder, local_files_only=True),
            CLIPTokenizerFast.from_pretrained(folder, local_files_only=True), device)


def result(features):
    # Transformers 4 returns the projection tensor, 5 returns a pooled output.
    projection = getattr(features, "pooler_output", features)
    vectors = torch.nn.functional.normalize(projection.float(), dim=-1).cpu().numpy()
    if vectors.shape[1] != 512:
        raise ValueError("Unexpected CLIP projection")
    return {"ui": {"model": [MODEL_ID], "vectors": [
        base64.b64encode(row.astype("<f4").tobytes()).decode("ascii") for row in vectors
    ]}}


class StradaPictureEmbedding:
    RETURN_TYPES = ()
    OUTPUT_NODE = True
    FUNCTION = "encode"
    CATEGORY = "StradaXR/Search"

    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {"frames": ("STRING", {"default": "[]", "multiline": True})}}

    @torch.inference_mode()
    def encode(self, frames):
        items = json.loads(frames)
        if not isinstance(items, list) or not 1 <= len(items) <= 8:
            raise ValueError("Expected one to eight proxy frames")
        images = []
        for item in items:
            if not isinstance(item, str) or len(item) > 512_000:
                raise ValueError("Invalid proxy frame")
            with Image.open(io.BytesIO(base64.b64decode(item, validate=True))) as frame:
                if frame.format != "JPEG" or max(frame.size) > 1024:
                    raise ValueError("Expected a small JPEG proxy frame")
                images.append(frame.convert("RGB"))
        model, processor, _, device = load_encoder()
        pixels = processor(images=images, return_tensors="pt").pixel_values.to(device)
        return result(model.get_image_features(pixel_values=pixels))


class StradaTextEmbedding:
    RETURN_TYPES = ()
    OUTPUT_NODE = True
    FUNCTION = "encode"
    CATEGORY = "StradaXR/Search"

    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {"text": ("STRING", {"default": ""})}}

    @torch.inference_mode()
    def encode(self, text):
        if not text.strip() or len(text) > 512:
            raise ValueError("Expected a short visual description")
        model, _, tokenizer, device = load_encoder()
        tokens = tokenizer([text.strip()], truncation=True, max_length=77, return_tensors="pt")
        return result(model.get_text_features(**tokens.to(device)))


NODE_CLASS_MAPPINGS = {cls.__name__: cls for cls in (StradaPictureEmbedding, StradaTextEmbedding)}
