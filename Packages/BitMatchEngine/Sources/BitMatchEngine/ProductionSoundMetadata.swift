import Foundation

/// Bounded, opt-in WAVE/BWF inspection on the same handle that supplied the
/// checksum. The offsets and time reference are in samples, never milliseconds.
struct ProductionSoundMetadata {
    enum Invalid: Error { case wave, xml }
    var channels = 0
    var sampleRate = 0
    var bits = 0
    var samples: UInt64?
    var conflictingTimestamps = false
    var fields: [String: String] = [:]
    var tracks: [String] = []

    var timecode: String? {
        // Recorder pull-up/down rates can use a timestamp clock different
        // from the playback rate. Never reinterpret it as the fmt sample rate.
        guard let samples, (1...768_000).contains(sampleRate),
              fields["TIMESTAMP_SAMPLE_RATE"].map({ Int($0) == sampleRate }) ?? true,
              let rate = fields["TIMECODE_RATE"],
              let flag = fields["TIMECODE_FLAG"]?.uppercased(), ["DF", "NDF"].contains(flag) else { return nil }
        let numerator: UInt64, denominator: UInt64, nominal: UInt64
        switch rate {
        case "24", "24/1": (numerator, denominator, nominal) = (24, 1, 24)
        case "25", "25/1": (numerator, denominator, nominal) = (25, 1, 25)
        case "30", "30/1": (numerator, denominator, nominal) = (30, 1, 30)
        case "48", "48/1": (numerator, denominator, nominal) = (48, 1, 48)
        case "50", "50/1": (numerator, denominator, nominal) = (50, 1, 50)
        case "60", "60/1": (numerator, denominator, nominal) = (60, 1, 60)
        case "24000/1001", "23.976": (numerator, denominator, nominal) = (24000, 1001, 24)
        case "30000/1001", "29.97": (numerator, denominator, nominal) = (30000, 1001, 30)
        case "60000/1001", "59.94": (numerator, denominator, nominal) = (60000, 1001, 60)
        default: return nil
        }
        let sampleClock = UInt64(sampleRate)
        guard samples < sampleClock * 86_400 else { return nil }
        // Fractional rates can put a frame boundary between two samples.
        let divisor = sampleClock * denominator
        var frames = (samples * numerator + numerator / 2) / divisor
        if flag == "DF" {
            guard denominator == 1001, nominal == 30 || nominal == 60 else { return nil }
            let drop = nominal / 15
            let tenMinutes = nominal * 600 - 9 * drop
            let remainder = frames % tenMinutes
            frames += 9 * drop * (frames / tenMinutes)
            if remainder >= drop { frames += drop * ((remainder - drop) / (nominal * 60 - drop)) }
        }
        let seconds = frames / nominal
        guard seconds < 86_400 else { return nil }
        return String(format: "%02d:%02d:%02d%@%02d", Int(seconds / 3600), Int(seconds / 60 % 60),
                      Int(seconds % 60), flag == "DF" ? ";" : ":", Int(frames % nominal))
    }

