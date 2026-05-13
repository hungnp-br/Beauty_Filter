# Integration notes

## Cắm vào engine cũ

Bố chỉ cần thay detector cũ bằng `MediaPipeFaceLandmarkDetector`, còn format output vẫn giữ tương tự project cũ.

Code cũ thường nhận:

```swift
let faces: [FaceLandmarkResult]
```

Bản mới vẫn trả:

```swift
let faces = detector.detect(sampleBuffer: sampleBuffer,
                            orientation: mediaPipeOrientation,
                            timestampMilliseconds: timestamp)
```

Mỗi face có:

```swift
face.boundingBox
face.features
```

Mỗi feature có:

```swift
feature.kind
feature.points
```

Điểm khác duy nhất: engine mới có thêm:

```swift
face.fullMeshPoints
```

Đây là toàn bộ 478 điểm trong normalized image space. Nếu không cần thì bỏ qua.

## Dùng mask môi cho lipstick/beauty

Trong `LandmarkRenderer.swift`, function quan trọng là:

```swift
drawLipMask(outer:inner:in:)
```

Logic:

```text
outerLips path append innerLips path + evenOddFillRule
```

Có thể tách đoạn này sang engine beauty của bố để tạo mask môi thật hơn.

## Vì sao bản này tốt hơn VNFaceLandmarks2D

Vision chỉ có 65/76 điểm nên inner lips ít điểm, dễ thành polygon thô. MediaPipe model bundle output 478 landmarks, vùng môi có đủ điểm inner/outer rõ hơn nên bám miệng tốt hơn.
