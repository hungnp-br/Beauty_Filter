# FaceLandmarksDots_MediaPipe

Project mới dùng MediaPipe Face Landmarker thay cho Apple Vision `VNFaceLandmarks2D`.

Mục tiêu:
- Giữ format dữ liệu giống project cũ:
  - `FaceLandmarkResult`
  - `LandmarkFeature`
  - `LandmarkFeatureKind`
  - `boundingBox + feature.points`
- Thay engine detect bằng MediaPipe 478 landmarks.
- Môi dùng mesh indices thật:
  - `outerLips`
  - `innerLips`
- Bỏ hoàn toàn logic fake hình chữ nhật/oval cho miệng trong.

## Cách chạy

1. Cài CocoaPods nếu máy chưa có:

```bash
sudo gem install cocoapods
```

2. Vào thư mục project:

```bash
cd FaceLandmarksDots_MediaPipe
```

3. Tải model:

```bash
sh Scripts/download_face_landmarker_model.sh
```

4. Cài pod:

```bash
pod install
```

5. Mở workspace:

```bash
open FaceLandmarksDots_MediaPipe.xcworkspace
```

6. Trong Xcode, kiểm tra file sau đã nằm trong target chưa:

```text
FaceLandmarksDots_MediaPipe/Resources/face_landmarker.task
```

Nếu chưa, kéo file vào project và tick target `FaceLandmarksDots_MediaPipe`.

## File quan trọng

```text
Detection/MediaPipeFaceLandmarkDetector.swift
Detection/MediaPipeFaceMeshGroups.swift
Detection/FaceLandmarkModels.swift
Rendering/LandmarkRenderer.swift
Camera/CameraViewModel.swift
```

## Mapping môi

`MediaPipeFaceMeshGroups.outerLips`:

```swift
[61,185,40,39,37,0,267,269,270,409,291,375,321,405,314,17,84,181,91,146]
```

`MediaPipeFaceMeshGroups.innerLips`:

```swift
[78,191,80,81,82,13,312,311,310,415,308,324,318,402,317,14,87,178,88,95]
```

Renderer tạo mask môi bằng:

```text
outer lip contour - inner mouth contour
```

Không còn logic:

```text
innerBounds + mouth corners
rectangle / oval / fake aperture
```

## Lưu ý orientation

Trong `CameraViewModel.swift` đang dùng:

```swift
let mediaPipeOrientation: UIImage.Orientation = .down
let renderOrientation: CGImagePropertyOrientation = .down
```

Nếu preview bị xoay trên device thật, đổi cả 2 giá trị này cùng lúc. Không dùng mirrored orientation vì MediaPipe không hỗ trợ mirrored input.