    static func read(_ handle: FileHandle, size: Int64) throws -> Self {
        guard size >= 12 else { throw Invalid.wave }
        func bytes(_ offset: UInt64, _ length: Int) throws -> Data {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: length), data.count == length else { throw Invalid.wave }
            return data
        }
        func number(_ data: Data, _ index: Int, _ count: Int = 4) -> UInt64 {
            data[index..<(index + count)].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        let header = try bytes(0, 12)
        let format = String(decoding: header.prefix(4), as: UTF8.self)
        guard ["RIFF", "RF64", "BW64"].contains(format), header.suffix(4) == Data("WAVE".utf8) else { throw Invalid.wave }
        var limit = number(header, 4) + 8
        var offset: UInt64 = 12
        var largeData: UInt64?
        if format != "RIFF" {
            guard size >= 48, limit == UInt64(UInt32.max) + 8 else { throw Invalid.wave }
            let ds = try bytes(12, 36)
            let n = number(ds, 4)
            guard ds.prefix(4) == Data("ds64".utf8), n >= 28,
                  number(ds, 8, 8) <= UInt64(size - 8) else { throw Invalid.wave }
            limit = number(ds, 8, 8) + 8
            largeData = number(ds, 16, 8)
            offset += 8 + n + n % 2
        }
        guard limit <= UInt64(size), offset <= limit else { throw Invalid.wave }
        var result = Self()
        var seen = Set<String>()
        var chunks = 0
        while offset < limit {
            try Task.checkCancellation()
            chunks += 1
            guard chunks <= 4096, limit - offset >= 8 else { throw Invalid.wave }
            let chunk = try bytes(offset, 8)
            let id = String(decoding: chunk.prefix(4), as: UTF8.self)
            let n = number(chunk, 4)
            let length = id == "data" && n == UInt32.max ? largeData ?? n : n
            offset += 8
            guard length <= limit - offset else { throw Invalid.wave }
            if ["fmt ", "data", "bext", "iXML"].contains(id), !seen.insert(id).inserted { throw Invalid.wave }
            switch id {
            case "fmt ":
                guard length >= 16 else { throw Invalid.wave }
                let fmt = try bytes(offset, 16)
                result.channels = Int(number(fmt, 2, 2))
                result.sampleRate = Int(number(fmt, 4))
                result.bits = Int(number(fmt, 14, 2))
                guard [1, 3, 65534].contains(number(fmt, 0, 2)), result.channels > 0,
                      (1...768_000).contains(result.sampleRate), result.bits > 0 else { throw Invalid.wave }
            case "bext":
                guard length >= 346 else { throw Invalid.wave }
                result.samples = number(try bytes(offset + 338, 8), 0, 8)
            case "iXML":
                guard length > 0, length <= 1_048_576 else { throw Invalid.xml }
                let xml = try SoundXML.parse(bytes(offset, Int(length)))
                result.fields = xml.fields
                result.tracks = xml.tracks
            default: break
            }
            // Some recorders omit the final alignment byte. Never skip
            // a missing interior byte or accept a truncated payload.
            offset += length
            if offset < limit { offset += length % 2 }
        }
        guard offset == limit, seen.contains("fmt "), seen.contains("data") else { throw Invalid.wave }
        guard (result.fields["TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_HI"] == nil) ==
              (result.fields["TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO"] == nil) else { throw Invalid.xml }
        if let hi = result.fields["TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_HI"],
           let lo = result.fields["TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO"] {
            guard let high = UInt32(hi), let low = UInt32(lo) else { throw Invalid.xml }
            let stamp = UInt64(high) << 32 | UInt64(low)
            if let bwf = result.samples, bwf != stamp {
                // A conflict invalidates the time reference, not the slate.
                result.conflictingTimestamps = true
                result.samples = nil
            } else {
                result.samples = stamp
            }
        }
        return result
    }
}

private final class SoundXML: NSObject, XMLParserDelegate {
    var fields: [String: String] = [:]
    var tracks: [String] = []
    private var path: [String] = []
    private var value = ""
    private var invalid = false
    private var trackName: String?

    static func parse(_ input: Data) throws -> SoundXML {
        var data = input
        while data.last == 0 { data.removeLast() }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else { throw ProductionSoundMetadata.Invalid.xml }
        let delegate = SoundXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), !delegate.invalid, delegate.path.isEmpty else { throw ProductionSoundMetadata.Invalid.xml }
        return delegate
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard path.count < 24, !path.isEmpty || name == "BWFXML" else { invalid = true; parser.abortParsing(); return }
        path.append(name)
        value = ""
        if path == ["BWFXML", "TRACK_LIST", "TRACK"] { trackName = nil }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard value.utf8.count + string.utf8.count <= 16384 else { invalid = true; parser.abortParsing(); return }
        value += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { _ = path.popLast(); value = "" }
        if path == ["BWFXML", "TRACK_LIST", "TRACK", "NAME"] {
            guard trackName == nil else { invalid = true; return }
            trackName = clean
        } else if path == ["BWFXML", "TRACK_LIST", "TRACK"] {
            guard tracks.count < 256 else { invalid = true; return }
            tracks.append(trackName ?? "")
        } else if (path.count == 2 && ["PROJECT", "TAPE", "SCENE", "TAKE", "NOTE", "CIRCLED"].contains(name))
                    || (path == ["BWFXML", "SPEED", name] && ["TIMECODE_RATE", "TIMECODE_FLAG", "TIMESTAMP_SAMPLE_RATE",
                        "TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_HI", "TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO"].contains(name)) {
            if fields.updateValue(clean, forKey: name) != nil { invalid = true }
        }
    }
}
