import Foundation

/// XF-T21 (2026-10-18) — the pure rules behind Chia sẻ nhanh and Kết nối từ xa (symlinked into the test package), so the two
/// KẾT NỐI features have a FeatureContract row instead of two exemptions.
///
/// Found while extracting them: the share server wrote `Content-Disposition: attachment; filename="<name>"` with the file name
/// as is. A macOS file name may contain `"`, CR and LF, so a file called `a"\r\nX-Evil: 1.txt` injected a header into the
/// response. `contentDisposition` now emits an ASCII-only quoted fallback plus RFC 6266 / 5987 `filename*=UTF-8''…`.
enum QuickShareRules {
    static let enabledKey = "quickShare.enabled"

    /// The token of "GET /<token> HTTP/1.1": the request target's path without slashes; empty for anything else.
    static func token(fromRequest request: String) -> String {
        guard let line = request.split(separator: "\r\n", omittingEmptySubsequences: false).first else { return "" }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return "" }
        let target = parts[1].split(separator: "?").first.map(String.init) ?? ""
        let token = target.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return token.allSatisfy({ $0.isHexDigit }) ? token : ""
    }

    static func link(address: String?, port: UInt16, token: String) -> String? {
        guard let address, port != 0, !token.isEmpty else { return nil }
        return "http://\(address):\(port)/\(token)"
    }

    // MARK: Streaming & HTTP Range (`206 Partial Content`)

    static let streamChunkSize = 262_144 // 256 KiB

    enum RangeDecision: Equatable {
        case full
        case partial(start: UInt64, endInclusive: UInt64)
        case unsatisfiable
    }

    /// Parses a single `Range: bytes=start-end` / `bytes=start-` / `bytes=-suffix` header against `fileSize`.
    static func parseRange(fromRequest request: String, fileSize: UInt64) -> RangeDecision {
        var rawHeader: Substring?
        for line in request.split(separator: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("range:") {
                rawHeader = line.dropFirst(6)
                break
            }
        }
        guard let raw = rawHeader?.trimmingCharacters(in: .whitespaces) else { return .full }
        guard raw.lowercased().hasPrefix("bytes=") else { return .full }
        let spec = raw.dropFirst(6).trimmingCharacters(in: .whitespaces)
        // Multi-range (`bytes=0-99,200-299`) falls back to full stream so Safari/curl still succeed cleanly.
        if spec.contains(",") { return .full }
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .full }
        guard fileSize > 0 else { return .unsatisfiable }

        let lhs = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let rhs = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if lhs.isEmpty {
            // Suffix range `bytes=-N`
            guard let suffix = UInt64(rhs), suffix > 0 else { return .unsatisfiable }
            let start = suffix >= fileSize ? 0 : (fileSize - suffix)
            return .partial(start: start, endInclusive: fileSize - 1)
        }
        guard let start = UInt64(lhs) else { return .unsatisfiable }
        if start >= fileSize { return .unsatisfiable }
        if rhs.isEmpty {
            return .partial(start: start, endInclusive: fileSize - 1)
        }
        guard let end = UInt64(rhs), end >= start else { return .unsatisfiable }
        return .partial(start: start, endInclusive: min(end, fileSize - 1))
    }

    static func fileResponseHeader(filename: String, fileSize: UInt64, range: RangeDecision) -> (header: String, offset: UInt64, length: UInt64) {
        let disp = contentDisposition(filename: filename)
        switch range {
        case .full:
            let hdr = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: application/octet-stream\r\n"
                + "Accept-Ranges: bytes\r\n"
                + "Content-Disposition: \(disp)\r\n"
                + "Content-Length: \(fileSize)\r\n"
                + "Connection: close\r\n\r\n"
            return (hdr, 0, fileSize)
        case .partial(let start, let end):
            let len = (end - start) + 1
            let hdr = "HTTP/1.1 206 Partial Content\r\n"
                + "Content-Type: application/octet-stream\r\n"
                + "Accept-Ranges: bytes\r\n"
                + "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n"
                + "Content-Disposition: \(disp)\r\n"
                + "Content-Length: \(len)\r\n"
                + "Connection: close\r\n\r\n"
            return (hdr, start, len)
        case .unsatisfiable:
            let hdr = "HTTP/1.1 416 Range Not Satisfiable\r\n"
                + "Content-Range: bytes */\(fileSize)\r\n"
                + "Content-Length: 0\r\n"
                + "Connection: close\r\n\r\n"
            return (hdr, 0, 0)
        }
    }

    /// `attachment; filename="<ascii fallback>"; filename*=UTF-8''<percent-encoded>` — no byte of the name can end the header.
    static func contentDisposition(filename: String) -> String {
        let fallback = String(filename.unicodeScalars.map { s -> Character in
            (s.isASCII && s.value >= 0x20 && s != "\"" && s != "\\" && s.value != 0x7F) ? Character(s) : "_"
        })
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(0x7F)))
        allowed.insert(charactersIn: "!#$&+-.^_`|~")
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? fallback
        return "attachment; filename=\"\(fallback)\"; filename*=UTF-8''\(encoded)"
    }

    // MARK: Index page (one QR code for every live share)

    /// The five characters that can end a text node or an attribute. A file name is user text; `<script>.txt` is a file.
    static func htmlEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
        }
        return out
    }

    struct IndexEntry: Equatable {
        var name: String
        var token: String
        /// Already formatted ("1,2 MB · còn 3 giờ") — the page shows it as is.
        var detail: String
    }

    struct IndexStrings: Equatable {
        var title: String
        var empty: String
        var footer: String
    }

    /// The page the shared QR code opens on a phone: every live share as a tap-to-download link. Links are relative
    /// (`/<token>`), so the page works from whichever address the phone reached; names and details are escaped.
    static func indexPage(entries: [IndexEntry], strings: IndexStrings) -> String {
        var rows = ""
        if entries.isEmpty {
            rows = "<p class=\"empty\">\(htmlEscape(strings.empty))</p>"
        } else {
            for e in entries {
                rows += "<li><a href=\"/\(e.token)\" download><span class=\"name\">\(htmlEscape(e.name))</span>"
                rows += "<span class=\"detail\">\(htmlEscape(e.detail))</span></a></li>\n"
            }
            rows = "<ul>\n\(rows)</ul>"
        }
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="referrer" content="no-referrer">
        <title>\(htmlEscape(strings.title))</title>
        <style>
        body{font:17px -apple-system,system-ui,sans-serif;margin:0;padding:24px 16px;background:#f2f2f7;color:#111}
        h1{font-size:22px;margin:0 0 16px}
        ul{list-style:none;padding:0;margin:0;background:#fff;border-radius:14px;overflow:hidden}
        li+li{border-top:1px solid #e5e5ea}
        a{display:flex;justify-content:space-between;gap:12px;padding:14px 16px;color:#0a60ff;text-decoration:none}
        .name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .detail{color:#6e6e73;font-size:14px;white-space:nowrap}
        .empty,.footer{color:#6e6e73;font-size:14px}
        .footer{margin-top:20px}
        @media (prefers-color-scheme:dark){body{background:#000;color:#f2f2f7}ul{background:#1c1c1e}li+li{border-color:#3a3a3c}}
        </style></head><body>
        <h1>\(htmlEscape(strings.title))</h1>
        \(rows)
        <p class="footer">\(htmlEscape(strings.footer))</p>
        </body></html>
        """
    }
}

enum RemoteConnectRules {
    static let enabledKey = "remoteConnect.enabled"

    /// `ssh -o BatchMode=yes` fails fast instead of hanging on a password prompt no terminal can answer.
    static func testArguments(host: String, port: Int, user: String, keyPath: String) -> [String] {
        var args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-p", "\(port)"]
        if !keyPath.isEmpty { args += ["-i", keyPath] }
        // `--` so a host or user beginning with "-" (e.g. "-oProxyCommand=…") can never be read as an option.
        return args + ["--", "\(user)@\(host)", "echo ok"]
    }

    static func uploadArguments(files: [String], host: String, port: Int, user: String, remotePath: String, keyPath: String) -> [String] {
        var args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-P", "\(port)", "-r"]
        if !keyPath.isEmpty { args += ["-i", keyPath] }
        // `--` so a local file whose name starts with "-" is a file, not an option.
        return args + ["--"] + files + ["\(user)@\(host):\(remotePath)"]
    }

    /// The store key for what ssh/scp said, or nil when none matches (the caller then shows the tool's last line).
    static func explanationKey(_ output: String) -> String? {
        let lower = output.lowercased()
        if lower.contains("permission denied") {
            return "Bị từ chối — khóa SSH chưa được chấp nhận trên máy chủ. Thêm khóa công khai vào ~/.ssh/authorized_keys ở máy đích."
        }
        if lower.contains("could not resolve hostname") { return "Không tìm thấy máy chủ — kiểm tra lại tên host." }
        if lower.contains("connection refused") { return "Máy chủ từ chối kết nối — kiểm tra cổng và dịch vụ SSH." }
        if lower.contains("timed out") { return "Hết thời gian chờ — máy chủ không phản hồi." }
        if lower.contains("host key verification failed") {
            return "Xác minh host key thất bại. Chạy `ssh <user>@<host>` trong Terminal một lần để tin tưởng máy chủ."
        }
        return nil
    }

    static let explanationKeys = [
        "Bị từ chối — khóa SSH chưa được chấp nhận trên máy chủ. Thêm khóa công khai vào ~/.ssh/authorized_keys ở máy đích.",
        "Không tìm thấy máy chủ — kiểm tra lại tên host.", "Máy chủ từ chối kết nối — kiểm tra cổng và dịch vụ SSH.",
        "Hết thời gian chờ — máy chủ không phản hồi.",
        "Xác minh host key thất bại. Chạy `ssh <user>@<host>` trong Terminal một lần để tin tưởng máy chủ.",
    ]
}
