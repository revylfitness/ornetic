import Foundation

/// The one-time code Codex showed, for the login window to show you.
///
/// It is never stored and never copied anywhere else. It has no text of its own: asking for its description, or
/// looking inside it, gives nothing away. Only `shown()` hands the characters out.
public struct AccountLoginCode: Sendable, Equatable {
    private let characters: [UInt8]

    fileprivate init(_ characters: [UInt8]) { self.characters = characters }

    /// The code's characters, for the login window's own line and nothing else.
    public func shown() -> String { String(decoding: characters, as: UTF8.self) }
}

extension AccountLoginCode: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "(not shown)" }
    public var debugDescription: String { "(not shown)" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: nil) }
}

/// Reads what Codex writes while it waits for a login, and accepts only the code step that was recorded.
///
/// The bytes come in as they arrive, in pieces of any size. What is accepted, in order:
///
/// 1. Lines from before the address line, each one a recorded line, in the recorded order. Some may be missing.
/// 2. The address line, exactly.
/// 3. As the next three lines that aren't empty: the instruction line, one code line, the closing line.
///
/// The code is given out only once the closing line has arrived. Colour codes are taken out before a line is
/// compared; any other control byte, any other text, a line or a whole that is too long, or a block that takes
/// more than ten seconds from its first line to its last, refuses the lot. After the block, whatever else Codex
/// writes is thrown away, except a second address or a second code line, which refuses too.
///
/// Nothing here opens anything. The browser window opens on `address`, Ornetic's own constant, never on bytes
/// that came from the CLI.
public struct AccountLoginPrompt: Sendable {
    /// What Codex showed when the code step was recorded, with the colour codes taken out.
    public struct Recorded: Hashable, Sendable {
        /// The lines before the address line.
        public var before: [String]
        /// The whole address line, with what it starts with.
        public var address: String
        public var instruction: String
        /// What the code line starts with, before the code.
        public var codeStart: String
        public var closing: String

        public init(before: [String], address: String, instruction: String, codeStart: String, closing: String) {
            self.before = before
            self.address = address
            self.instruction = instruction
            self.codeStart = codeStart
            self.closing = closing
        }

        /// Codex 0.172.0, as recorded on 2026-12-17 and as its source at `rust-v0.172.0` builds it. The wording is
        /// Codex's own and is only ever compared, never shown.
        public static let codex_0_172_0 = Recorded(
            before: [
                "",
                "Welcome to Codex [v0.172.0]",
                "OpenAI's command-line coding agent",
                "",
                "Follow these steps to sign in with ChatGPT using device code authorization:",
                "",
                "1. Open this link in your browser and sign in to your account",
            ],
            address: "   " + AccountLoginPrompt.address,
            instruction: "2. Enter this one-time code (expires in 15 minutes)",
            codeStart: "   ",
            closing: "Continue only if you started this login in Codex. If a website or another person gave you this code, cancel.")
    }

    /// Where the code is entered. Ornetic's own constant.
    public static let address = "https://auth.openai.com/codex/device"

    public static let lineBytes = 4096
    public static let totalBytes = 65_536
    public static let coloursPerLine = 64
    public static let colourBytes = 16
    public static let codeLength = 16
    public static let beforeLines = 8
    public static let beforeBytes = 4096
    public static let blockSeconds: TimeInterval = 10
    /// After the block: a line that has stood this long without ending is read as it stands.
    public static let quietSeconds: TimeInterval = 1
    /// What you are told when Codex writes anything but the recorded code step.
    public static let refusal = AccountLoginFailure.unknownStep

    public enum Step: Sendable, Equatable {
        /// Nothing to act on yet.
        case more
        /// The closing line has just arrived. Given once.
        case accepted(AccountLoginCode)
        /// Not the recorded code step. Every later call answers the same.
        case refused
    }

