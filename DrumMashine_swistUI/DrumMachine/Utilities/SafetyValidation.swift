import Foundation

/// Shared validation and finite-clamping helpers for untrusted files, persistence, and DSP boundaries.
nonisolated enum InputValidation {
    static let allowedSampleExtensions: Set<String> = ["wav", "aiff", "aif", "caf"]
    static let maxJSONStoreBytes = 16 * 1024 * 1024
    static let maxProjectFileBytes = 100 * 1024 * 1024
    static let maxProjectSampleBytes = 50 * 1024 * 1024
    static let maxProjectTotalSampleBytes = 100 * 1024 * 1024
    static let maxProjectSamples = 64
    static let maxProjectUserPresets = 512
    static let maxProjectKits = 128
    static let maxProjectScenes = 128
    static let maxPatternSlots = 16
    static let maxTracks = 8
    static let maxSteps = 64
    static let maxArticulations = 16
    static let maxCurvePoints = 64

    /// Validates a single-component audio filename safe to store inside `Samples/`.
    static func safeSampleFileName(_ name: String) -> String? {
        guard !name.isEmpty, name.utf8.count <= 255 else { return nil }
        guard !name.hasPrefix("."), name != ".", name != ".." else { return nil }
        for scalar in name.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return nil }
        }
        guard !name.contains("/"), !name.contains("\\"), !name.contains(":") else { return nil }
        let base = (name as NSString).lastPathComponent
        guard base == name else { return nil }
        let ext = (base as NSString).pathExtension.lowercased()
        guard allowedSampleExtensions.contains(ext) else { return nil }
        return base
    }

    /// Returns a child URL strictly inside `root` for a validated sample filename.
    static func safeSampleURL(named fileName: String, inside root: URL) -> URL? {
        guard let safe = safeSampleFileName(fileName) else { return nil }
        let standardizedRoot = root.standardizedFileURL
        let candidate = standardizedRoot.appendingPathComponent(safe, isDirectory: false).standardizedFileURL
        let prefix = standardizedRoot.path.hasSuffix("/") ? standardizedRoot.path : standardizedRoot.path + "/"
        guard candidate.path.hasPrefix(prefix) else { return nil }
        return candidate
    }

    /// Verifies an existing file at `url` is a regular, non-symlink file inside `root` (when given).
    static func isRegularNonSymlinkFile(at url: URL, inside root: URL? = nil) -> Bool {
        guard url.isFileURL else { return false }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        guard values.isSymbolicLink == false, values.isRegularFile == true else { return false }
        if let root {
            let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
            let resolvedFile = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFile.hasPrefix(prefix) else { return false }
        }
        return true
    }

    /// Reads at most `maxBytes` from a verified regular non-symlink file, avoiding TOCTOU growth OOM.
    static func readBoundedData(from url: URL, maxBytes: Int, inside root: URL? = nil) throws -> Data {
        guard url.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isSymbolicLink == false, values.isRegularFile == true else {
            throw CocoaError(.fileReadNoPermission)
        }
        if let root {
            let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
            let resolvedFile = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFile.hasPrefix(prefix) else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        guard let size = values.fileSize, size >= 0, size <= maxBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let chunk = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard chunk.count <= maxBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
        return chunk
    }

    static func clampFinite(_ value: Float, _ lo: Float, _ hi: Float, default fallback: Float) -> Float {
        guard value.isFinite else { return fallback }
        return min(hi, max(lo, value))
    }

    static func clampFinite(_ value: Double, _ lo: Double, _ hi: Double, default fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(hi, max(lo, value))
    }

    static func clampOptionalFinite(_ value: Float?, _ lo: Float, _ hi: Float) -> Float? {
        guard let value, value.isFinite else { return nil }
        return min(hi, max(lo, value))
    }

    static func clampOptionalFinite(_ value: Double?, _ lo: Double, _ hi: Double) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(hi, max(lo, value))
    }
}
