import CoreGraphics
import Foundation
import Vision

/// Redacts well-known secrets from screenshots: OCRs the image, runs the same
/// GitLeaks-derived detection as the accessibility tree, and paints a black
/// box over each detected secret before the image reaches an agent.
///
/// Large screenshots (for example a 6K display, where a window capture is
/// several thousand pixels wide and ~26 px glyphs are tiny relative to the
/// whole image) are not sent to Vision in one piece: Vision's accurate model
/// degrades badly past ~2K pixels and returns garbled text, which both loses
/// secrets and makes character geometry meaningless. Instead, a cheap edge
/// density map finds the text-bearing regions, and Vision runs on those
/// regions cropped at native resolution, where glyphs are large enough to
/// read opaque random tokens reliably.
///
/// Detection is exact: the same GitLeaks rules + entropy/format validators as
/// the tree scanner, with only OCR-specific text folds/normalizations that
/// are 1:1 (or mapped back through an index map) so redaction boxes still
/// cover only the secret span, not the whole line.
enum ScreenshotRedactor {
    struct Outcome {
        /// One detected secret; a wrapped token is covered by several boxes.
        struct Mark {
            let label: String
            let boxes: [CGRect]
        }

        /// The redacted copy, or the original when nothing was detected.
        let image: CGImage
        /// Detected secrets in reading order.
        let marks: [Mark]

        var labels: [String] { marks.map(\.label) }
        var boxes: [CGRect] { marks.flatMap(\.boxes) }
        var hasSecrets: Bool { !marks.isEmpty }

        /// Agent-visible summary line, mirroring SecretScanner's tree summary.
        var note: String? {
            guard hasSecrets else { return nil }
            var counts: [String: Int] = [:]
            var order: [String] = []
            for label in labels {
                if counts[label] == nil { order.append(label) }
                counts[label, default: 0] += 1
            }
            let summary = order.map { label in
                counts[label]! > 1 ? "\(label) x\(counts[label]!)" : label
            }.joined(separator: ", ")
            return "[secret scan: redacted \(marks.count) in the screenshot — \(summary)]"
        }
    }

    /// Images up to this side go straight to Vision; larger ones are localized
    /// first so the accurate pass sees native-resolution glyphs.
    private static let directSide: CGFloat = 1900
    /// Side used for the edge-density analysis map.
    private static let analysisSide: CGFloat = 1496
    /// Largest region in native pixels handed to a single Vision call.
    private static let maxROISide: CGFloat = 3000

    private struct Line {
        let candidate: VNRecognizedText
        let text: String
        /// Observation box in global top-left pixels.
        let box: CGRect
        /// Normalized bottom-left ROI the observation was recognized in.
        let roi: CGRect
    }

    // MARK: - Redaction

