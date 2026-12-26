import Foundation
import Darwin

/// app 内 127.0.0.1 静态服务：给 WKWebView 里的生成引擎提供页面/脚本，
/// 并把 AVFoundation 的原生帧以 /frame.jpg 交给它。
final class LocalAssetServer {
    private var listenFD: Int32 = -1
    private var thread: Thread?
    private let lock = NSLock()
    private var _frame: Data = Data()
    private let webRoot: URL?

    init() {
        webRoot = Bundle.main.resourceURL?.appendingPathComponent("web", isDirectory: true)
    }

    var port: Int {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                getsockname(listenFD, ptr, &len) == 0
            }
        }
        guard ok else { return -1 }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    func setFrame(_ data: Data) {
        lock.lock(); _frame = data; lock.unlock()
    }

    private func getFrame() -> Data {
        lock.lock(); defer { lock.unlock() }; return _frame
    }

    func start() -> Int {
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_port = 0
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                bind(listenFD, ptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return -1 }
        guard listen(listenFD, 16) == 0 else { return -1 }
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.stackSize = 512 * 1024
        thread = t
        t.start()
        return port
    }

    func stop() {
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        thread?.cancel()
    }

    private func acceptLoop() {
        while listenFD >= 0 && !Thread.current.isCancelled {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                    accept(listenFD, ptr, &len)
                }
            }
            if fd < 0 { break }
            Thread { [weak self] in self?.handle(fd) }.start()
        }
    }

    private func handle(_ fd: Int32) {
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &buffer, buffer.count, 0)
        guard n > 0 else { return }
        let request = String(bytes: buffer[0..<n], encoding: .utf8) ?? ""
        let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let clean = path.split(separator: "?").first.map(String.init) ?? "/"

        let status: String
        let mime: String
        let body: Data
        if clean == "/frame.jpg" {
            let frame = getFrame()
            if frame.isEmpty {
                status = "503 Service Unavailable"; mime = "text/plain"; body = Data("no frame".utf8)
            } else {
                status = "200 OK"; mime = "image/jpeg"; body = frame
            }
        } else {
            let rel = clean == "/" ? "engine.html" : String(clean.dropFirst())
            if let root = webRoot, !rel.contains(".."),
               let file = URL(string: rel, relativeTo: root),
               let data = try? Data(contentsOf: file) {
                status = "200 OK"
                mime = mimeOf(file.lastPathComponent)
                body = data
            } else {
                status = "404 Not Found"; mime = "text/plain"; body = Data("not found".utf8)
            }
        }
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        _ = head.withCString { send(fd, $0, strlen($0), 0) }
        body.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < body.count {
                let s = send(fd, base.advanced(by: sent), body.count - sent, 0)
                if s <= 0 { break }
                sent += s
            }
        }
    }

    private func mimeOf(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        default: return "application/octet-stream"
        }
    }
}
