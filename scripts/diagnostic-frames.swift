// Private offline marker check for portrait simulator footage. Bounds select the toolbar label only.
import AVFoundation
import AppKit

@main struct MarkerFrames {
  static func main() async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
    let output = URL(fileURLWithPath: CommandLine.arguments[2])
    guard try await asset.loadTracks(withMediaType: .audio).isEmpty,
      let track = try await asset.loadTracks(withMediaType: .video).first
    else { throw CocoaError(.fileReadCorruptFile) }
    let reader = try AVAssetReader(asset: asset)
    let video = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(video)
    reader.startReading()
    var last = [UInt8]()
    var count = 0
    var previous = 0.0
    let context = CIContext()
    while let sample = video.copyNextSampleBuffer(),
      let buffer = CMSampleBufferGetImageBuffer(sample)
    {
      let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds * 1000
      let width = CVPixelBufferGetWidth(buffer)
      let height = CVPixelBufferGetHeight(buffer)
      let x0 = width - 210
      let y0 = 120
      let sx = 190
      let sy = 165
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      guard let address = CVPixelBufferGetBaseAddress(buffer), x0 > 0, height > y0 + sy else {
        continue
      }
      let line = CVPixelBufferGetBytesPerRow(buffer)
      var pixels = [UInt8]()
      for y in y0..<(y0 + sy) {
        for x in x0..<(x0 + sx) {
          pixels.append(
            address.load(fromByteOffset: y * line + x * 4 + 1, as: UInt8.self) < 105 ? 1 : 0)
        }
      }
      let changed = zip(last, pixels).filter { $0 != $1 }.count
      if count == 0 || changed > 60 {
        let image = CIImage(cvPixelBuffer: buffer)
        let box = CGRect(x: x0, y: height - y0 - sy, width: sx, height: sy)
        if let cg = context.createCGImage(image, from: box) {
          try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(
            to: output.appending(path: "\(count).png"))
        }
        print(count, pts, pts - previous, changed)
        last = pixels
      }
      count += 1
      previous = pts
    }
    guard reader.status == .completed else { throw CocoaError(.fileReadCorruptFile) }
  }
}
