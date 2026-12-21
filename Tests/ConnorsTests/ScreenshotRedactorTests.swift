import AppKit
import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import Connors

/// Test secrets are assembled at runtime so the fixtures do not trip
/// repository secret scanning while still exercising the detectors.
private func fixtureSecret(_ pieces: String...) -> String {
    pieces.joined()
}

/// Top-down RGBA pixel access for the bitmap images rendered and returned here.
private struct Pixels {
    let bytes: [UInt8]
    let bytesPerRow: Int
    let bpp: Int
    let width: Int
    let height: Int

    init(_ image: CGImage) {
        let data = image.dataProvider?.data as Data? ?? Data()
        bytes = [UInt8](data)
        bytesPerRow = image.bytesPerRow
        bpp = image.bitsPerPixel / 8
        width = image.width
        height = image.height
    }

    func brightness(_ x: Int, _ y: Int) -> Int {
        guard x >= 0, y >= 0, x < width, y < height else { return 255 }
        let o = y * bytesPerRow + x * bpp
        guard o + 2 < bytes.count else { return 255 }
        return (Int(bytes[o]) + Int(bytes[o + 1]) + Int(bytes[o + 2])) / 3
    }

    func isBlack(_ x: Int, _ y: Int) -> Bool { brightness(x, y) < 30 }
    func isLight(_ x: Int, _ y: Int) -> Bool { brightness(x, y) > 200 }
}

private struct Row {
    let text: String
    let font: CTFont
    let baseline: CGFloat
    let token: String?
}

/// Renders rows with CoreText into an exact-size bitmap (the delivered capture
/// is 1 px/pt, so 14 px glyphs here are the real scale), returning the image
/// and the advance span of each requested token in top-left pixel coordinates.
private func render(_ rows: [Row], width: Int = 760, height: Int = 120) -> (
    image: CGImage, spans: [String: (minX: CGFloat, maxX: CGFloat)]
) {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
    var spans: [String: (minX: CGFloat, maxX: CGFloat)] = [:]
    for row in rows {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: row.text, attributes: [
                .font: row.font, .kern: 0.0,
            ]))
        context.textPosition = CGPoint(x: 20, y: row.baseline)
        CTLineDraw(line, context)
        guard let token = row.token else { continue }
        let range = (row.text as NSString).range(of: token)
        let start = 20 + CTLineGetOffsetForStringIndex(line, range.location, nil)
        let end = 20 + CTLineGetOffsetForStringIndex(
            line, range.location + range.length, nil)
        spans[token] = (start, end)
    }
    return (context.makeImage()!, spans)
}

private func systemFont(_ size: CGFloat) -> CTFont {
    CTFontCreateUIFontForLanguage(.system, size, nil)!
}

private func menlo(_ size: CGFloat) -> CTFont {
    CTFontCreateWithName("Menlo" as CFString, size, nil)
}

@Test func ocrConfusionFoldingRecoversGarbledTokens() {
    // Vision sometimes reads `l` as `|` (or hallucinates a trailing bar) on
    // long opaque tokens, which breaks every pattern's character class. The
    // fold must be strictly 1:1 so hit ranges still index the original string.
    let clean =
        "Secret key: " + fixtureSecret(
            "sk_live_", "51H9xK2eZvKYlo2CkYQ9kT7wP3nB8dR6vX1mN0aB4cD5eF6gH7iJ8kL9mNOpQ2r")
    let garbled = clean.replacingOccurrences(of: "KYlo", with: "KY|o")
    let folded = ScreenshotRedactor.foldLookalikes(garbled)
    #expect(folded == clean)
    #expect(folded.utf16.count == garbled.utf16.count)
    #expect(SecretScanner.mergedHits(in: folded).map(\.label) == ["stripe access token"])

    // A hallucinated trailing bar folds to a word character, restoring the
    // end-of-string terminator instead of voiding the match.
    #expect(SecretScanner.mergedHits(in: ScreenshotRedactor.foldLookalikes(clean + "|"))
        .contains { $0.label == "stripe access token" })

    // Cyrillic look-alikes from the accurate model fold to ASCII.
    #expect(ScreenshotRedactor.foldLookalikes(fixtureSecret("sk_live_", "4еС39Hq"))
        == fixtureSecret("sk_live_", "4eC39Hq"))

    // Common OCR slips on token boundaries and literals: line-start casing,
    // a quote read as `i` glued to the prefix, `1` for `l` in the OpenAI
    // marker, and compressed plot dashes.
    #expect(ScreenshotRedactor.foldLookalikes("Sk-proj-abc") == "sk-proj-abc")
    #expect(ScreenshotRedactor.foldLookalikes("KEY=i" + fixtureSecret("sk_live_", "abc"))
        == "KEY= " + fixtureSecret("sk_live_", "abc"))
    #expect(ScreenshotRedactor.foldLookalikes("aT3B1bkFJb") == "aT3BlbkFJb")
}

