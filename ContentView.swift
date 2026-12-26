import SwiftUI
import WebKit

// MARK: - Rate Limit & Status Model
enum LimiterState: String {
    case idle = "Idle"
    case running = "Running"
    case throttled = "RATE LIMITED"
    case captcha = "CAPTCHA DETECTED"
    case paused = "Paused"

    var color: Color {
        switch self {
        case .idle, .paused: return .secondary
        case .running: return .green
        case .throttled: return .red
        case .captcha: return .orange
        }
    }
}

final class WebController: NSObject, ObservableObject, WKScriptMessageHandler {
    @Published var state: LimiterState = .idle
    @Published var removedCount: Int = 0
    @Published var warningCount: Int = 0
    @Published var lastSignal: String = "Log in, open your Reposts tab, then press Start."
    @Published var delaySeconds: Double = 2.5

    weak var webView: WKWebView?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let event = body["event"] as? String else { return }

        DispatchQueue.main.async {
            switch event {
            case "removed":
                self.removedCount = (body["count"] as? Int) ?? (self.removedCount + 1)
                self.lastSignal = "Removed repost #\(self.removedCount)"
            case "status":
                self.lastSignal = body["detail"] as? String ?? ""
            case "limit":
                let reason = body["detail"] as? String ?? "TikTok throttled requests."
                self.warningCount += 1
                self.state = reason.lowercased().contains("captcha") ? .captcha : .throttled
                self.lastSignal = reason
            case "stopped":
                if self.state == .running {
                    self.state = .paused
                }
                if let detail = body["detail"] as? String {
                    self.lastSignal = detail
                }
            default:
                break
            }
        }
    }

    func start() {
        state = .running
        lastSignal = "Starting automation..."
        let delayMs = Int(delaySeconds * 1000)
        webView?.evaluateJavaScript("window.__unrepost?.start(\(delayMs));", completionHandler: nil)
    }

    func stop() {
        state = .paused
        lastSignal = "Stopped by user."
        webView?.evaluateJavaScript("window.__unrepost?.stop();", completionHandler: nil)
    }

    func goToTikTok() {
        guard let url = URL(string: "https://www.tiktok.com") else { return }
        webView?.load(URLRequest(url: url))
    }

    func resetWarnings() {
        warningCount = 0
        state = .idle
        lastSignal = "Warnings cleared. Ready to resume."
    }
}

// MARK: - WKWebView Wrapper
struct TikTokWebView: UIViewRepresentable {
    @ObservedObject var controller: WebController

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default() // Keeps you logged in
        let userContent = WKUserContentController()
        userContent.add(controller, name: "repostBridge")

