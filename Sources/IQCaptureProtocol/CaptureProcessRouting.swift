// Per-process routing for the App Mixer: which processes the capture helper
// silences outright and which it lets play natively past the EQ.
//
// The app decides, the helper applies. The app owns the process catalog, the
// persisted rules and the per-PID overrides; the helper only ever receives the
// resolved PID sets. Messages are state, not commands: every message carries
// the complete desired sets, so a lost or repeated message cannot leave the
// helper out of step, and a freshly launched helper gets the same sets as
// startup arguments before it builds its first tap.

import Foundation

public struct CaptureProcessRouting: Codable, Equatable, Sendable {
    public static let messageType = "processRouting"
    /// A newline-delimited control line is never allowed to grow past this.
    /// 64 KiB holds several thousand PIDs, far beyond any real process count.
    public static let maxLineBytes = 65_536

    /// Helper arguments carrying the initial sets as comma-separated PIDs.
    public static let mutedArgument = "--muted-pids"
    public static let bypassedArgument = "--bypassed-pids"

    /// Silenced: excluded from the EQ tap and held in the helper's mute tap.
    public var muted: Set<Int32>
    /// Bypassed: excluded from the EQ tap only, so they play natively,
    /// without EQ (#212).
    public var bypassed: Set<Int32>

    public static let empty = CaptureProcessRouting(muted: [], bypassed: [])

    /// A PID present in both sets is treated as muted: muting is the stronger
    /// user intent, and a bypassed-and-muted process must not stay audible.
    public init(muted: Set<Int32>, bypassed: Set<Int32>) {
        let validMuted = muted.filter { $0 > 0 }
        self.muted = validMuted
        self.bypassed = bypassed.filter { $0 > 0 }.subtracting(validMuted)
    }

    public var isEmpty: Bool { muted.isEmpty && bypassed.isEmpty }

    // MARK: Startup arguments

    public var arguments: [String] {
        var args: [String] = []
        if !muted.isEmpty {
            args += [Self.mutedArgument, Self.pidList(muted)]
        }
        if !bypassed.isEmpty {
            args += [Self.bypassedArgument, Self.pidList(bypassed)]
        }
        return args
    }

    public static func fromArguments(_ arguments: [String]) -> CaptureProcessRouting {
        CaptureProcessRouting(muted: pids(after: mutedArgument, in: arguments),
                              bypassed: pids(after: bypassedArgument, in: arguments))
    }

    private static func pidList(_ pids: Set<Int32>) -> String {
        pids.sorted().map(String.init).joined(separator: ",")
    }

    private static func pids(after flag: String, in arguments: [String]) -> Set<Int32> {
        guard let index = arguments.firstIndex(of: flag),
              arguments.index(after: index) < arguments.endIndex else { return [] }
        let list = arguments[arguments.index(after: index)]
        return Set(list.split(separator: ",").compactMap { Int32($0) }.filter { $0 > 0 })
    }

    // MARK: Control line

    private enum CodingKeys: String, CodingKey {
        case type
        case muted
        case bypassed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(String.self, forKey: .type) == Self.messageType else {
            throw DecodingError.dataCorruptedError(forKey: .type, in: container,
                                                   debugDescription: "not a processRouting message")
        }
        self.init(muted: Set(try container.decode([Int32].self, forKey: .muted)),
                  bypassed: Set(try container.decode([Int32].self, forKey: .bypassed)))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.messageType, forKey: .type)
        try container.encode(muted.sorted(), forKey: .muted)
        try container.encode(bypassed.sorted(), forKey: .bypassed)
    }

    /// One JSON object followed by a newline.
    public func encodedLine() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0a)
        return data
    }

    /// Decodes one line, with or without its trailing newline. Returns nil
    /// for anything that is not a well-formed routing message, so the helper
    /// can ignore unknown lines from a newer app.
    public static func decodeLine(_ line: Data) -> CaptureProcessRouting? {
        guard !line.isEmpty, line.count <= maxLineBytes else { return nil }
        var trimmed = line
        while let last = trimmed.last, last == 0x0a || last == 0x0d { trimmed.removeLast() }
        return try? JSONDecoder().decode(CaptureProcessRouting.self, from: trimmed)
    }
}

/// Splits a byte stream into newline-terminated lines. A line longer than
/// `maxLineBytes` is dropped whole, up to and including its newline, so one
/// oversized message cannot wedge the reader or grow its buffer unbounded.
public struct CaptureLineSplitter: Sendable {
    public let maxLineBytes: Int
    private var buffer = Data()
    private var discarding = false

    public init(maxLineBytes: Int = CaptureProcessRouting.maxLineBytes) {
        self.maxLineBytes = maxLineBytes
    }

    public mutating func append(_ bytes: Data) -> [Data] {
        var lines: [Data] = []
        for byte in bytes {
            if byte == 0x0a {
                if !discarding { lines.append(buffer) }
                buffer.removeAll(keepingCapacity: true)
                discarding = false
            } else if !discarding {
                buffer.append(byte)
                if buffer.count > maxLineBytes {
                    buffer.removeAll(keepingCapacity: true)
                    discarding = true
                }
            }
        }
        return lines
    }
}
