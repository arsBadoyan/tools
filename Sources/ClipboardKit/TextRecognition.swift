import CoreGraphics
import Foundation
import Vision

public enum RecognitionError: LocalizedError {
    case noText
    public var errorDescription: String? { "В выделенной области не найден текст." }
}

/// On-device OCR through Vision. Nothing leaves the Mac and no network is used.
public enum TextRecognizer {
    public static let languages = ["ru-RU", "en-US"]

    /// Blocking; call from a detached task. Lines are rebuilt in reading order.
    public static func recognize(_ image: CGImage, languages: [String] = languages) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let observations = (request.results ?? []).compactMap { observation -> (CGRect, String)? in
            guard let text = observation.topCandidates(1).first?.string, !text.isEmpty else { return nil }
            return (observation.boundingBox, text)
        }
        let text = assemble(observations)
        guard !text.isEmpty else { throw RecognitionError.noText }
        return text
    }

    /// Vision reports independent boxes; group the ones that share a baseline back into lines.
    static func assemble(_ observations: [(CGRect, String)]) -> String {
        var rows: [[(CGRect, String)]] = []
        for observation in observations.sorted(by: { $0.0.midY > $1.0.midY }) {
            let tolerance = max(observation.0.height, rows.last?.first?.0.height ?? 0) * 0.5
            if let reference = rows.last?.first, abs(reference.0.midY - observation.0.midY) <= tolerance {
                rows[rows.count - 1].append(observation)
            } else {
                rows.append([observation])
            }
        }
        return rows
            .map { $0.sorted { $0.0.minX < $1.0.minX }.map(\.1).joined(separator: " ") }
            .joined(separator: "\n")
    }
}
