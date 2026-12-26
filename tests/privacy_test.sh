#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BIN="$ROOT/bin/ovp"

echo "== [1/2] Swift unit tests (rules, rect intersect, regex, AXSecureTextField, legacy JSON, render, hash) =="
TMP_SRC="/tmp/ovp_privacy_ut.swift"
TMP_BIN="/tmp/ovp_privacy_ut"
cat > "$TMP_SRC" <<'SWIFT'
import Foundation

@main
struct PrivacyUT {
    static func main() throws {

func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
        FileHandle.standardError.write(Data("FAIL: \(msg)\n".utf8))
        exit(1)
    }
}

func assertEq<T: Equatable>(_ a: T, _ b: T, _ msg: String) {
    if a != b {
        FileHandle.standardError.write(Data("FAIL: \(msg) (got \(a), expected \(b))\n".utf8))
        exit(1)
    }
}

// 1. Wildcard app/bundle matching
assertTrue(PrivacyRedactor.globMatch("bank*", "BankOfTest"), "glob bank* should match BankOfTest")
assertTrue(PrivacyRedactor.globMatch("bank*", "bank"), "glob bank* should match bank")
assertTrue(!PrivacyRedactor.globMatch("bank*", "Mail"), "glob bank* should not match Mail")
assertTrue(PrivacyRedactor.globMatch("com.apple.mail", "com.apple.Mail"), "glob should be case-insensitive")

// 2. Rect intersection
assertTrue(PrivacyRedactor.rectsIntersect([100, 100, 200, 100], [150, 120, 40, 20]), "contained rect intersects")
assertTrue(PrivacyRedactor.rectsIntersect([100, 100, 100, 100], [199, 199, 10, 10]), "overlapping corner intersects")
assertTrue(!PrivacyRedactor.rectsIntersect([100, 100, 100, 100], [200, 100, 50, 50]), "touching edge does not intersect")
assertTrue(!PrivacyRedactor.rectsIntersect([0, 0, 0, 0], [0, 0, 100, 100]), "zero-size rect does not intersect")

// 3. Pattern redaction (all 6 built-in kinds)
let pCard = PrivacyRedactor.redactTextPatterns("Card: 4111 1111 1111 1111")
assertTrue(pCard.text.contains("[redacted:card]") && !pCard.text.contains("4111"), "card redacted: \(pCard.text)")
assertEq(pCard.count, 1, "card count")

let pID = PrivacyRedactor.redactTextPatterns("ID 11010119900101123X ok")
assertTrue(pID.text.contains("[redacted:id]") && !pID.text.contains("11010119900101123X"), "id redacted: \(pID.text)")
assertEq(pID.count, 1, "id count")

let pPhone = PrivacyRedactor.redactTextPatterns("Call 13812345678 now")
assertTrue(pPhone.text.contains("[redacted:phone]") && !pPhone.text.contains("13812345678"), "phone redacted: \(pPhone.text)")
assertEq(pPhone.count, 1, "phone count")

let pEmail = PrivacyRedactor.redactTextPatterns("Mail test@example.com please")
assertTrue(pEmail.text.contains("[redacted:email]") && !pEmail.text.contains("test@example.com"), "email redacted: \(pEmail.text)")
assertEq(pEmail.count, 1, "email count")

let pTok = PrivacyRedactor.redactTextPatterns("k=sk-abcdef1234567890 g=ghp_1234567890abcdef")
assertTrue(!pTok.text.contains("sk-abcdef") && !pTok.text.contains("ghp_123456"), "tokens redacted: \(pTok.text)")
assertEq(pTok.count, 2, "token count")

let pPwd = PrivacyRedactor.redactTextPatterns("password=supersecret")
assertTrue(pPwd.text == "[redacted:password]", "password redacted: \(pPwd.text)")
assertEq(pPwd.count, 1, "password count")

// 4. Hardcoded AXSecureTextField stripping
var ui = [
    UIElement(id: "u1", role: "AXSecureTextField", type: "secure_text_field", title: "Password", value: "hunter2",
              bbox: [10, 10, 100, 24], source: "ax", confidence: 1.0, enabled: true, actions: nil, parent_id: nil),
    UIElement(id: "u2", role: "AXTextField", type: "text_field", title: "User", value: "alice",
              bbox: [10, 50, 100, 24], source: "ax", confidence: 1.0, enabled: true, actions: nil, parent_id: nil),
]
let stripped = PrivacyRedactor.stripSecureFields(&ui)
assertEq(stripped, 1, "secure field stripped count")
assertTrue(ui[0].value == nil, "AXSecureTextField value must be nil")
assertEq(ui[1].value, "alice", "normal text field preserved")