    private enum Phase: Sendable {
        /// `next` is the first recorded line that hasn't been matched yet.
        case before(next: Int, lines: Int, bytes: Int)
        /// `expect` counts the block's lines that have arrived: instruction, code, closing.
        case block(expect: Int, started: TimeInterval)
        case accepted
        case refused
    }

    private let before: [[UInt8]]
    private let addressLine: [UInt8]
    private let instruction: [UInt8]
    private let codeStart: [UInt8]
    private let closing: [UInt8]

    private var phase: Phase = .before(next: 0, lines: 0, bytes: 0)
    /// The line that hasn't ended yet.
    private var line: [UInt8] = []
    private var total = 0
    /// The code line, held back until the closing line arrives.
    private var held: [UInt8] = []
    private var code: AccountLoginCode?
    /// After the block: a line too long to be an address or a code line is being thrown away.
    private var skipping = false
    /// After the block: the last bytes read, as many as the address is long.
    private var recent: [UInt8] = []
    /// After the block: how many characters the accepted code has, and since when the unended line has stood.
    private var codeCount = 0
    private var stoodSince: TimeInterval?

    public init(_ recorded: Recorded) {
        before = recorded.before.map { Array($0.utf8) }
        addressLine = Array(recorded.address.utf8)
        instruction = Array(recorded.instruction.utf8)
        codeStart = Array(recorded.codeStart.utf8)
        closing = Array(recorded.closing.utf8)
    }

    /// True once the closing line has arrived and nothing has refused since.
    public var isComplete: Bool { if case .accepted = phase { true } else { false } }

    public var isRefused: Bool { if case .refused = phase { true } else { false } }

    /// The accepted code, for as long as nothing refuses.
    public var accepted: AccountLoginCode? { isComplete ? code : nil }

    /// When the block must be complete, on the caller's clock. Nil outside the block.
    public var deadline: TimeInterval? {
        if case .block(_, let started) = phase { started + Self.blockSeconds } else { nil }
    }

    /// Bytes from Codex's standard output, with the time they arrived on a clock that only goes forward.
    public mutating func read(_ bytes: some Sequence<UInt8>, at now: TimeInterval) -> Step {
        if case .refused = phase { return .refused }
        if time(now) == .refused { return .refused }
        var step = Step.more
        for byte in bytes {
            if case .accepted = phase {
                if after(byte) { return refuse() }
                continue
            }
            total += 1
            guard total <= Self.totalBytes else { return refuse() }
            if byte == 0x0A {
                let ended = line
                line.removeAll(keepingCapacity: true)
                switch take(ended, at: now) {
                case .refused: return refuse()
                case .accepted(let code): step = .accepted(code)
                case .more: break
                }
            } else {
                guard line.count < Self.lineBytes else { return refuse() }
                line.append(byte)
            }
        }
        if case .accepted = phase { stoodSince = line.isEmpty ? nil : now }
        return step
    }

    /// The clock moved on with nothing new to read. Refuses if the block has taken too long, or if a line after
    /// the block has stood unended for a second and is a code line as long as the accepted one.
    public mutating func time(_ now: TimeInterval) -> Step {
        if case .refused = phase { return .refused }
        if case .block(_, let started) = phase, now - started > Self.blockSeconds { return refuse() }
        if case .accepted = phase, let since = stoodSince, !(now - since < Self.quietSeconds),
           let second = codeIn(Self.loose(line)), second.count == codeCount {
            return refuse()
        }
        return .more
    }

    private mutating func refuse() -> Step {
        phase = .refused
        line.removeAll()
        held.removeAll()
        recent.removeAll()
        code = nil
        return .refused
    }

