#!/bin/zsh
# Resources/AppIcon.svg から Resources/AppIcon.icns を作る。絵を変えたときだけ実行する。
set -euo pipefail

cd "$(dirname "$0")"
WORK="$(mktemp -d)"
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"

cat > "$WORK/render.swift" <<'SWIFT'
import AppKit

// SVG を、透明な背景を保ったまま指定の大きさの PNG にする。
let arguments = CommandLine.arguments
guard arguments.count == 3, let image = NSImage(contentsOfFile: arguments[1]) else {
    FileHandle.standardError.write(Data("SVG を読み込めません\n".utf8))
    exit(1)
}
let sizes: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for size in sizes {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size.pixels, pixelsHigh: size.pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        FileHandle.standardError.write(Data("画像を作れません: \(size.name)\n".utf8))
        exit(1)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    image.draw(in: NSRect(x: 0, y: 0, width: size.pixels, height: size.pixels))
    NSGraphicsContext.restoreGraphicsState()
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write(Data("PNG にできません: \(size.name)\n".utf8))
        exit(1)
    }
    try png.write(to: URL(fileURLWithPath: arguments[2]).appendingPathComponent("\(size.name).png"))
}
SWIFT

swift "$WORK/render.swift" Resources/AppIcon.svg "$ICONSET"
iconutil --convert icns --output Resources/AppIcon.icns "$ICONSET"
find "$WORK" -delete
echo "作成しました: $PWD/Resources/AppIcon.icns"