// 5. Rule apply: rect + app wildcard + counts
var text = [
    TextItem(id: "t1", text: "secret inbox", bbox: [120, 120, 80, 20], confidence: 0.99, region_id: nil, cls: "normal", noise: nil),
    TextItem(id: "t2", text: "public text", bbox: [500, 500, 80, 20], confidence: 0.99, region_id: nil, cls: "normal", noise: nil),
    TextItem(id: "t3", text: "mail test@example.com", bbox: [500, 540, 160, 20], confidence: 0.99, region_id: nil, cls: "normal", noise: nil),
]
var focused: FocusedInfo? = FocusedInfo(role: "AXTextField", title: "To", bbox: [120, 120, 40, 20])
var dialogs: [[Int]] = []
var winTitle: String? = "Inbox"
let cfg = PrivacyConfig(schema: "ovp.privacy/1", rules: [
    PrivacyRule(id: "r1", app: "Mail*", bundle: nil, rect: [100, 100, 300, 120], pattern: nil)
])
let screen = ScreenInfo(ptWidth: 1470, ptHeight: 956, scale: 2.0, originX: 0, originY: 0)
let win = WindowInfo(id: 1, app: "Mail", title: "Inbox", layer: 0, z: 0, bounds_pt: [0, 0, 800, 600], bounds_px: [0, 0, 1600, 1200], frontmost: true)
let stats = PrivacyRedactor.apply(
    config: cfg, target: .screen, windows: [win], windowBundles: [1: "com.apple.mail"],
    frontApp: "Mail", frontBundle: "com.apple.mail", mainScreen: screen, frameScreen: screen,
    imageWidth: 1600, imageHeight: 1200,
    text: &text, ui: &ui, focused: &focused, dialogs: &dialogs, windowTitle: &winTitle
)
assertEq(stats.redactedRegions, 1, "redactedRegions")
assertEq(stats.redactedItems, 1, "redactedItems (t1 dropped)")
assertEq(stats.redactedText, 1, "redactedText (email)")
assertTrue(focused == nil, "focused inside hidden rect cleared")
assertTrue(!text.contains { $0.id == "t1" }, "t1 removed")
assertTrue(text.contains { $0.id == "t2" }, "t2 kept")
assertTrue(text.first { $0.id == "t3" }?.text.contains("[redacted:email]") == true, "t3 redacted")

// 5b. Explicit JSON null serialization check
let ruleJSON = encodeJSON(cfg, pretty: false)
assertTrue(ruleJSON.contains("\"bundle\":null"), "bundle must serialize as null: \(ruleJSON)")
assertTrue(ruleJSON.contains("\"pattern\":null"), "pattern must serialize as null: \(ruleJSON)")
assertTrue(ruleJSON.contains("\"schema\":\"ovp.privacy/1\""), "schema present: \(ruleJSON)")

// 6. Legacy StateInfo JSON without redacted_* decodes with defaults 0
let legacyJSON = """
{"accessibility":"available","ax_available":true,"ax_dropped":0,"ax_empty":false,"ax_node_cap":400,"ax_nodes":10,"ax_truncated":false,"ax_unreliable":false,"windows":[]}
"""
let decoded = try JSONDecoder().decode(StateInfo.self, from: Data(legacyJSON.utf8))
assertEq(decoded.redacted_items, 0, "legacy redacted_items default")
assertEq(decoded.redacted_regions, 0, "legacy redacted_regions default")
assertEq(decoded.redacted_text, 0, "legacy redacted_text default")

// 7. computeStateHash incorporates redaction stats (v4-privacy)
let h0 = computeStateHash(imageSHA: "abc", level: "normal", windows: [win], text: text, ui: ui, redactedRegions: 0, redactedItems: 0, redactedText: 0)
let h1 = computeStateHash(imageSHA: "abc", level: "normal", windows: [win], text: text, ui: ui, redactedRegions: 1, redactedItems: 1, redactedText: 1)
assertTrue(h0 != h1, "state hash must differ when redaction stats differ")

// 8. TextRenderer output contract
let imgInfo = ImageInfo(width: 1600, height: 1200, scale: 2.0, format: "png", color_space: nil, bytes: 100, sha256: "abc")
let srcInfo = SourceInfo(kind: "live_screen", path: nil, window_id: nil, app: "Mail", title: "Inbox", bounds_px: [0,0,1600,1200], bounds_pt: nil, kind_reason: nil)
let meta = Meta(level: "normal", role: "visual_input_substitute", latency_ms: 10, coverage: 0.5, confidence: 0.9,
                truncated: false, escalation: nil,
                hidden: HiddenInfo(text_lines_shown: 2, text_lines_hidden: 0, ui_elements_hidden: 0, regions_hidden: 0, duplicates_dropped: 0, noise_dropped: 0),
                class_counts: ClassCounts(alert: 0, error: 0, focus: 0, foreground: 0, result: 0, normal: 2),
                tokens_est: 50, timings: [:], cache: CacheInfo(ocr: "miss", state: "miss"), ocr_lines: 2, image_sha256: "abc")