    /// One whole line from before the block has been accepted.
    private mutating func take(_ raw: [UInt8], at now: TimeInterval) -> Step {
        guard let text = Self.plain(raw) else { return .refused }
        switch phase {
        case .before(let next, let lines, let bytes):
            if text == addressLine {
                phase = .block(expect: 0, started: now)
                return .more
            }
            let count = lines + 1, size = bytes + raw.count + 1
            guard count <= min(before.count, Self.beforeLines), size <= Self.beforeBytes, next < before.count,
                  let found = before[next...].firstIndex(of: text) else { return .refused }
            phase = .before(next: found + 1, lines: count, bytes: size)
            return .more
        case .block(let expect, let started):
            guard now - started <= Self.blockSeconds else { return .refused }
            if text.isEmpty { return .more }
            switch expect {
            case 0:
                guard text == instruction else { return .refused }
            case 1:
                guard let found = codeIn(text) else { return .refused }
                held = found
            default:
                guard text == closing, !held.isEmpty else { return .refused }
                let accepted = AccountLoginCode(held)
                codeCount = held.count
                held.removeAll()
                code = accepted
                phase = .accepted
                return .accepted(accepted)
            }
            phase = .block(expect: expect + 1, started: started)
            return .more
        case .accepted, .refused:
            return .refused
        }
    }

    /// One byte from after the block. True if it completes a second address or a second code line.
    private mutating func after(_ byte: UInt8) -> Bool {
        let address = Array(Self.address.utf8)
        recent.append(byte)
        if recent.count > address.count { recent.removeFirst() }
        if recent == address { return true }

        if byte == 0x0A {
            let ended = line, skipped = skipping
            line.removeAll(keepingCapacity: true)
            skipping = false
            if skipped { return false }
            let text = Self.loose(ended)
            return text == addressLine || codeIn(text) != nil
        }
        if skipping { return false }
        if line.count < Self.lineBytes {
            line.append(byte)
        } else {
            line.removeAll(keepingCapacity: true)
            skipping = true
        }
        return false
    }

    /// The code in a code line: what the line starts with, then 1 to 16 characters from A–Z, 0–9 and `-`.
    private func codeIn(_ text: [UInt8]) -> [UInt8]? {
        guard text.starts(with: codeStart) else { return nil }
        let rest = Array(text.dropFirst(codeStart.count))
        guard (1...Self.codeLength).contains(rest.count), rest.allSatisfy({
            (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                || $0 == UInt8(ascii: "-")
        }) else { return nil }
        return rest
    }

    /// A line with its colour codes taken out. Nil if there are too many, one is too long, or the line holds any
    /// other control byte.
    private static func plain(_ raw: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(raw.count)
        var i = 0, colours = 0
        while i < raw.count {
            let byte = raw[i]
            if byte == 0x1B {
                // ESC, "[", digits and ";", then "m": at most 16 bytes in all.
                guard i + 1 < raw.count, raw[i + 1] == UInt8(ascii: "[") else { return nil }
                var j = i + 2
                while j < raw.count, j - i < colourBytes - 1,
                      (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(raw[j]) || raw[j] == UInt8(ascii: ";") {
                    j += 1
                }
                guard j < raw.count, raw[j] == UInt8(ascii: "m") else { return nil }
                colours += 1
                guard colours <= coloursPerLine else { return nil }
                i = j + 1
            } else if byte < 0x20 || byte == 0x7F {
                return nil
            } else {
                out.append(byte)
                i += 1
            }
        }
        return out
    }
}

extension AccountLoginPrompt {
    /// A line from after the block with every control byte and every escape sequence dropped, however many
    /// there are. It serves only to notice a second address or code line; nothing is ever accepted from it.
    fileprivate static func loose(_ raw: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(raw.count)
        var i = 0
        while i < raw.count {
            let byte = raw[i]
            i += 1
            if byte == 0x1B, i < raw.count, raw[i] == UInt8(ascii: "[") {
                // ESC, "[", then everything up to and with the byte that ends the sequence.
                i += 1
                while i < raw.count, !(0x40...0x7E).contains(raw[i]) { i += 1 }
                i += 1
            } else if byte >= 0x20, byte != 0x7F {
                out.append(byte)
            }
        }
        return out
    }
}

extension AccountLoginPrompt: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "(not shown)" }
    public var debugDescription: String { "(not shown)" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: nil) }
}