@Test func screenshotSecretsAreRedactedSpanLevel() throws {
    ScreenshotRedactor.warmUp()
    let sf = systemFont(14)
    let mono = menlo(14)
    let keyToken = fixtureSecret("sk_live_", "4eC39HqLyjWDarjtT1zdp7dc")
    let cardToken = "4532 0151 1283 0366"
    let (page, spans) = render([
        Row(text: "Secret key: \(keyToken)", font: sf, baseline: 78, token: keyToken),
        Row(text: "Card \(cardToken)", font: mono, baseline: 36, token: cardToken),
    ])

    let outcome = ScreenshotRedactor.redact(in: page)
    #expect(Set(outcome.labels) == ["stripe access token", "credit card number (Visa)"])
    #expect(outcome.boxes.count == 2)
    #expect(outcome.hasSecrets)
    #expect(outcome.note?.contains("redacted 2 in the screenshot") == true)

    let redacted = Pixels(outcome.image)
    let original = Pixels(page)
    // Token spans: the boxes land on the token's advance width (within a few
    // pixels of padding) and nowhere else on the row.
    for (token, baseline) in [(keyToken, CGFloat(78)), (cardToken, CGFloat(36))] {
        let span = try #require(spans[token])
        let lineTop = 120 - baseline
        let box = try #require(outcome.boxes.first {
            $0.minX < span.maxX && $0.maxX > span.minX
                && $0.minY < lineTop && $0.maxY > lineTop - 16
        })
        #expect(abs(box.minX - span.minX) <= 8)
        #expect(abs(box.maxX - span.maxX) <= 8)
        // Vertical bounds hug the line: top-left baseline row ± glyph extent.
        #expect(box.minY >= lineTop - 22 && box.minY <= lineTop)
        #expect(box.maxY >= lineTop && box.maxY <= lineTop + 16)
        // Every glyph pixel in the token's core band is painted over.
        let bandTop = Int(lineTop) - 8
        let bandBottom = Int(lineTop) + 2
        for y in bandTop...bandBottom {
            for x in Int(span.minX) + 4...Int(span.maxX) - 4 {
                #expect(redacted.isBlack(x, y), "token pixel (\(x),\(y)) leaked")
            }
        }
    }

    // Span-level, not line-level: the labels stay readable. The text left of
    // the key's box is untouched — its light background pixels are still light.
    let keySpan = try #require(spans[keyToken])
    var light = 0
    var total = 0
    for y in (Int(120 - 78) - 8)...(Int(120 - 78) + 2) {
        for x in 20..<(Int(keySpan.minX) - 12) {
            total += 1
            if redacted.isLight(x, y) && original.isLight(x, y) { light += 1 }
        }
    }
    #expect(total > 0)
    #expect(light * 2 > total)
}

@Test func cleanScreenshotIsLeftUntouched() {
    ScreenshotRedactor.warmUp()
    let sf = systemFont(14)
    let (page, _) = render([
        Row(text: "Settings", font: sf, baseline: 96, token: nil),
        Row(text: "Order 8231-4420", font: sf, baseline: 64, token: nil),
        Row(text: "Support phone 555-0100", font: sf, baseline: 32, token: nil),
    ])
    let outcome = ScreenshotRedactor.redact(in: page)
    #expect(outcome.labels.isEmpty)
    #expect(outcome.boxes.isEmpty)
    #expect(!outcome.hasSecrets)
    #expect(outcome.note == nil)
    // Nothing detected: the original image object is returned untouched.
    #expect(outcome.image === page)
}

@Test func outcomeNoteSummarizesRepeatedLabels() throws {
    let onePixel = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    let outcome = ScreenshotRedactor.Outcome(
        image: onePixel,
        marks: [
            .init(label: "stripe access token", boxes: [.zero]),
            .init(label: "stripe access token", boxes: [.zero]),
            .init(label: "jwt", boxes: [.zero]),
        ])
    #expect(
        outcome.note
            == "[secret scan: redacted 3 in the screenshot — stripe access token x2, jwt]")
}
