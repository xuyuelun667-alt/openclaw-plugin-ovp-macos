import Foundation
import CoreFoundation

// MARK: - MCP stdio server (newline-delimited JSON-RPC 2.0)
// stdout MUST carry only compact single-line JSON-RPC messages; all logs go to stderr.

private func mcpLog(_ msg: String) {
    FileHandle.standardError.write(Data(("ovp mcp: " + msg + "\n").utf8))
}

private func mcpWrite(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]) else {
        mcpLog("failed to serialize JSON-RPC response")
        return
    }
    var line = data
    line.append(0x0A)
    FileHandle.standardOutput.write(line)
}

private func mcpResult(id: Any, _ result: Any) {
    mcpWrite(["jsonrpc": "2.0", "id": id, "result": result])
}

private func mcpError(id: Any, code: Int, message: String) {
    mcpWrite(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
}

private func mcpToolText(_ text: String, isError: Bool = false) -> [String: Any] {
    [
        "content": [["type": "text", "text": text]],
        "isError": isError,
    ]
}

// Strict JSON scalar extraction: prevent Foundation from bridging Bool <-> Int.
private func strictInt(_ value: Any?) -> Int? {
    guard let num = value as? NSNumber else { return nil }
    if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
    let d = num.doubleValue
    guard d.isFinite, floor(d) == d, d >= Double(Int.min), d <= Double(Int.max) else { return nil }
    return num.intValue
}

private func strictBool(_ value: Any?) -> Bool? {
    guard let num = value as? NSNumber else { return nil }
    guard CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
    return num.boolValue
}

private func strictIntArray(_ value: Any?) -> [Int]? {
    guard let arr = value as? [Any] else { return nil }
    var out: [Int] = []
    for elem in arr {
        guard let i = strictInt(elem) else { return nil }
        out.append(i)
    }
    return out
}

private let mcpTools: [[String: Any]] = [
    [
        "name": "ovp_inspect",
        "description": "Inspect screen, window, or file into compact Visual State",
        "inputSchema": [
            "type": "object",
            "required": ["target"],
            "additionalProperties": false,
            "properties": [
                "target": ["type": "string", "enum": ["screen", "window", "file"]],
                "window_id": ["type": "integer"],
                "path": ["type": "string"],
                "level": ["type": "string", "enum": ["fast", "normal"]],
                "max_chars": ["type": "integer"],
                "headline_only": ["type": "boolean"],
                "grep": ["type": "string"],
                "region": [
                    "type": "array",
                    "items": ["type": "integer"],
                    "minItems": 4,
                    "maxItems": 4,
                ],
            ],
        ],
    ],
    [
        "name": "ovp_windows",
        "description": "List on-screen macOS windows with id, app, title, bounds",
        "inputSchema": [
            "type": "object",
            "additionalProperties": false,
            "properties": [:] as [String: Any],
        ],
    ],
    [
        "name": "ovp_ax_stable",
        "description": "Check Accessibility tree stability for a process pid",
        "inputSchema": [
            "type": "object",
            "required": ["pid"],
            "additionalProperties": false,
            "properties": [
                "pid": ["type": "integer"],
            ],
        ],
    ],
    [
        "name": "ovp_privacy_list",
        "description": "List active OVP privacy redaction rules (read-only)",
        "inputSchema": [
            "type": "object",
            "additionalProperties": false,
            "properties": [:] as [String: Any],
        ],
    ],
]

private func handleToolCall(name: String, args: [String: Any], cache: StateCache, ocr: OCREngine) -> [String: Any] {
    switch name {
    case "ovp_inspect":
        guard let targetStr = args["target"] as? String else {
            return mcpToolText("invalid arguments: 'target' is required (screen | window | file)", isError: true)
        }
        let target: InspectTarget
        switch targetStr {
        case "screen":
            target = .screen
        case "window":
            guard let wid = strictInt(args["window_id"]), wid > 0 else {
                return mcpToolText("invalid arguments: 'window_id' (positive integer) is required when target=window", isError: true)
            }
            target = .window(wid)
        case "file":
            guard let path = args["path"] as? String, !path.isEmpty else {
                return mcpToolText("invalid arguments: 'path' (non-empty string) is required when target=file", isError: true)
            }
            target = .file((path as NSString).expandingTildeInPath)
        default:
            return mcpToolText("invalid arguments: unknown target '\(targetStr)' (expected screen | window | file)", isError: true)
        }

        var opt = InspectOptions(target: target)
        opt.privacyEnabled = true // always enforce the same PrivacyRedactor as CLI

        if let rawLevel = args["level"] {
            guard let level = rawLevel as? String, (level == "fast" || level == "normal") else {
                return mcpToolText("invalid arguments: 'level' must be 'fast' or 'normal'", isError: true)
            }
            opt.level = level
        }
        if let rawMax = args["max_chars"] {
            guard let n = strictInt(rawMax), n >= 100, n <= 20000 else {
                return mcpToolText("invalid arguments: 'max_chars' must be an integer between 100 and 20000", isError: true)
            }
            opt.maxChars = n
        }
        if let rawHeadline = args["headline_only"] {
            guard let b = strictBool(rawHeadline) else {
                return mcpToolText("invalid arguments: 'headline_only' must be a boolean", isError: true)
            }
            opt.headlineOnly = b
        }
        if let rawGrep = args["grep"] {
            guard let g = rawGrep as? String else {
                return mcpToolText("invalid arguments: 'grep' must be a string", isError: true)
            }
            opt.grep = g
        }
        if let rawRegion = args["region"] {
            guard let r = strictIntArray(rawRegion), r.count == 4, r[2] > 0, r[3] > 0 else {
                return mcpToolText("invalid arguments: 'region' must be [x,y,w,h] integers with positive w and h", isError: true)
            }
            opt.region = r
        }

        do {
            let outcome = try inspect(opt, cache: cache, ocr: ocr)
            return mcpToolText(outcome.text, isError: false)
        } catch {
            return mcpToolText("ovp_inspect failed: \(error)", isError: true)
        }

    case "ovp_windows":
        let list = windowList(onScreenOnly: true, maxLayers: 0)
        if list.isEmpty {
            return mcpToolText("(no on-screen windows found)", isError: false)
        }
        let lines = list.map { w in
            "\(w.id)\t\(w.app)\t\(w.title.isEmpty ? "-" : w.title)\t[\(Int(w.boundsPt.minX)),\(Int(w.boundsPt.minY)),\(Int(w.boundsPt.width)),\(Int(w.boundsPt.height))]"
        }
        return mcpToolText(lines.joined(separator: "\n"), isError: false)

    case "ovp_ax_stable":
        guard let pidInt = strictInt(args["pid"]), pidInt > 0, pidInt <= Int(Int32.max) else {
            return mcpToolText("invalid arguments: 'pid' (positive integer) is required", isError: true)
        }
        let res = checkAXStability(pid: pid_t(pidInt))
        let payload: [String: Any] = [
            "stable": res.stable,
            "changed": res.changed,
            "nodes": res.nodes,
        ]
        if let d = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let s = String(data: d, encoding: .utf8) {
            return mcpToolText(s, isError: false)
        }
        return mcpToolText("{\"stable\":\(res.stable),\"changed\":\(res.changed),\"nodes\":\(res.nodes)}", isError: false)

    case "ovp_privacy_list":
        let cfg = PrivacyConfig.load()
        return mcpToolText(encodeJSON(cfg, pretty: true), isError: false)

    default:
        return mcpToolText("unknown tool: \(name)", isError: true)
    }
}

func runMCPServer() -> Never {
    let cache = StateCache()
    let ocr = OCREngine()

    if ProcessInfo.processInfo.environment["OVP_VERBOSE"] == "1" {
        mcpLog("started (pid=\(getpid()), version=0.4.0)")
    }

    while let rawLine = Swift.readLine(strippingNewline: true) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }

        guard let data = trimmed.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            mcpError(id: NSNull(), code: -32700, message: "Parse error")
            continue
        }

        let id = msg["id"]
        guard let method = msg["method"] as? String else {
            if let reqID = id {
                mcpError(id: reqID, code: -32600, message: "Invalid Request: missing method")
            }
            continue
        }

        // Notifications carry no id (or are under notifications/*) and expect no response.
        if id == nil || method.hasPrefix("notifications/") {
            continue
        }
        let reqID = id!

        switch method {
        case "initialize":
            mcpResult(id: reqID, [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "ovp", "version": "0.4.0"],
            ])

        case "ping":
            mcpResult(id: reqID, [:] as [String: Any])

        case "tools/list":
            mcpResult(id: reqID, ["tools": mcpTools])

        case "tools/call":
            guard let params = msg["params"] as? [String: Any],
                  let toolName = params["name"] as? String, !toolName.isEmpty else {
                mcpResult(id: reqID, mcpToolText("invalid params: 'name' is required", isError: true))
                continue
            }
            let toolArgs: [String: Any]
            if let rawArgs = params["arguments"] {
                guard let dict = rawArgs as? [String: Any] else {
                    mcpResult(id: reqID, mcpToolText("invalid params: 'arguments' must be an object", isError: true))
                    continue
                }
                toolArgs = dict
            } else {
                toolArgs = [:]
            }
            mcpResult(id: reqID, handleToolCall(name: toolName, args: toolArgs, cache: cache, ocr: ocr))

        default:
            mcpError(id: reqID, code: -32601, message: "Method not found: \(method)")
        }
    }

    exit(0)
}