let stRedacted = StateInfo(app: "Mail", window_title: "Inbox", accessibility: "available", ax_available: true,
                           ax_truncated: false, ax_unreliable: false, ax_dropped: 0, ax_nodes: 10, ax_empty: false,
                           ax_node_cap: 400, windows: [win], focused: nil,
                           redacted_items: 2, redacted_regions: 1, redacted_text: 3)
let vsRedacted = VisualState(image: imgInfo, source: srcInfo, regions: [], text: text, ui_elements: ui, objects: [], state: stRedacted, meta: meta, state_hash: h1)
let outRedacted = TextRenderer.render(vsRedacted, TextRenderer.Options(maxChars: 1200))
assertTrue(outRedacted.contains("Some regions are hidden by the user; do not infer or reconstruct them."), "preamble warning missing: \(outRedacted)")
assertTrue(outRedacted.contains("privacy=1r/2i/3t"), "HEADLINE privacy segment missing: \(outRedacted)")
assertTrue(outRedacted.contains("PRIVACY: hidden_regions=1 hidden_items=2 redacted_text=3"), "PRIVACY line missing: \(outRedacted)")

let stClean = StateInfo(app: "Mail", window_title: "Inbox", accessibility: "available", ax_available: true,
                        ax_truncated: false, ax_unreliable: false, ax_dropped: 0, ax_nodes: 10, ax_empty: false,
                        ax_node_cap: 400, windows: [win], focused: nil)
let vsClean = VisualState(image: imgInfo, source: srcInfo, regions: [], text: text, ui_elements: ui, objects: [], state: stClean, meta: meta, state_hash: h0)
let outClean = TextRenderer.render(vsClean, TextRenderer.Options(maxChars: 1200))
assertTrue(!outClean.contains("Some regions are hidden"), "clean output must not include privacy preamble")
assertTrue(!outClean.contains("PRIVACY:"), "clean output must not include PRIVACY line")
assertTrue(!outClean.contains("privacy="), "clean output must not include HEADLINE privacy segment")

// 9. App-only rule hides window & front AX
var appText = [
    TextItem(id: "a1", text: "bank balance 999", bbox: [100, 100, 200, 30], confidence: 0.99, region_id: nil, cls: "normal", noise: nil)
]
var appUI = [
    UIElement(id: "u9", role: "AXStaticText", type: "static_text", title: "Secret", value: "999",
              bbox: [100, 100, 200, 30], source: "ax", confidence: 1.0, enabled: true, actions: nil, parent_id: nil)
]
let appCfg = PrivacyConfig(schema: "ovp.privacy/1", rules: [
    PrivacyRule(id: "r2", app: "bank*", bundle: nil, rect: nil, pattern: nil)
])
let bankWin = WindowInfo(id: 2, app: "BankApp", title: "Accounts", layer: 0, z: 0, bounds_pt: [0, 0, 800, 600], bounds_px: [0, 0, 1600, 1200], frontmost: true)
var appTitle: String? = "Accounts"
var appFocused: FocusedInfo? = nil
let appStats = PrivacyRedactor.apply(
    config: appCfg, target: .screen, windows: [bankWin], windowBundles: [2: "com.example.bank"],
    frontApp: "BankApp", frontBundle: "com.example.bank", mainScreen: screen, frameScreen: screen,
    imageWidth: 1600, imageHeight: 1200,
    text: &appText, ui: &appUI, focused: &appFocused, dialogs: &dialogs, windowTitle: &appTitle
)
assertEq(appStats.redactedRegions, 1, "app-only redactedRegions")
assertTrue(appText.isEmpty, "app-only rule hides text")
assertTrue(appUI.isEmpty, "app-only rule hides ui_elements")
assertTrue(appTitle == nil, "app-only rule clears windowTitle")

print("OK: all Swift privacy unit tests passed")
    }
}
SWIFT

swiftc -O \
  "$ROOT/Sources/ovp/Model.swift" \
  "$ROOT/Sources/ovp/Support.swift" \
  "$ROOT/Sources/ovp/Priority.swift" \
  "$ROOT/Sources/ovp/WindowsAX.swift" \
  "$ROOT/Sources/ovp/Capture.swift" \
  "$ROOT/Sources/ovp/OCR.swift" \
  "$ROOT/Sources/ovp/Regions.swift" \
  "$ROOT/Sources/ovp/Cache.swift" \
  "$ROOT/Sources/ovp/Privacy.swift" \
  "$ROOT/Sources/ovp/Pipeline.swift" \
  "$ROOT/Sources/ovp/Render.swift" \
  "$TMP_SRC" \
  -o "$TMP_BIN"
"$TMP_BIN"

