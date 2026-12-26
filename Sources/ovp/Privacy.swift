import Foundation
import AppKit
import CoreGraphics
import ImageIO

// MARK: - Privacy config schema (ovp.privacy/1)

struct PrivacyRule: Codable, Equatable {
    var id: String
    var app: String?
    var bundle: String?
    var rect: [Int]?
    var pattern: String?

    enum CodingKeys: String, CodingKey {
        case id, app, bundle, rect, pattern
    }

    init(id: String, app: String? = nil, bundle: String? = nil, rect: [Int]? = nil, pattern: String? = nil) {
        self.id = id
        self.app = app
        self.bundle = bundle
        self.rect = rect
        self.pattern = pattern
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        bundle = try c.decodeIfPresent(String.self, forKey: .bundle)
        rect = try c.decodeIfPresent([Int].self, forKey: .rect)
        pattern = try c.decodeIfPresent(String.self, forKey: .pattern)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(app, forKey: .app)
        try c.encode(bundle, forKey: .bundle)
        try c.encode(rect, forKey: .rect)
        try c.encode(pattern, forKey: .pattern)
    }
}

struct PrivacyConfig: Codable {
    var schema: String = "ovp.privacy/1"
    var rules: [PrivacyRule] = []

    static var configURL: URL {
        if let override = ProcessInfo.processInfo.environment["OVP_PRIVACY_CONFIG"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ovp/privacy.json")
    }

    static func load(from url: URL = configURL) -> PrivacyConfig {
        guard let data = FileManager.default.contents(atPath: url.path),
              let cfg = try? JSONDecoder().decode(PrivacyConfig.self, from: data) else {
            return PrivacyConfig()
        }
        return cfg
    }

    func save(to url: URL = PrivacyConfig.configURL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try jsonEncoder(pretty: true).encode(self)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Redaction stats & engine

struct RedactionStats: Equatable {
    var redactedRegions: Int = 0
    var redactedItems: Int = 0
    var redactedText: Int = 0

    var hasRedaction: Bool {
        redactedRegions > 0 || redactedItems > 0 || redactedText > 0
    }
}

enum PrivacyRedactor {

    static let builtinPatternKinds: Set<String> = ["card", "id", "phone", "email", "token", "password", "all"]

    private static let compiledBuiltins: [(name: String, regex: NSRegularExpression, replacement: String)] = {
        let specs: [(String, String, String)] = [
            (
                "token",
                "(?<![A-Za-z0-9_-])(?:sk-[A-Za-z0-9_-]{8,}|gh[pous]_[A-Za-z0-9_]{8,}|github_pat_[A-Za-z0-9_]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35})(?![A-Za-z0-9_-])",
                "[redacted:token]"
            ),
            (
                "password",
                "(?i)\\b(?:password|passwd|pwd)\\s*[:=]\\s*(\"[^\"]*\"|'[^']*'|[^\\s,;]+)",
                "[redacted:password]"
            ),
            (
                "email",
                "(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}(?![A-Za-z0-9._%+-])",
                "[redacted:email]"
            ),
            (
                "id",
                "(?<!\\d)[1-9]\\d{5}(?:19|20)\\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\\d|3[01])\\d{3}[\\dXx](?![\\dA-Za-z])",
                "[redacted:id]"
            ),
            (
                "card",
                "(?<!\\d)(?:(?:\\d{4}[ -]){3}\\d{3,4}(?:[ -]\\d{1,3})?|3[47]\\d{2}[ -]\\d{6}[ -]\\d{5}|(?:4\\d{12}(?:\\d{3})?|5[1-5]\\d{14}|62\\d{14,17}|3[47]\\d{13}|6(?:011|5\\d{2})\\d{12})|\\d{16,19})(?!\\d)",
                "[redacted:card]"
            ),
            (
                "phone",
                "(?<!\\d)(?:\\+?86[ -]?)?1[3-9]\\d(?:[ -]?\\d{4}){2}(?!\\d)",
                "[redacted:phone]"
            ),
        ]
        return specs.compactMap { name, pattern, replacement in
            guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return (name, re, replacement)
        }
    }()

    /// Case-insensitive wildcard match supporting `*` (0+ chars) and `?` (1 char).
    static func globMatch(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern.lowercased())
        let t = Array(text.lowercased())
        var pi = 0, ti = 0
        var starIdx = -1
        var matchIdx = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                pi += 1
                ti += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = ti
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    static func rectsIntersect(_ a: [Int], _ b: [Int]) -> Bool {
        guard a.count == 4, b.count == 4, a[2] > 0, a[3] > 0, b[2] > 0, b[3] > 0 else { return false }
        return a[0] < b[0] + b[2] &&
               a[0] + a[2] > b[0] &&
               a[1] < b[1] + b[3] &&
               a[1] + a[3] > b[1]
    }

    /// Hardcoded: AXSecureTextField values are never emitted, regardless of config or flags.
    @discardableResult
    static func stripSecureFields(_ ui: inout [UIElement]) -> Int {
        var stripped = 0
        for i in ui.indices {
            if ui[i].role == "AXSecureTextField" || ui[i].type == "secure_text_field" {
                if ui[i].value != nil {
                    ui[i].value = nil
                    stripped += 1
                }
            }
        }
        return stripped
    }

    static func redactTextPatterns(_ input: String, extraPatterns: [String] = []) -> (text: String, count: Int) {
        var out = input
        var total = 0

        for entry in compiledBuiltins {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            let matches = entry.regex.numberOfMatches(in: out, options: [], range: range)
            if matches > 0 {
                out = entry.regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: entry.replacement)
                total += matches
            }
        }

        for pat in extraPatterns where !pat.isEmpty {
            guard let re = try? NSRegularExpression(pattern: pat, options: []) else { continue }
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            let matches = re.numberOfMatches(in: out, options: [], range: range)
            if matches > 0 {
                out = re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "[redacted:pattern]")
                total += matches
            }
        }

        return (out, total)
    }

    static func ruleMatchesApp(_ rule: PrivacyRule, app: String?, bundle: String?) -> Bool {
        if rule.app == nil && rule.bundle == nil { return false }
        if let ra = rule.app, !ra.isEmpty, let a = app, !a.isEmpty, globMatch(ra, a) {
            return true
        }
        if let rb = rule.bundle, !rb.isEmpty, let b = bundle, !b.isEmpty, globMatch(rb, b) {
            return true
        }
        return false
    }

    static func apply(
        config: PrivacyConfig,
        target: InspectTarget,
        windows: [WindowInfo],
        windowBundles: [Int: String],
        frontApp: String?,
        frontBundle: String?,
        mainScreen: ScreenInfo,
        frameScreen: ScreenInfo,
        imageWidth: Int,
        imageHeight: Int,
        text: inout [TextItem],
        ui: inout [UIElement],
        focused: inout FocusedInfo?,
        dialogs: inout [[Int]],
        windowTitle: inout String?
    ) -> RedactionStats {
        var stats = RedactionStats()
        stats.redactedText += stripSecureFields(&ui)

        var hiddenRects: [[Int]] = []
        var hideFrontAX = false
        var extraPatterns: [String] = []

        func ruleAppliesToAnyWindow(_ rule: PrivacyRule) -> Bool {
            if ruleMatchesApp(rule, app: frontApp, bundle: frontBundle) { return true }
            return windows.contains { ruleMatchesApp(rule, app: $0.app, bundle: windowBundles[$0.id]) }
        }

        for rule in config.rules {
            if let pat = rule.pattern, !pat.isEmpty {
                let isGlobal = (rule.app == nil && rule.bundle == nil)
                if !builtinPatternKinds.contains(pat.lowercased()), (isGlobal || ruleAppliesToAnyWindow(rule)) {
                    extraPatterns.append(pat)
                }
            }

            if let rect = rule.rect, rect.count == 4, rect[2] > 0, rect[3] > 0 {
                let isGlobal = (rule.app == nil && rule.bundle == nil)
                let applies = isGlobal || ruleAppliesToAnyWindow(rule)
                if applies {
                    let frameRect: [Int]
                    if case .window = target {
                        let dx = Int(((frameScreen.originX - mainScreen.originX) * frameScreen.scale).rounded())
                        let dy = Int(((frameScreen.originY - mainScreen.originY) * frameScreen.scale).rounded())
                        frameRect = [rect[0] - dx, rect[1] - dy, rect[2], rect[3]]
                    } else {
                        frameRect = rect
                    }
                    hiddenRects.append(frameRect)
                    stats.redactedRegions += 1
                }
            } else if rule.app != nil || rule.bundle != nil, rule.pattern == nil {
                switch target {
                case .window:
                    if ruleAppliesToAnyWindow(rule) {
                        hiddenRects.append([0, 0, imageWidth, imageHeight])
                        stats.redactedRegions += 1
                        hideFrontAX = true
                        windowTitle = nil
                    }
                case .screen:
                    let matchedWindows = windows.filter { ruleMatchesApp(rule, app: $0.app, bundle: windowBundles[$0.id]) }
                    for w in matchedWindows {
                        if let b = w.bounds_px, b.count == 4, b[2] > 0, b[3] > 0 {
                            hiddenRects.append(b)
                            stats.redactedRegions += 1
                        }
                    }
                    if ruleMatchesApp(rule, app: frontApp, bundle: frontBundle) {
                        hideFrontAX = true
                        windowTitle = nil
                        if matchedWindows.isEmpty {
                            hiddenRects.append([0, 0, imageWidth, imageHeight])
                            stats.redactedRegions += 1
                        }
                    }
                case .file:
                    break
                }
            }
        }

        // Drop text items intersecting hidden rects
        if !hiddenRects.isEmpty {
            let before = text.count
            text.removeAll { item in hiddenRects.contains { rectsIntersect(item.bbox, $0) } }
            stats.redactedItems += (before - text.count)
        }

        // Drop UI elements / focused / dialogs
        if hideFrontAX {
            stats.redactedItems += ui.count
            ui.removeAll()
            focused = nil
        } else if !hiddenRects.isEmpty {
            let before = ui.count
            ui.removeAll { el in hiddenRects.contains { rectsIntersect(el.bbox, $0) } }
            stats.redactedItems += (before - ui.count)
            if let fb = focused?.bbox, hiddenRects.contains(where: { rectsIntersect(fb, $0) }) {
                focused = nil
            }
        }

        if !hiddenRects.isEmpty {
            dialogs.removeAll { d in hiddenRects.contains { rectsIntersect(d, $0) } }
        }

        // Regex pattern redaction on remaining text and UI values
        for i in text.indices {
            let (redacted, count) = redactTextPatterns(text[i].text, extraPatterns: extraPatterns)
            if count > 0 {
                text[i].text = redacted
                stats.redactedText += count
            }
        }
        for i in ui.indices {
            if let v = ui[i].value {
                let (redacted, count) = redactTextPatterns(v, extraPatterns: extraPatterns)
                if count > 0 {
                    ui[i].value = redacted
                    stats.redactedText += count
                }
            }
        }

        return stats
    }
}

// MARK: - CLI: ovp privacy

private func writeOut(_ s: String) {
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

private func writeErr(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

private func parseRect(_ s: String) -> [Int]? {
    let parts = s.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return nil }
    return parts
}

private func makeRuleID() -> String {
    "r-\(shortHash(sha256Hex(UUID().uuidString)).prefix(8))"
}

private func formatRule(_ r: PrivacyRule) -> String {
    var parts: [String] = ["id=\(r.id)"]
    if let a = r.app { parts.append("app=\(a)") }
    if let b = r.bundle { parts.append("bundle=\(b)") }
    if let rect = r.rect { parts.append("rect=[\(rect.map(String.init).joined(separator: ","))]") }
    if let p = r.pattern { parts.append("pattern=\(p)") }
    return parts.joined(separator: " ")
}

private func estimatePickRect(cropPath: String, preShotPath: String?, screen: ScreenInfo) -> [Int]? {
    guard let cropData = FileManager.default.contents(atPath: cropPath),
          let cropSrc = CGImageSourceCreateWithData(cropData as CFData, nil),
          let cropCG = CGImageSourceCreateImageAtIndex(cropSrc, 0, nil) else {
        return nil
    }
    let w = cropCG.width
    let h = cropCG.height
    let screenW = Int((screen.ptWidth * screen.scale).rounded())
    let screenH = Int((screen.ptHeight * screen.scale).rounded())

    // Convert current mouse location (Cocoa bottom-left pt) to top-left screen px
    let loc = NSEvent.mouseLocation
    let mx = Int(((Double(loc.x) - screen.originX) * screen.scale).rounded())
    let my = Int(((screen.ptHeight - (Double(loc.y) - screen.originY)) * screen.scale).rounded())

    func clamp(_ x: Int, _ y: Int) -> (Int, Int) {
        (max(0, min(screenW - w, x)), max(0, min(screenH - h, y)))
    }

    let candidates: [(Int, Int)] = [
        clamp(mx - w, my - h),
        clamp(mx, my - h),
        clamp(mx - w, my),
        clamp(mx, my),
    ]

    guard let prePath = preShotPath,
          let preData = FileManager.default.contents(atPath: prePath),
          let preSrc = CGImageSourceCreateWithData(preData as CFData, nil),
          let preCG = CGImageSourceCreateImageAtIndex(preSrc, 0, nil),
          let preBmp = makeBitmap(preCG),
          let cropBmp = makeBitmap(cropCG) else {
        let (x, y) = candidates[0]
        return [x, y, w, h]
    }

    var best = candidates[0]
    var bestDiff = Double.greatestFiniteMagnitude
    let stepX = max(1, w / 24)
    let stepY = max(1, h / 24)

    for (cx, cy) in candidates {
        var diff = 0.0
        var samples = 0
        var sy = 0
        while sy < h {
            var sx = 0
            while sx < w {
                let px = cx + sx
                let py = cy + sy
                if px >= 0 && px < preBmp.width && py >= 0 && py < preBmp.height {
                    diff += abs(preBmp.luminance(px, py) - cropBmp.luminance(sx, sy))
                    samples += 1
                }
                sx += stepX
            }
            sy += stepY
        }
        let avg = samples > 0 ? diff / Double(samples) : Double.greatestFiniteMagnitude
        if avg < bestDiff {
            bestDiff = avg
            best = (cx, cy)
        }
    }
    return [best.0, best.1, w, h]
}

func handlePrivacyCLI(_ args: [String]) {
    let sub = args.first ?? "list"
    let rest = Array(args.dropFirst())
    let url = PrivacyConfig.configURL

    switch sub {
    case "list":
        let cfg = PrivacyConfig.load(from: url)
        if rest.contains("--json") {
            writeOut(encodeJSON(cfg, pretty: true))
            return
        }
        writeOut("config: \(url.path) (schema=\(cfg.schema), rules=\(cfg.rules.count))")
        if cfg.rules.isEmpty {
            writeOut("  (no rules configured)")
        } else {
            for (idx, r) in cfg.rules.enumerated() {
                writeOut("  [\(idx)] \(formatRule(r))")
            }
        }
        writeOut("built-in patterns: card, id, phone, email, token, password (always active unless --privacy off)")
        writeOut("hardcoded: AXSecureTextField value is never emitted")

    case "add":
        var app: String? = nil
        var bundle: String? = nil
        var rect: [Int]? = nil
        var pattern: String? = nil
        var i = 0
        while i < rest.count {
            switch rest[i] {
            case "--app":
                i += 1
                if i < rest.count { app = rest[i] }
            case "--bundle":
                i += 1
                if i < rest.count { bundle = rest[i] }
            case "--rect":
                i += 1
                guard i < rest.count, let r = parseRect(rest[i]) else {
                    writeErr("ovp privacy add: --rect must be x,y,w,h with positive w and h")
                    exit(2)
                }
                rect = r
            case "--pattern":
                i += 1
                if i < rest.count { pattern = rest[i] }
            default:
                writeErr("ovp privacy add: unknown flag '\(rest[i])'")
                exit(2)
            }
            i += 1
        }
        guard app != nil || bundle != nil || rect != nil || pattern != nil else {
            writeErr("usage: ovp privacy add [--app <name>] [--bundle <id>] [--rect x,y,w,h] [--pattern <kind>]")
            exit(2)
        }
        var cfg = PrivacyConfig.load(from: url)
        let rule = PrivacyRule(id: makeRuleID(), app: app, bundle: bundle, rect: rect, pattern: pattern)
        cfg.rules.append(rule)
        do {
            try cfg.save(to: url)
            writeOut("added [\(cfg.rules.count - 1)] \(formatRule(rule))")
        } catch {
            writeErr("ovp privacy add: failed to write \(url.path): \(error)")
            exit(1)
        }

    case "remove":
        guard let target = rest.first else {
            writeErr("usage: ovp privacy remove <index|id>")
            exit(2)
        }
        var cfg = PrivacyConfig.load(from: url)
        let idx: Int?
        if let n = Int(target), n >= 0 && n < cfg.rules.count {
            idx = n
        } else {
            idx = cfg.rules.firstIndex { $0.id == target }
        }
        guard let i = idx else {
            writeErr("ovp privacy remove: no rule at '\(target)' (have \(cfg.rules.count))")
            exit(1)
        }
        let removed = cfg.rules.remove(at: i)
        do {
            try cfg.save(to: url)
            writeOut("removed [\(i)] \(formatRule(removed))")
        } catch {
            writeErr("ovp privacy remove: failed to write \(url.path): \(error)")
            exit(1)
        }

    case "pick":
        var app: String? = nil
        var bundle: String? = nil
        var i = 0
        while i < rest.count {
            switch rest[i] {
            case "--app":
                i += 1
                if i < rest.count { app = rest[i] }
            case "--bundle":
                i += 1
                if i < rest.count { bundle = rest[i] }
            default:
                writeErr("ovp privacy pick: unknown flag '\(rest[i])'")
                exit(2)
            }
            i += 1
        }
        let tmpDir = cacheRoot().appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let prePath = tmpDir.appendingPathComponent("pick-pre-\(UUID().uuidString).png").path
        let cropPath = tmpDir.appendingPathComponent("pick-crop-\(UUID().uuidString).png").path
        defer {
            try? FileManager.default.removeItem(atPath: prePath)
            try? FileManager.default.removeItem(atPath: cropPath)
        }

        let preRC = runProcess("/usr/sbin/screencapture", ["-x", "-o", prePath])
        let cropRC = runProcess("/usr/sbin/screencapture", ["-i", "-x", cropPath])
        guard cropRC == 0, FileManager.default.fileExists(atPath: cropPath) else {
            writeErr("ovp privacy pick: cancelled or screencapture -i failed (rc=\(cropRC)). Tip: use `ovp privacy add --app <name> --rect x,y,w,h`.")
            exit(1)
        }
        let screen = mainScreenInfo()
        guard let rect = estimatePickRect(cropPath: cropPath, preShotPath: preRC == 0 ? prePath : nil, screen: screen) else {
            writeErr("ovp privacy pick: could not read captured region. Tip: use `ovp privacy add --app <name> --rect x,y,w,h`.")
            exit(1)
        }
        var cfg = PrivacyConfig.load(from: url)
        let rule = PrivacyRule(id: makeRuleID(), app: app, bundle: bundle, rect: rect, pattern: nil)
        cfg.rules.append(rule)
        do {
            try cfg.save(to: url)
            writeOut("added [\(cfg.rules.count - 1)] \(formatRule(rule))")
        } catch {
            writeErr("ovp privacy pick: failed to write \(url.path): \(error)")
            exit(1)
        }

    default:
        writeErr("usage: ovp privacy list|add|remove|pick")
        exit(2)
    }
}