    static func redact(in image: CGImage) -> Outcome {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let lines = recognizeLines(in: image)
        guard !lines.isEmpty else {
            return Outcome(image: image, marks: [])
        }

        // Vision can split a wrapped token across visual lines (table cells,
        // paragraphs). Group tightly stacked, horizontally aligned lines into
        // reading streams so a wrapped secret is still scanned as one token.
        let sorted = lines.sorted { a, b in
            let h = max(a.box.height, b.box.height)
            if abs(a.box.minY - b.box.minY) > h * 0.5 { return a.box.minY < b.box.minY }
            return a.box.minX < b.box.minX
        }
        let heights = lines.map(\.box.height).sorted()
        let medianHeight = heights.isEmpty ? 30 : heights[heights.count / 2]

        struct Stream {
            var lines: [Line] = []
        }
        var streams: [Stream] = []
        for line in sorted {
            var bestIndex: Int?
            var bestDy = CGFloat.infinity
            for (index, stream) in streams.enumerated() {
                guard let last = stream.lines.last else { continue }
                let base = max(last.box.height, line.box.height, medianHeight * 0.75)
                let dy = line.box.minY - last.box.minY
                guard dy > 0.5 * base && dy < 1.35 * base else { continue }
                let overlap = max(
                    0, min(last.box.maxX, line.box.maxX) - max(last.box.minX, line.box.minX))
                let minWidth = min(last.box.width, line.box.width)
                let overlaps = minWidth > 0 && overlap >= 0.5 * minWidth
                let aligned = abs(last.box.minX - line.box.minX) <= 0.8 * base
                guard overlaps || aligned else { continue }
                if dy < bestDy {
                    bestDy = dy
                    bestIndex = index
                }
            }
            if let bestIndex {
                streams[bestIndex].lines.append(line)
            } else {
                streams.append(Stream(lines: [line]))
            }
        }

        struct MarkWithOrder {
            let label: String
            let boxes: [CGRect]
            let orderY: CGFloat
            let orderX: CGFloat
        }
        var found: [MarkWithOrder] = []
        let tokenBreakEndings: Set<Character> = ["-", "_", "/", "+", "="]

        for stream in streams {
            var combined = ""
            var segmentRanges: [NSRange] = []
            var segmentLines: [Line] = []
            for (index, line) in stream.lines.enumerated() {
                if index > 0 {
                    let previous = stream.lines[index - 1].text
                    if let last = previous.last, !tokenBreakEndings.contains(last) {
                        combined += " "
                    }
                }
                let location = (combined as NSString).length
                let length = (line.text as NSString).length
                combined += line.text
                segmentRanges.append(NSRange(location: location, length: length))
                segmentLines.append(line)
            }

            let hits = scanOCR(combined)
            guard !hits.isEmpty else { continue }

            for hit in hits {
                var boxes: [CGRect] = []
                for (index, segment) in segmentRanges.enumerated() {
                    let segmentEnd = segment.location + segment.length
                    let start = max(segment.location, hit.range.location)
                    let end = min(segmentEnd, hit.range.location + hit.range.length)
                    guard end > start else { continue }
                    let local = NSRange(location: start - segment.location, length: end - start)
                    let line = segmentLines[index]
                    let observationBox = line.box
                    var box = observationBox
                    let rangeStart = String.Index(utf16Offset: local.location, in: line.text)
                    let rangeEnd = String.Index(
                        utf16Offset: local.location + local.length, in: line.text)
                    if let tokenRect = try? line.candidate.boundingBox(for: rangeStart..<rangeEnd) {
                        let span = pixelBox(
                            localNormalized: tokenRect.boundingBox, roi: line.roi,
                            width: width, height: height)
                        if span.maxX > span.minX {
                            let pad = max(3, observationBox.height * 0.15)
                            let minX = max(observationBox.minX - 2, span.minX - pad)
                            let maxX = min(observationBox.maxX + 2, span.maxX + pad)
                            if maxX - minX >= 2 {
                                let minY = max(0, observationBox.minY - 2)
                                let maxY = min(height, observationBox.maxY + 2)
                                box = CGRect(
                                    x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                            }
                        }
                    }
                    boxes.append(box)
                }
                guard !boxes.isEmpty, let first = boxes.first else { continue }
                found.append(
                    MarkWithOrder(
                        label: hit.label, boxes: boxes,
                        orderY: first.minY, orderX: first.minX))
            }
        }

        found.sort { a, b in
            if abs(a.orderY - b.orderY) > 4 { return a.orderY < b.orderY }
            return a.orderX < b.orderX
        }
        guard !found.isEmpty else {
            return Outcome(image: image, marks: [])
        }
        let marks = found.map { Outcome.Mark(label: $0.label, boxes: $0.boxes) }
        let allBoxes = marks.flatMap(\.boxes)
        return Outcome(image: fill(allBoxes, into: image), marks: marks)
    }

    // MARK: - OCR

    /// Loads Vision's text-recognition model off the critical path. The first
    /// request in a process pays a multi-second model load; the app calls
    /// this at launch so the first screenshot is redacted at the warm speed.
    static func warmUp() {
        guard
            let context = CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let image = context.makeImage()
        else { return }
        _ = performVision(on: image, roi: nil)
    }

    private static func performVision(
        on image: CGImage, roi: CGRect?
    ) -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Language correction "fixes" random key characters into dictionary
        // words and halves their confidence; raw recognition matches the
        // secrets' character classes better.
        request.usesLanguageCorrection = false
        if let roi { request.regionOfInterest = roi }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        // Vision failures must not take the screenshot down with them.
        do { try handler.perform([request]) } catch { return [] }
        return request.results ?? []
    }

