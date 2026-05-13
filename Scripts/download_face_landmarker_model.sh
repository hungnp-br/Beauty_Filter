#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEST_DIR="$ROOT_DIR/FaceLandmarksDots_MediaPipe/Resources"
DEST_FILE="$DEST_DIR/face_landmarker.task"
MODEL_URL="https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/latest/face_landmarker.task"

mkdir -p "$DEST_DIR"
echo "Downloading MediaPipe Face Landmarker model..."
curl -L --fail "$MODEL_URL" -o "$DEST_FILE"
echo "Saved: $DEST_FILE"
echo "Now open Xcode and ensure face_landmarker.task is included in target Copy Bundle Resources."