        let script = WKUserScript(source: injectedJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        userContent.addUserScript(script)
        config.userContentController = userContent

        let webView = WKWebView(frame: .zero, configuration: config)
        // Desktop user-agent ensures TikTok renders the full web Reposts grid & modal controls
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        controller.webView = webView

        if let url = URL(string: "https://www.tiktok.com") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Main UI
struct ContentView: View {
    @StateObject private var controller = WebController()

    var body: some View {
        VStack(spacing: 0) {
            // Live Status & Rate-Limit Banner
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Circle()
                        .fill(controller.state.color)
                        .frame(width: 10, height: 10)
                    Text(controller.state.rawValue)
                        .font(.caption.bold())
                        .foregroundStyle(controller.state.color)
                    Spacer()
                    Text("Removed: \(controller.removedCount)")
                        .font(.caption.monospacedDigit().bold())
                    if controller.warningCount > 0 {
                        Text("Limits: \(controller.warningCount)")
                            .font(.caption.monospacedDigit().bold())
                            .foregroundStyle(.red)
                    }
                }

                Text(controller.lastSignal)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 12) {
                    Text("Delay: \(String(format: "%.1fs", controller.delaySeconds))")
                        .font(.caption2.monospacedDigit())
                    Slider(value: $controller.delaySeconds, in: 1.0...8.0, step: 0.5)
                }

                HStack(spacing: 8) {
                    Button(controller.state == .running ? "Pause" : "Start Removing") {
                        if controller.state == .running {
                            controller.stop()
                        } else {
                            controller.start()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.state == .running ? .orange : .blue)
                    .controlSize(.small)

                    Button("Reload Home") {
                        controller.goToTikTok()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if controller.state == .throttled || controller.state == .captcha {
                        Button("Clear Alert") {
                            controller.resetWarnings()
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.small)
                    }
                }
            }
            .padding(10)
            .background(
                controller.state == .throttled || controller.state == .captcha
                ? controller.state.color.opacity(0.15)
                : Color(.secondarySystemBackground)
            )

            Divider()

            TikTokWebView(controller: controller)
                .ignoresSafeArea(edges: .bottom)
        }
    }
}

// MARK: - Injected Automation + Rate-Limit Detector JS
private let injectedJS = """
(function() {
  if (window.__unrepost) return;

  const post = (payload) => {
    try {
      window.webkit.messageHandlers.repostBridge.postMessage(payload);
    } catch (_) {}
  };

  let running = false;
  let count = 0;
  let consecutiveMisses = 0;

  const triggerLimit = (reason) => {
    running = false;
    post({ event: "limit", detail: reason });
  };

  // 1) Hook fetch() to catch HTTP 429 / 403 / TikTok throttle JSON responses
  const origFetch = window.fetch;
  window.fetch = async function(...args) {
    const res = await origFetch.apply(this, args);
    const url = typeof args[0] === "string" ? args[0] : (args[0]?.url || "");

    if (res.status === 429) {
      triggerLimit("HTTP 429 Too Many Requests (" + url.split("?")[0].slice(-30) + ")");
    } else if (res.status === 403 && url.includes("tiktok.com")) {
      triggerLimit("HTTP 403 Blocked by TikTok. Pause and wait.");
    } else if (url.includes("repost") || url.includes("item/collect") || url.includes("api/")) {
      try {
        const clone = res.clone();
        const text = await clone.text();
        if (text.includes('"status_code":10000') || text.includes('"statusCode":10000')) {
          triggerLimit("TikTok Captcha / Verify code (10000) returned by API.");
        } else if (/"status_msg"\\s*:\\s*"[^"]*(limit|fast|later|frequent|verify)[^"]*"/i.test(text)) {
          triggerLimit("API throttle message detected in response.");
        }
      } catch (_) {}
    }
    return res;
  };

  // 2) Scan DOM for captcha modals or rate-limit toasts
  const checkDomForLimits = () => {
    if (document.querySelector('#captcha_container, .secsdk-captcha-wrapper, [class*="captcha"]')) {
      return "Captcha modal appeared on screen. Solve it manually, then resume.";
    }
    const bodyText = (document.body.innerText || "").toLowerCase();
    const phrases = [
      "you're doing that too fast",
      "too many requests",
      "try again later",
      "rate limit",
      "temporarily blocked",
      "verify to continue"
    ];
    for (const p of phrases) {
      if (bodyText.includes(p)) {
        return "Page warning detected: \\"" + p + "\\"";
      }
    }
    return null;
  };

  const sleep = (ms) => new Promise(r => setTimeout(r, ms));

  async function loop(baseDelayMs) {
    while (running) {
      const limitMsg = checkDomForLimits();
      if (limitMsg) {
        triggerLimit(limitMsg);
        break;
      }

      // Find the first visible "Remove repost" / Repost button
      const buttons = Array.from(document.querySelectorAll('button, [role="button"]'));
      const removeBtn = buttons.find(el => {
        const txt = (el.innerText || "").toLowerCase();
        const aria = (el.getAttribute("aria-label") || "").toLowerCase();
        const e2e = (el.getAttribute("data-e2e") || "").toLowerCase();
        return txt.includes("remove repost") || aria.includes("remove repost") || e2e === "repost-button";
      });

      if (removeBtn) {
        consecutiveMisses = 0;
        removeBtn.click();
        count += 1;
        post({ event: "removed", count });

        // Try advancing to next video (down arrow / next button)
        await sleep(500);
        const nextBtn = document.querySelector('[data-e2e="arrow-right"], [aria-label*="Next"]');
        if (nextBtn) {
          nextBtn.click();
        } else {
          window.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
        }
      } else {
        consecutiveMisses += 1;
        post({ event: "status", detail: "Looking for Remove Repost button (" + consecutiveMisses + "/5)..." });
        if (consecutiveMisses >= 5) {
          running = false;
          post({ event: "stopped", detail: "Stopped: couldn't find Remove Repost button. Open a video in your Reposts tab first." });
          break;
        }
      }

      // Jitter the delay slightly so requests aren't robotically identical
      const jitter = Math.floor(Math.random() * 600);
      await sleep(baseDelayMs + jitter);
    }
  }

  window.__unrepost = {
    start(delayMs) {
      if (running) return;
      running = true;
      consecutiveMisses = 0;
      post({ event: "status", detail: "Running with " + (delayMs / 1000).toFixed(1) + "s base delay..." });
      loop(delayMs);
    },
    stop() {
      running = false;
      post({ event: "stopped", detail: "Paused." });
    }
  };
})();
"""
