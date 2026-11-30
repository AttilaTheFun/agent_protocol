import AgentProtocol
import Foundation

/// What a row carries of the harness's log beyond its words and labels
/// (TranscriptEntry's message_id, thinking, tool_use, tool_result and
/// images), and how much of it: enough for a driver to build its rows as it
/// would from the log itself, bounded so that a row stays small and a
/// picture goes up in pieces gRPC takes.
public enum TranscriptDetail {
    /// Thinking kept on a row, in characters.
    public static let thinkingLimit = 16_384
    /// A tool's input, as JSON, in UTF-8 bytes.
    public static let inputLimit = 16_384
    /// A tool's result's words kept (ToolResult.text), in characters.
    public static let resultLimit = 4_000
    /// A tool's result's words on its row (`text`), in characters: what a
    /// transcript shows of one (Visor's TranscriptAssembler keeps 400).
    public static let resultRowLimit = 400
    /// A picture's bytes at most: one larger isn't sent, or named.
    public static let imageLimit = 24 * 1024 * 1024
    /// A piece of a picture (ImagePart.data).
    public static let imagePiece = 1024 * 1024
    /// The pictures' bytes kept for connections to come; past this, the
    /// oldest go (a driver has had them).
    public static let imagesKept = 64 * 1024 * 1024
    /// A message of rows at most, roughly (a connection's first rows go up
    /// in several).
    public static let batchLimit = 1024 * 1024

    /// A tool's input as JSON, its strings cut when it is too long.
    public struct Input: Sendable, Equatable {
        public var json: String
        public var shortened: Bool

        public init(json: String, shortened: Bool = false) {
            self.json = json
            self.shortened = shortened
        }

        /// `value` (a JSON object), at most `inputLimit` bytes: whole, else
        /// with each string over 1,024 characters cut to that (then 128),
        /// else `{}`.
        public init(_ value: Any) {
            let whole = TranscriptDetail.encode(value)
            if whole.utf8.count <= TranscriptDetail.inputLimit {
                self.init(json: whole)
                return
            }
            for limit in [1024, 128] {
                let cut = TranscriptDetail.encode(TranscriptDetail.shorten(value, to: limit))
                if cut.utf8.count <= TranscriptDetail.inputLimit {
                    self.init(json: cut, shortened: true)
                    return
                }
            }
            self.init(json: "{}", shortened: true)
        }
    }

    /// A picture the harness gave: its bytes and their type.
    public struct Picture: Sendable, Equatable {
        public var data: Data
        public var mediaType: String

        public init(data: Data, mediaType: String) {
            self.data = data
            self.mediaType = mediaType
        }

        /// From base64 (Claude's image block's source, MCP's image
        /// content); nil when it isn't bytes, or is too large to send.
        public init?(base64: String, mediaType: String?) {
            guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty,
                  data.count <= TranscriptDetail.imageLimit else { return nil }
            self.init(data: data, mediaType: mediaType ?? "image/png")
        }
    }

    /// What a tool call returned, as the harness said it.
    public struct Output: Sendable, Equatable {
        /// The row's id.
        public var id: String
        public var toolUseID: String
        public var text: String
        public var isError: Bool
        public var pictures: [Picture]

        public init(id: String, toolUseID: String, text: String, isError: Bool, pictures: [Picture] = []) {
            self.id = id
            self.toolUseID = toolUseID
            self.text = text
            self.isError = isError
            self.pictures = pictures
        }
    }

    /// Thinking as a row keeps it: at most `thinkingLimit` characters.
    static func thinking(_ text: String) -> String {
        text.count > thinkingLimit ? String(text.prefix(thinkingLimit)) : text
    }