    private static func recognizeLines(in image: CGImage) -> [Line] {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var lines: [Line] = []

        func collect(from roi: CGRect) {
            for observation in performVision(on: image, roi: roi) {
                guard let candidate = observation.topCandidates(1).first else { continue }
                lines.append(
                    Line(
                        candidate: candidate,
                        text: candidate.string,
                        box: pixelBox(
                            localNormalized: observation.boundingBox, roi: roi,
                            width: width, height: height),
                        roi: roi))
            }
        }

        if max(width, height) <= directSide {
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            for observation in performVision(on: image, roi: nil) {
                guard let candidate = observation.topCandidates(1).first else { continue }
                lines.append(
                    Line(
                        candidate: candidate,
                        text: candidate.string,
                        box: pixelBox(
                            localNormalized: observation.boundingBox, roi: unit,
                            width: width, height: height),
                        roi: unit))
            }
        } else {
            for roi in textureROIs(in: image) {
                collect(from: roi)
            }
        }

        // Deduplicate observations from overlapping regions.
        lines.sort { $0.box.minY < $1.box.minY }
        var unique: [Line] = []
        for line in lines {
            let duplicate = unique.contains { other in
                let intersection = other.box.intersection(line.box)
                guard !intersection.isNull else { return false }
                let area = min(
                    other.box.width * other.box.height, line.box.width * line.box.height)
                return intersection.width * intersection.height > area * 0.55
            }
            if !duplicate { unique.append(line) }
        }
        return unique
    }

    private static func pixelBox(
        localNormalized box: CGRect, roi: CGRect, width: CGFloat, height: CGFloat
    ) -> CGRect {
        let minX = (roi.minX + box.minX * roi.width) * width
        let maxX = (roi.minX + box.maxX * roi.width) * width
        let minYBottom = roi.minY + box.minY * roi.height
        let maxYBottom = roi.minY + box.maxY * roi.height
        return CGRect(
            x: minX, y: (1 - maxYBottom) * height,
            width: maxX - minX, height: (maxYBottom - minYBottom) * height)
    }

    // MARK: - Text-region localization

