# On-Device Bubble Detection Models

Drop your quantized YOLOv8n / YOLOv11n comic speech-bubble detector model here:

- `bubble_detector.onnx` (recommended — loaded by Android ONNX Runtime with NNAPI/CPU acceleration)
- Optional: load a custom `.onnx` model at runtime from the **Settings → Bubble Detection Model** picker without rebuilding the APK.

## Expected Model Contract
- **Input:** `1 x 3 x 640 x 640` float32 RGB tensor, normalized `[0.0, 1.0]` (letterboxed with gray `114` padding)
- **Output:** YOLOv8/YOLOv11 format `[1, 4 + num_classes, num_anchors]` or transposed `[1, num_anchors, 4 + num_classes]`
- **Classes:**
  - `0`: `speech_bubble`
  - `1`: `narration_box`
  - `2`: `thought_bubble` (optional)

When no `.onnx` file is present, ComicSub automatically uses its deterministic on-device classical-CV contour fallback detector so the app works immediately out of the box.
