#!/bin/bash
set -eu
root=${1:-"$HOME/ComfyUI-Installs/ComfyUI/ComfyUI"}
python=${2:-"$root/.venv/bin/python"}
test -f "$root/main.py" && test -x "$python" || { echo "Pass the ComfyUI root and instance Python path" >&2; exit 1; }
dest="$root/models/stradaxr-sface"
node="$root/custom_nodes/stradaxr_face"
mkdir -p "$dest" "$node"
sha=0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79
if ! echo "$sha  $dest/sface.onnx" | shasum -a 256 -c - >/dev/null 2>&1; then
  tmp=$(mktemp "$dest/download.XXXXXX")
  trap 'rm -f "$tmp"' EXIT
  curl -fLsS --retry 3 https://media.githubusercontent.com/media/opencv/opencv_zoo/48b10fa505aeb51fbd127fc60a5c660040e823b7/models/face_recognition_sface/face_recognition_sface_2021dec.onnx -o "$tmp"
  echo "$sha  $tmp" | shasum -a 256 -c -
  mv "$tmp" "$dest/sface.onnx"
fi
curl -fLsS --retry 2 https://raw.githubusercontent.com/opencv/opencv_zoo/48b10fa505aeb51fbd127fc60a5c660040e823b7/models/face_recognition_sface/LICENSE -o "$dest/LICENSE"
if ! "$python" -c 'import cv2; assert hasattr(cv2, "FaceRecognizerSF")' 2>/dev/null; then
  "$python" -m pip install --only-binary=:all: opencv-python-headless==4.13.0.92
fi
install -m 644 "$(dirname "$0")/stradaxr_face/__init__.py" "$node/__init__.py"
echo "SFace installed. Start or restart this ComfyUI instance."