echo "== [2/2] CLI end-to-end privacy redaction tests =="
TEST_CFG="/tmp/ovp_privacy_e2e.json"
TEST_PNG="/tmp/ovp_privacy_e2e.png"
/usr/bin/trash "$TEST_CFG" "$TEST_PNG" 2>/dev/null || true

python3 - "$TEST_PNG" <<'PY'
import sys
from PIL import Image, ImageDraw, ImageFont

out_path = sys.argv[1]
img = Image.new("RGB", (1400, 620), "white")
draw = ImageDraw.Draw(img)
font = None
for fp in [
    "/System/Library/Fonts/Menlo.ttc",
    "/System/Library/Fonts/Supplemental/Arial.ttf",
    "/System/Library/Fonts/Helvetica.ttc",
]:
    try:
        font = ImageFont.truetype(fp, 38)
        break
    except Exception:
        pass
if font is None:
    font = ImageFont.load_default()

lines = [
    (60, 60, "VISIBLE HEADER OK"),
    (60, 150, "4111 1111 1111 1111"),
    (60, 240, "test@example.com"),
    (60, 330, "13812345678"),
    (60, 420, "sk-abcdef1234567890"),
    (60, 510, "password=letmein"),
]
for x, y, txt in lines:
    draw.text((x, y), txt, fill="black", font=font)
img.save(out_path)
PY

# Test pattern redaction with default privacy ON
OUT_ON="$(OVP_PRIVACY_CONFIG="$TEST_CFG" "$BIN" inspect "$TEST_PNG" --standalone --no-cache --max-chars 2000)"
echo "$OUT_ON" | grep -q '\[redacted:card\]' || { echo "FAIL: missing [redacted:card]"; echo "$OUT_ON"; exit 1; }
echo "$OUT_ON" | grep -q '\[redacted:email\]' || { echo "FAIL: missing [redacted:email]"; echo "$OUT_ON"; exit 1; }
echo "$OUT_ON" | grep -q '\[redacted:phone\]' || { echo "FAIL: missing [redacted:phone]"; echo "$OUT_ON"; exit 1; }
echo "$OUT_ON" | grep -q '\[redacted:token\]' || { echo "FAIL: missing [redacted:token]"; echo "$OUT_ON"; exit 1; }
echo "$OUT_ON" | grep -q '\[redacted:password\]' || { echo "FAIL: missing [redacted:password]"; echo "$OUT_ON"; exit 1; }
echo "$OUT_ON" | grep -q 'PRIVACY: hidden_regions=0 hidden_items=0 redacted_text=' || { echo "FAIL: missing PRIVACY line"; echo "$OUT_ON"; exit 1; }
echo "$OUT_ON" | grep -q 'Some regions are hidden by the user' || { echo "FAIL: missing privacy preamble"; echo "$OUT_ON"; exit 1; }

# Test --privacy off restores original text
OUT_OFF="$(OVP_PRIVACY_CONFIG="$TEST_CFG" "$BIN" inspect "$TEST_PNG" --standalone --no-cache --privacy off --max-chars 2000)"
echo "$OUT_OFF" | grep -q '4111 1111 1111 1111' || { echo "FAIL: card not restored under --privacy off"; echo "$OUT_OFF"; exit 1; }
echo "$OUT_OFF" | grep -q 'test@example.com' || { echo "FAIL: email not restored under --privacy off"; echo "$OUT_OFF"; exit 1; }
! echo "$OUT_OFF" | grep -q '^PRIVACY:' || { echo "FAIL: PRIVACY line should be absent under --privacy off"; exit 1; }

# Test privacy add / list / rect hide / remove
OVP_PRIVACY_CONFIG="$TEST_CFG" "$BIN" privacy add --rect 0,0,1000,120 | grep -q "added \[0\]"
OVP_PRIVACY_CONFIG="$TEST_CFG" "$BIN" privacy list | grep -q "rect=\[0,0,1000,120\]"
OUT_RECT="$(OVP_PRIVACY_CONFIG="$TEST_CFG" "$BIN" inspect "$TEST_PNG" --standalone --no-cache --max-chars 2000)"
echo "$OUT_RECT" | grep -q 'PRIVACY: hidden_regions=1' || { echo "FAIL: missing hidden_regions=1"; echo "$OUT_RECT"; exit 1; }
! echo "$OUT_RECT" | grep -q 'VISIBLE HEADER' || { echo "FAIL: text in hidden rect leaked"; echo "$OUT_RECT"; exit 1; }
OVP_PRIVACY_CONFIG="$TEST_CFG" "$BIN" privacy remove 0 | grep -q "removed \[0\]"

/usr/bin/trash "$TMP_SRC" "$TMP_BIN" "$TEST_CFG" "$TEST_PNG" 2>/dev/null || true
echo "OK: privacy_test.sh passed"
