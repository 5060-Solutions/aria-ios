import Foundation

/// What the apps tell the PBX (and, once the core carries them, the push
/// gateway) about the device: a model a person would recognize and the app's
/// version. Company administrators see this label, so it is never the
/// user-assigned device name, only a marketing name from the table below or the
/// bare family word.
public enum DeviceReport {
    public enum Family: Equatable, Sendable {
        case iPhone, iPad, appleWatch

        public var word: String {
            switch self {
            case .iPhone: return "iPhone"
            case .iPad: return "iPad"
            case .appleWatch: return "Apple Watch"
            }
        }

        /// The family of a machine identifier ("iPhone17,1", "Watch7,5").
        public static func of(machine: String) -> Family? {
            if machine.hasPrefix("iPhone") { return .iPhone }
            if machine.hasPrefix("iPad") { return .iPad }
            if machine.hasPrefix("Watch") { return .appleWatch }
            return nil
        }
    }

    /// The longest label either server accepts.
    public static let maxLength = 64

    private static let forbidden: Set<Character> = ["(", ")", ";", ","]

    /// A label the gateway and the PBX accept: every character outside
    /// printable ASCII (0x20-0x7E) or in `( ) ; ,` becomes a space, runs of
    /// spaces collapse, the result is trimmed and cut to 64 characters.
    /// Nil when nothing is left, so the field is omitted.
    public static func sanitize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var out = ""
        var lastWasSpace = true // drops leading spaces
        for scalar in raw.unicodeScalars {
            let allowed = scalar.value >= 0x20 && scalar.value <= 0x7E
                && !forbidden.contains(Character(scalar))
            let ch: Character = allowed ? Character(scalar) : " "
            if ch == " " {
                if lastWasSpace { continue }
                lastWasSpace = true
            } else {
                lastWasSpace = false
            }
            out.append(ch)
        }
        var trimmed = String(out.prefix(maxLength))
        while trimmed.hasSuffix(" ") { trimmed.removeLast() }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The label for a machine identifier: its marketing name when the table
    /// has it, else the family word alone ("iPhone", never "iPhone17,1").
    /// Nil only for an identifier of no Apple family we know (a Mac, a
    /// simulator host).
    public static func model(machine: String) -> String? {
        if let name = marketingNames[machine] { return sanitize(name) }
        return Family.of(machine: machine)?.word
    }

    /// The running device's label. In the simulator the host's identifier is
    /// useless, so the simulated model's is read from the environment.
    public static func currentModel(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        machine: String = machineIdentifier(),
        fallback: Family
    ) -> String {
        let identifier = environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
        return model(machine: identifier) ?? fallback.word
    }

    /// `CFBundleShortVersionString`, sanitized; nil when absent or empty.
    public static func appVersion(bundle: Bundle = .main) -> String? {
        sanitize(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    }

    /// The `utsname` machine string.
    public static func machineIdentifier() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Machine identifier to marketing name. Names and identifiers come from
    /// Xcode's own simulator device-type list (`xcrun simctl list devicetypes`,
    /// model identifiers), plus the Wi-Fi/cellular sibling identifiers of
    /// iPads and watches whose pairing is long established. Parentheses are
    /// not allowed in the label, so "iPad Pro 11-inch (M4)" is written
    /// "iPad Pro 11-inch M4". An identifier not listed falls back to the
    /// family word.
    static let marketingNames: [String: String] = [
        // iPhone
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE 2",
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE 3",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro",
        "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17",
        "iPhone18,4": "iPhone Air",
        "iPhone18,5": "iPhone 17e",
        "iPhone19,2": "iPhone 18 Pro",
        "iPhone19,3": "iPhone 18 Pro Max",
        // iPad
        "iPad16,3": "iPad Pro 11-inch M4", "iPad16,4": "iPad Pro 11-inch M4",
        "iPad16,5": "iPad Pro 13-inch M4", "iPad16,6": "iPad Pro 13-inch M4",
        "iPad17,2": "iPad Pro 11-inch M5",
        "iPad17,4": "iPad Pro 13-inch M5",
        "iPad14,8": "iPad Air 11-inch M2", "iPad14,9": "iPad Air 11-inch M2",
        "iPad14,10": "iPad Air 13-inch M2", "iPad14,11": "iPad Air 13-inch M2",
        "iPad15,3": "iPad Air 11-inch M3", "iPad15,4": "iPad Air 11-inch M3",
        "iPad15,5": "iPad Air 13-inch M3", "iPad15,6": "iPad Air 13-inch M3",
        "iPad16,9": "iPad Air 11-inch M4",
        "iPad16,11": "iPad Air 13-inch M4",
        "iPad13,16": "iPad Air 5", "iPad13,17": "iPad Air 5",
        "iPad13,1": "iPad Air 4", "iPad13,2": "iPad Air 4",
        "iPad14,1": "iPad mini 6", "iPad14,2": "iPad mini 6",
        "iPad16,1": "iPad mini A17 Pro", "iPad16,2": "iPad mini A17 Pro",
        "iPad19,2": "iPad mini A20 Pro",
        "iPad15,7": "iPad A16", "iPad15,8": "iPad A16",
        "iPad13,18": "iPad 10th generation", "iPad13,19": "iPad 10th generation",
        "iPad12,1": "iPad 9th generation", "iPad12,2": "iPad 9th generation",
        // Apple Watch
        "Watch6,1": "Apple Watch Series 6", "Watch6,2": "Apple Watch Series 6",
        "Watch6,3": "Apple Watch Series 6", "Watch6,4": "Apple Watch Series 6",
        "Watch6,6": "Apple Watch Series 7", "Watch6,7": "Apple Watch Series 7",
        "Watch6,8": "Apple Watch Series 7", "Watch6,9": "Apple Watch Series 7",
        "Watch6,10": "Apple Watch SE 2", "Watch6,11": "Apple Watch SE 2",
        "Watch6,12": "Apple Watch SE 2", "Watch6,13": "Apple Watch SE 2",
        "Watch6,14": "Apple Watch Series 8", "Watch6,15": "Apple Watch Series 8",
        "Watch6,16": "Apple Watch Series 8", "Watch6,17": "Apple Watch Series 8",
        "Watch6,18": "Apple Watch Ultra",
        "Watch7,1": "Apple Watch Series 9", "Watch7,2": "Apple Watch Series 9",
        "Watch7,3": "Apple Watch Series 9", "Watch7,4": "Apple Watch Series 9",
        "Watch7,5": "Apple Watch Ultra 2",
        "Watch7,8": "Apple Watch Series 10", "Watch7,9": "Apple Watch Series 10",
        "Watch7,10": "Apple Watch Series 10", "Watch7,11": "Apple Watch Series 10",
        "Watch7,12": "Apple Watch Ultra 3",
        "Watch7,13": "Apple Watch SE 3", "Watch7,14": "Apple Watch SE 3",
        "Watch7,15": "Apple Watch SE 3", "Watch7,16": "Apple Watch SE 3",
        "Watch7,17": "Apple Watch Series 11", "Watch7,18": "Apple Watch Series 11",
        "Watch8,1": "Apple Watch Ultra 4",
        "Watch8,3": "Apple Watch Series 12", "Watch8,4": "Apple Watch Series 12",
    ]
}