    /// `output` as its row: ROLE_TOOL, "tool_result", its first words as
    /// the row's text, and its pictures by reference (named `name`, the
    /// file a Read call read, when it was one).
    static func row(_ output: Output, name: String) -> AgentProtocol_V1_TranscriptEntry {
        var row = AgentProtocol_V1_TranscriptEntry()
        row.id = output.id
        row.role = .tool
        row.toolName = "tool_result"
        row.text = String(output.text.prefix(resultRowLimit))
        var result = AgentProtocol_V1_ToolResult()
        result.toolUseID = output.toolUseID
        result.text = String(output.text.prefix(resultLimit))
        result.isError = output.isError
        result.truncated = output.text.count > resultLimit
        result.size = Int64(output.text.utf8.count)
        row.toolResult = result
        row.images = output.pictures.map { reference($0, name: name) }
        return row
    }

    /// A picture's reference: its digest, type, size and name.
    static func reference(_ picture: Picture, name: String) -> AgentProtocol_V1_ImageReference {
        var reference = AgentProtocol_V1_ImageReference()
        reference.digest = SHA256.hex(picture.data)
        reference.mediaType = picture.mediaType
        reference.size = Int64(picture.data.count)
        reference.name = name
        return reference
    }

    /// A picture's pieces, as ImagePart messages: at most `imagePiece`
    /// bytes each, in order.
    static func parts(_ picture: Picture, reference: AgentProtocol_V1_ImageReference) -> [AgentProtocol_V1_ImagePart] {
        stride(from: 0, to: max(picture.data.count, 1), by: imagePiece).map { offset in
            var part = AgentProtocol_V1_ImagePart()
            part.digest = reference.digest
            part.mediaType = reference.mediaType
            part.size = reference.size
            part.name = reference.name
            part.offset = Int64(offset)
            part.data = picture.data.subdata(in: offset..<min(offset + imagePiece, picture.data.count))
            return part
        }
    }

    /// The words and pictures of a tool's result's content, as Claude Code
    /// writes it: a string, or blocks (text, and images in base64).
    static func content(_ value: Any?) -> (text: String, pictures: [Picture]) {
        if let text = value as? String { return (text, []) }
        guard let parts = value as? [[String: Any]] else { return ("", []) }
        let text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        let pictures = parts.compactMap { part -> Picture? in
            guard part["type"] as? String == "image", let source = part["source"] as? [String: Any],
                  let data = source["data"] as? String else { return nil }
            return Picture(base64: data, mediaType: source["media_type"] as? String)
        }
        return (text, pictures)
    }

    static func encode(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// `value` with each string longer than `limit` characters cut to it,
    /// ending "…".
    static func shorten(_ value: Any, to limit: Int) -> Any {
        if let text = value as? String { return text.count > limit ? String(text.prefix(limit)) + "…" : text }
        if let object = value as? [String: Any] { return object.mapValues { shorten($0, to: limit) } }
        if let array = value as? [Any] { return array.map { shorten($0, to: limit) } }
        return value
    }
}

/// SHA-256 (FIPS 180-4): a picture's digest, which names it.
enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    /// The digest as 64 lowercase hex digits.
    static func hex(_ data: Data) -> String {
        hash(data).map { String(format: "%02x", $0) }.joined()
    }

    static func hash(_ data: Data) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var message = [UInt8](data)
        let length = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { message.append(UInt8(truncatingIfNeeded: length >> UInt64(shift))) }
        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let at = chunk + 4 * i
                w[i] = UInt32(message[at]) << 24 | UInt32(message[at + 1]) << 16 | UInt32(message[at + 2]) << 8 | UInt32(message[at + 3])
            }
            for i in 16..<64 {
                let s0 = rotate(w[i - 15], 7) ^ rotate(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotate(w[i - 2], 17) ^ rotate(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let s1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
                let choice = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ choice &+ k[i] &+ w[i]
                let s0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ majority
                (hh, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
            }
            for (i, value) in [a, b, c, d, e, f, g, hh].enumerated() { h[i] = h[i] &+ value }
        }
        return h.flatMap { word in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> UInt32($0)) } }
    }

    private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }
}