    /// Cheap edge-density segmentation: find regions containing text-like
    /// detail so the accurate OCR pass can run on native-resolution crops.
    private static func textureROIs(in image: CGImage) -> [CGRect] {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let factor = min(1, analysisSide / max(width, height))
        let aw = Int((width * factor).rounded())
        let ah = Int((height * factor).rounded())
        guard aw > 0, ah > 0,
            let context = CGContext(
                data: nil, width: aw, height: ah, bitsPerComponent: 8, bytesPerRow: aw * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return [] }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: aw, height: ah))
        guard let data = context.data else { return [] }
        let pixels = data.bindMemory(to: UInt8.self, capacity: aw * ah * 4)

        var luminance = [UInt8](repeating: 0, count: aw * ah)
        for i in 0..<(aw * ah) {
            let o = i * 4
            luminance[i] = UInt8(
                (Int(pixels[o]) * 77 + Int(pixels[o + 1]) * 150 + Int(pixels[o + 2]) * 29) >> 8)
        }
        var edge = [Bool](repeating: false, count: aw * ah)
        for y in 0..<(ah - 1) {
            let row = y * aw
            for x in 0..<(aw - 1) {
                let value = Int(luminance[row + x])
                let dx = abs(value - Int(luminance[row + x + 1]))
                let dy = abs(value - Int(luminance[row + aw + x]))
                if max(dx, dy) >= 24 { edge[row + x] = true }
            }
        }

        let cell = 8
        let cols = (aw + cell - 1) / cell
        let rows = (ah + cell - 1) / cell
        var mask = [Bool](repeating: false, count: cols * rows)
        for cy in 0..<rows {
            for cx in 0..<cols {
                var count = 0
                var rowMask: UInt64 = 0
                var colMask: UInt64 = 0
                let y0 = cy * cell
                let y1 = min(ah, y0 + cell)
                let x0 = cx * cell
                let x1 = min(aw, x0 + cell)
                for y in y0..<y1 {
                    let base = y * aw
                    for x in x0..<x1 where edge[base + x] {
                        count += 1
                        rowMask |= 1 << UInt64(y - y0)
                        colMask |= 1 << UInt64(x - x0)
                    }
                }
                if count >= 5 && rowMask.nonzeroBitCount >= 3 && colMask.nonzeroBitCount >= 3 {
                    mask[cy * cols + cx] = true
                }
            }
        }

        // Connected components with small gap bridging so words/lines join.
        var component = [Int](repeating: -1, count: cols * rows)
        var components: [(minX: Int, minY: Int, maxX: Int, maxY: Int)] = []
        var stack: [Int] = []
        for cy in 0..<rows {
            for cx in 0..<cols where mask[cy * cols + cx] && component[cy * cols + cx] < 0 {
                let id = components.count
                var box = (minX: cx, minY: cy, maxX: cx, maxY: cy)
                stack.append(cy * cols + cx)
                component[cy * cols + cx] = id
                while let index = stack.popLast() {
                    let y = index / cols
                    let x = index % cols
                    box.minX = min(box.minX, x)
                    box.maxX = max(box.maxX, x)
                    box.minY = min(box.minY, y)
                    box.maxY = max(box.maxY, y)
                    for dy in -2...2 {
                        let ny = y + dy
                        guard ny >= 0, ny < rows else { continue }
                        for dx in -3...3 {
                            let nx = x + dx
                            guard nx >= 0, nx < cols else { continue }
                            let neighbor = ny * cols + nx
                            if mask[neighbor] && component[neighbor] < 0 {
                                component[neighbor] = id
                                stack.append(neighbor)
                            }
                        }
                    }
                }
                components.append(box)
            }
        }

        let padX: CGFloat = 50 / width
        let padY: CGFloat = 40 / height
        var regions: [CGRect] = components.map { box in
            let x0 = CGFloat(box.minX * cell) / CGFloat(aw)
            let x1 = CGFloat(min(aw, (box.maxX + 1) * cell)) / CGFloat(aw)
            let top = CGFloat(box.minY * cell) / CGFloat(ah)
            let bottom = CGFloat(min(ah, (box.maxY + 1) * cell)) / CGFloat(ah)
            let rect = CGRect(x: x0, y: 1 - bottom, width: x1 - x0, height: bottom - top)
            return rect.insetBy(dx: -padX, dy: -padY)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }

        // Greedily merge nearby regions while the union stays within the
        // per-request size cap, minimizing the number of Vision calls.
        var merged = true
        while merged {
            merged = false
            var best: (Int, Int, CGFloat)?
            for i in regions.indices {
                for j in regions.indices where j > i {
                    let union = regions[i].union(regions[j])
                    guard union.width * width <= maxROISide,
                        union.height * height <= maxROISide
                    else { continue }
                    let added = union.width * union.height
                        - regions[i].width * regions[i].height
                        - regions[j].width * regions[j].height
                    if best == nil || added < best!.2 { best = (i, j, added) }
                }
            }
            if let (i, j, _) = best {
                regions[i] = regions[i].union(regions[j])
                regions.remove(at: j)
                merged = true
            }
        }

        // Split any oversized region into fixed tiles (rare fallback).
        var output: [CGRect] = []
        for region in regions {
            let wpx = region.width * width
            let hpx = region.height * height
            if wpx <= maxROISide && hpx <= maxROISide {
                output.append(region)
            } else {
                let nx = max(1, Int(ceil(wpx / maxROISide)))
                let ny = max(1, Int(ceil(hpx / maxROISide)))
                let tw = region.width / CGFloat(nx)
                let th = region.height / CGFloat(ny)
                for iy in 0..<ny {
                    for ix in 0..<nx {
                        output.append(
                            CGRect(
                                x: region.minX + CGFloat(ix) * tw,
                                y: region.minY + CGFloat(iy) * th,
                                width: tw, height: th))
                    }
                }
            }
        }
        return output
    }

    // MARK: - OCR text folding and matching

    /// Vision's accurate model occasionally renders a Latin glyph as a
    /// look-alike (`о` for `o`, `Х` for `X`, `Ø`/`ø` for `0`, `|` for `l`, …),
    /// which breaks the secret patterns' character classes. Folding those to
    /// ASCII before scanning recovers the match. The fold is strictly 1:1 and
    /// preserves UTF-16 length (unknown non-ASCII BMP characters become
    /// spaces), so hit offsets still index the original candidate string for
    /// geometry. Common OCR casing slips on well-known secret prefixes
    /// (`Sk-proj-` at line start) are normalized to the canonical prefix.
    static func foldLookalikes(_ text: String) -> String {
        var units = Array(text.utf16)
        let extra: [Character: Character] = [
            "ø": "0",
            "—": "-", "–": "-", "−": "-", "‐": "-", "‑": "-", "‒": "-", "―": "-",
            "“": "\"", "”": "\"", "„": "\"", "‟": "\"",
            "‘": "'", "’": "'", "‚": "'", "‛": "'", "…": ".",
        ]
        for i in units.indices {
            let unit = units[i]
            if (0xD800...0xDFFF).contains(unit) { continue }
            guard let scalar = Unicode.Scalar(unit) else { continue }
            let character = Character(scalar)
            if let mapped = lookalikes[character], let replacement = Array(String(mapped).utf16).first {
                units[i] = replacement
                continue
            }
            if unit < 128 { continue }
            if let mapped = extra[character], let replacement = Array(String(mapped).utf16).first {
                units[i] = replacement
            } else {
                units[i] = 32
            }
        }

        let prefixes = [
            "sk-proj-", "sk-svcacct-", "sk-admin-", "sk-ant-api03-", "sk-ant-admin01-",
            "sk_live_", "sk_test_", "sk_prod_", "rk_live_", "rk_test_", "rk_prod_",
            "github_pat_", "ghp_", "gho_", "ghs_", "ghu_", "ghr_",
            "xoxb-", "xoxp-", "xoxa-", "xoxr-", "xoxs-", "npm_", "SG.", "eyJ",
            "AKIA", "ASIA", "ABIA", "ACCA", "A3T",
        ]
        for prefix in prefixes {
            let pattern = Array(prefix.utf16)
            var i = 0
            while i + pattern.count <= units.count {
                var matches = true
                for k in 0..<pattern.count
                where asciiLowercase(units[i + k]) != asciiLowercase(pattern[k]) {
                    matches = false
                    break
                }
                if matches {
                    var atBoundary = i == 0 || !isWordUnit(units[i - 1])
                    if !atBoundary {
                        // A leading quote misread as i/I/l/1/| right before a
                        // secret prefix (`KEY=isk-proj-...`): break it off so
                        // the pattern's \b matches the canonical prefix.
                        let previous = units[i - 1]
                        let quoteLike =
                            previous == 105 || previous == 73 || previous == 108
                            || previous == 49 || previous == 124
                        if quoteLike, i == 1 || !isWordUnit(units[i - 2]) {
                            units[i - 1] = 32
                            atBoundary = true
                        }
                    }
                    if atBoundary {
                        for k in 0..<pattern.count { units[i + k] = pattern[k] }
                        i += pattern.count
                        continue
                    }
                }
                i += 1
            }
        }

        // OpenAI keys contain the literal `T3BlbkFJ`, whose lowercase `l` is
        // a frequent `1`/`I`/`|` OCR confusion.
        let marker = Array("T3BlbkFJ".utf16)
        var i = 0
        while i + 8 <= units.count {
            let u0 = asciiLowercase(units[i])
            let u1 = units[i + 1]
            let u2 = asciiLowercase(units[i + 2])
            let u3 = units[i + 3]
            let u4 = asciiLowercase(units[i + 4])
            let u5 = asciiLowercase(units[i + 5])
            let u6 = asciiLowercase(units[i + 6])
            let u7 = asciiLowercase(units[i + 7])
            if u0 == 116 && u1 == 51 && u2 == 98
                && (u3 == 108 || u3 == 49 || u3 == 105 || u3 == 124)
                && u4 == 98 && u5 == 107 && u6 == 102 && u7 == 106 {
                for k in 0..<8 { units[i + k] = marker[k] }
                i += 8
            } else {
                i += 1
            }
        }
        return String(utf16CodeUnits: units, count: units.count)
    }

    static let lookalikes: [Character: Character] = [
        // Cyrillic lower
        "а": "a", "б": "b", "в": "B", "г": "r", "д": "d", "е": "e", "ё": "e",
        "з": "3", "и": "u", "й": "u", "к": "k", "л": "n", "м": "m", "н": "h",
        "о": "o", "п": "n", "с": "c", "т": "t", "у": "y", "ф": "f", "х": "x",
        "ц": "u", "ч": "h", "ш": "w", "щ": "w", "ы": "b", "ь": "b", "э": "3",
        "є": "e", "і": "i", "ј": "j",
        // Cyrillic upper
        "А": "A", "Б": "B", "В": "B", "Г": "r", "Д": "D", "Е": "E", "Ё": "E",
        "З": "3", "И": "N", "К": "K", "М": "M", "Н": "H", "О": "O", "П": "n",
        "Р": "P", "С": "C", "Т": "T", "У": "Y", "Ф": "F", "Х": "X", "Ц": "U",
        "Ч": "h", "Ш": "W", "Ы": "B", "Ь": "b", "Э": "3", "І": "I", "Ј": "J",
        "Ѕ": "S", "ԁ": "d", "ԛ": "q", "Ԍ": "G",
        // Greek
        "α": "a", "β": "B", "γ": "y", "ε": "e", "η": "n", "ι": "i", "κ": "k",
        "μ": "u", "ν": "v", "ο": "o", "π": "n", "ρ": "p", "υ": "u", "φ": "f",
        "χ": "x", "ω": "w", "Α": "A", "Β": "B", "Ε": "E", "Ζ": "Z", "Η": "H",
        "Ι": "I", "Κ": "K", "Μ": "M", "Ν": "N", "Ο": "O", "Ρ": "P", "Τ": "T",
        "Υ": "Y", "Φ": "F", "Χ": "X",
        // OCR confusions on long opaque tokens: the accurate model sometimes
        // swaps `l` for a bar, `f` for a dagger, `0` for a slashed O, or
        // hallucinates a trailing bar. Those punctuation marks are not in any
        // secret pattern's character class, so the swap truncates the match
        // (or voids its terminator) and the secret leaks. Folding them back
        // restores the class match; the entropy floor keeps a bridged run of
        // ordinary words from tripping the generic rules.
        "|": "l", "¦": "l", "†": "f", "Ø": "0", "+": "t",
    ]

    private static func isWordUnit(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122)
            || unit == 95
    }

    private static func isTokenUnit(_ unit: UInt16) -> Bool {
        isWordUnit(unit) || unit == 45 || unit == 46 || unit == 47 || unit == 43 || unit == 61
    }

    private static func asciiLowercase(_ unit: UInt16) -> UInt16 {
        (unit >= 65 && unit <= 90) ? unit + 32 : unit
    }

    private struct TextVariant {
        let text: String
        /// Variant UTF-16 boundary offset -> original UTF-16 offset.
        let map: [Int]
    }

    private struct OCHit {
        let label: String
        let range: NSRange
    }

    /// Runs the exact GitLeaks rules over a line stream, with a few OCR-aware
    /// variants whose matches map back to original offsets:
    /// - punctuation spacing: Vision drops the space before `.`/`,`/`!`/`?`
    ///   (e.g. a sentence-ending key `sk_live_... .` becomes `sk_live_....`),
    ///   which breaks the rules' terminator class;
    /// - a hallucinated trailing `i` for a closing quote at a long token's end;
    /// - dash runs around PEM headers, which Vision compresses.
    private static func scanOCR(_ combined: String) -> [OCHit] {
        let folded = foldLookalikes(combined)
        var variants: [TextVariant] = [
            identityVariant(folded), punctuationVariant(folded),
        ]
        if let variant = trailingIVariant(folded) { variants.append(variant) }
        if let variant = pemVariant(folded) { variants.append(variant) }

        var hits: [OCHit] = []
        for variant in variants {
            for hit in SecretScanner.mergedHits(in: variant.text) {
                let endIndex = hit.range.location + hit.range.length
                guard endIndex < variant.map.count else { continue }
                let start = variant.map[hit.range.location]
                let end = variant.map[endIndex]
                guard end > start else { continue }
                let range = NSRange(location: start, length: end - start)
                if hits.contains(where: {
                    $0.label == hit.label && NSIntersectionRange($0.range, range).length > 0
                }) {
                    continue
                }
                hits.append(OCHit(label: hit.label, range: range))
            }
        }
        return hits.sorted { $0.range.location < $1.range.location }
    }

    private static func identityVariant(_ text: String) -> TextVariant {
        let count = text.utf16.count
        return TextVariant(text: text, map: Array(0...count))
    }

    private static func punctuationVariant(_ base: String) -> TextVariant {
        var units = Array(base.utf16)
        for i in units.indices {
            let unit = units[i]
            if unit == 46 || unit == 44 || unit == 33 || unit == 63 { units[i] = 32 }
        }
        return TextVariant(
            text: String(utf16CodeUnits: units, count: units.count),
            map: Array(0...units.count))
    }

    private static func trailingIVariant(_ base: String) -> TextVariant? {
        var units = Array(base.utf16)
        var changed = false
        let count = units.count
        var i = 0
        while i < count {
            if isTokenUnit(units[i]) {
                var j = i
                while j < count && isTokenUnit(units[j]) { j += 1 }
                if j - i >= 20 && (units[j - 1] == 105 || units[j - 1] == 73) {
                    let nextOK =
                        j == count || units[j] == 32 || units[j] == 34 || units[j] == 39
                        || units[j] == 59
                    if nextOK {
                        units[j - 1] = 32
                        changed = true
                    }
                }
                i = j
            } else {
                i += 1
            }
        }
        guard changed else { return nil }
        return TextVariant(
            text: String(utf16CodeUnits: units, count: count),
            map: Array(0...count))
    }

    private static func pemVariant(_ base: String) -> TextVariant? {
        let regex = try! NSRegularExpression(
            pattern: "-*(?:BEGIN|END) PRIVATE KEY-*", options: [.caseInsensitive])
        let ns = base as NSString
        let matches = regex.matches(in: base, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        let baseUnits = Array(base.utf16)
        var output: [UInt16] = []
        var map: [Int] = [0]
        var position = 0
        for match in matches {
            let start = match.range.location
            let end = match.range.location + match.range.length
            guard start >= position else { continue }
            for j in position..<start {
                output.append(baseUnits[j])
                map.append(j + 1)
            }
            let text = ns.substring(with: match.range).uppercased()
            let canonical = text.contains("BEGIN") ? "-----BEGIN PRIVATE KEY-----" : "-----END PRIVATE KEY-----"
            let canonicalUnits = Array(canonical.utf16)
            let length = max(1, end - start)
            for k in 0..<canonicalUnits.count {
                output.append(canonicalUnits[k])
                map.append(start + ((k + 1) * length) / canonicalUnits.count)
            }
            position = end
        }
        for j in position..<baseUnits.count {
            output.append(baseUnits[j])
            map.append(j + 1)
        }
        return TextVariant(text: String(utf16CodeUnits: output, count: output.count), map: map)
    }

    // MARK: - Drawing

    private static func fill(_ boxes: [CGRect], into image: CGImage) -> CGImage {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // The context is bottom-up; our boxes are top-left pixel coordinates.
        for box in boxes {
            context.fill(CGRect(
                x: box.minX, y: CGFloat(image.height) - box.maxY,
                width: box.width, height: box.height))
        }
        return context.makeImage() ?? image
    }
}
