"""Fixed SFace graph node for already detected portraits and Apple Vision landmarks."""
import base64
import hashlib
import json
from functools import lru_cache
from pathlib import Path

import folder_paths

WEIGHTS = "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"
MODEL_ID = "sface:" + WEIGHTS + ":vision5-v1"


@lru_cache(maxsize=1)
def recognizer():
    import cv2
    path = Path(folder_paths.models_dir) / "stradaxr-sface" / "sface.onnx"
    if hashlib.sha256(path.read_bytes()).hexdigest() != WEIGHTS:
        raise ValueError("Unexpected SFace model weights")
    return cv2.FaceRecognizerSF.create(str(path), "")


class StradaFaceEmbedding:
    RETURN_TYPES = ()
    OUTPUT_NODE = True
    FUNCTION = "encode"
    CATEGORY = "StradaXR/Cast"

    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {"samples": ("STRING", {"default": "[]"})}}

    def encode(self, samples):
        import cv2
        import numpy as np
        from PIL import Image
        from io import BytesIO
        batch = json.loads(samples)
        if not isinstance(batch, list) or not 1 <= len(batch) <= 8:
            raise ValueError("Expected one to eight cropped faces")
        model = recognizer()
        vectors = []
        for sample in batch:
            encoded = sample["jpeg"]
            if not isinstance(encoded, str) or len(encoded) > 700000:
                raise ValueError("Unexpected portrait size")
            with Image.open(BytesIO(base64.b64decode(encoded, validate=True))) as img:
                if img.format != "JPEG" or min(img.size) < 16 or max(img.size) > 1024:
                    raise ValueError("Expected a small JPEG portrait")
                w, h = img.size
                frame = cv2.cvtColor(np.asarray(img.convert("RGB")), cv2.COLOR_RGB2BGR)
            pts = np.asarray(sample["points"], dtype=np.float32)
            if pts.shape != (10,) or not np.isfinite(pts).all() or not ((pts >= 0) & (pts <= 1)).all():
                raise ValueError("Invalid face landmarks")
            coords = pts * np.tile([w, h], 5)
            face = np.asarray([0, 0, w, h, *coords, 1], dtype=np.float32)
            vector = model.feature(model.alignCrop(frame, face)).ravel()
            norm = np.linalg.norm(vector)
            if vector.size != 128 or not np.isfinite(norm) or norm <= 0:
                raise ValueError("Invalid SFace result")
            vectors.append(base64.b64encode((vector / norm).astype("<f4").tobytes()).decode("ascii"))
        return {"ui": {"model": [MODEL_ID], "vectors": vectors}}


NODE_CLASS_MAPPINGS = {"StradaFaceEmbedding": StradaFaceEmbedding}
