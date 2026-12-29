import Foundation
import Darwin

/// 与 engine-tail.js 的 ensureNativeBridge 严格一致的 17 字节包头：
/// [type:1][w:2][h:2][ptsUs:8][len:4] + payload(AVCC H.264)
/// type 0 = CSD(SPS+PPS)，1 = delta，2 = key
enum MMMsgType: UInt8 {
    case csd = 0
    case delta = 1
    case key = 2
}

struct MMEncodedPacket {
    let type: UInt8
    let width: UInt16
    let height: UInt16
    let ptsUs: UInt64
    let payload: Data

    var framed: Data {
        var d = Data(capacity: 17 + payload.count)
        d.append(type)
        var w = width.bigEndian; d.append(contentsOf: withUnsafeBytes(of: &w) { Array($0) })
        var h = height.bigEndian; d.append(contentsOf: withUnsafeBytes(of: &h) { Array($0) })
        var p = ptsUs.bigEndian; d.append(contentsOf: withUnsafeBytes(of: &p) { Array($0) })
        var l = UInt32(payload.count).bigEndian; d.append(contentsOf: withUnsafeBytes(of: &l) { Array($0) })
        d.append(payload)
        return d
    }
}

/// 原生 H.264 帧分发中心：每包 17 字节头，新订阅先推最后一次 CSD。
final class MMH264Hub {
    private let cond = NSCondition()
    private var subscribers: [UUID: [[UInt8]]] = [:]
    private var lastCsd: [UInt8]? = nil
    private(set) var packets = 0

    func publish(_ packet: MMEncodedPacket) {
        let framed = Array(packet.framed)
        cond.lock()
        packets += 1
        if packet.type == MMMsgType.csd.rawValue { lastCsd = framed }
        for (uuid, var queue) in subscribers {
            // 积压过多时只丢 delta，保住关键帧参考链；JS 侧还有 waitForKey 兜底
            if queue.count > 48 && packet.type == MMMsgType.delta.rawValue {
                queue.removeFirst(min(8, queue.count))
            }
            queue.append(framed)
            subscribers[uuid] = queue
        }
        cond.broadcast()
        cond.unlock()
    }

    func subscribe() -> (UUID, [[UInt8]]) {
        cond.lock(); defer { cond.unlock() }
        let uuid = UUID()
        var initial: [[UInt8]] = []
        if let csd = lastCsd { initial.append(csd) }
        subscribers[uuid] = initial
        return (uuid, initial)
    }

    /// 取当前累计数据；空则等待最多 20ms，避免忙等
    func drain(_ uuid: UUID) -> [[UInt8]] {
        cond.lock(); defer { cond.unlock() }
        guard var queue = subscribers[uuid] else { return [] }
        if queue.isEmpty { cond.wait(until: Date().addingTimeInterval(0.02)) }
        queue = subscribers[uuid] ?? []
        subscribers[uuid] = []
        return queue
    }

    func unsubscribe(_ uuid: UUID) {
        cond.lock(); subscribers.removeValue(forKey: uuid); cond.unlock()
    }

    func closeAll() {
        cond.lock(); subscribers.removeAll(); lastCsd = nil; cond.unlock()
    }
}

/// app 内 127.0.0.1 静态服务：WKWebView 生成引擎、原生 H.264 帧与自定义参考图。
final class LocalAssetServer {
    private var listenFD: Int32 = -1
    private var thread: Thread?
    private let lock = NSLock()
    private var _frame: Data = Data()
    private var customRefs: [String: Data] = [:]
    private let webRoot: URL?

    let beautyHub = MMH264Hub()
    /// 由 MMRootViewController 注入：原生状态 JSON 与「释放原生相机」回调
    var statusJSON: (() -> String)?
    var onReleaseNativeBeauty: (() -> Void)?

    init() {
        webRoot = Bundle.main.resourceURL?.appendingPathComponent("web", isDirectory: true)
        signal(SIGPIPE, SIG_IGN)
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

    func setCustomRef(_ id: String, data: Data) {
        lock.lock(); customRefs[id] = data; lock.unlock()
    }

    private func getFrame() -> Data {
        lock.lock(); defer { lock.unlock() }; return _frame
    }

    private func getCustomRef(_ id: String) -> Data? {
        lock.lock(); defer { lock.unlock() }; return customRefs[id]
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
        guard listen(listenFD, 32) == 0 else { return -1 }
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.stackSize = 512 * 1024
        thread = t
        t.start()
        return port
    }

    func stop() {
        beautyHub.closeAll()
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

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let s = send(fd, base.advanced(by: sent), data.count - sent, 0)
                if s <= 0 { return false }
                sent += s
            }
            return true
        }
    }

    private func sendText(_ fd: Int32, _ status: String, _ mime: String, _ body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        _ = sendAll(fd, Data(head.utf8))
        _ = sendAll(fd, body)
    }

    private func handle(_ fd: Int32) {
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &buffer, buffer.count, 0)
        guard n > 0 else { return }
        let request = String(bytes: buffer[0..<n], encoding: .utf8) ?? ""
        let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let clean = path.split(separator: "?").first.map(String.init) ?? "/"
        let query = path.split(separator: "?").dropFirst().first.map(String.init) ?? ""

        if clean == "/beauty-h264" {
            handleH264Stream(fd)
            return
        }
        if clean == "/native-beauty-status" {
            let json = statusJSON?() ?? "{\"encoder\":\"ok\",\"processorReady\":false,\"err\":\"no pipeline\"}"
            sendText(fd, "200 OK", "application/json; charset=utf-8", Data(json.utf8))
            return
        }
        if clean == "/release-native-beauty" {
            onReleaseNativeBeauty?()
            sendText(fd, "200 OK", "text/plain", Data("released".utf8))
            return
        }
        if clean == "/frame.jpg" {
            let frame = getFrame()
            if frame.isEmpty {
                sendText(fd, "503 Service Unavailable", "text/plain", Data("no frame".utf8))
            } else {
                sendText(fd, "200 OK", "image/jpeg", frame)
            }
            return
        }
        if clean == "/custom-ref.jpg" {
            let id = query.split(separator: "&").first { $0.hasPrefix("id=") }.map { String($0.dropFirst(3)) } ?? ""
            if let data = getCustomRef(id) {
                sendText(fd, "200 OK", "image/jpeg", data)
            } else {
                sendText(fd, "404 Not Found", "text/plain", Data("ref not found".utf8))
            }
            return
        }
        let rel = clean == "/" ? "engine.html" : String(clean.dropFirst())
        if let root = webRoot, !rel.contains(".."),
           let file = URL(string: rel, relativeTo: root),
           let data = try? Data(contentsOf: file) {
            sendText(fd, "200 OK", mimeOf(file.lastPathComponent), data)
        } else {
            sendText(fd, "404 Not Found", "text/plain", Data("not found".utf8))
        }
    }

    /// HTTP chunked 长流：每包 "<hex>\r\n<17字节头+AVCC payload>\r\n"
    private func handleH264Stream(_ fd: Int32) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n" +
            "Transfer-Encoding: chunked\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        guard sendAll(fd, Data(head.utf8)) else { return }
        let (uuid, initial) = beautyHub.subscribe()
        defer { beautyHub.unsubscribe(uuid) }
        var pending = initial
        for _ in 0..<600 { // 最多等 30 秒，客户端断开由 sendAll 返回 false 提前结束
            if pending.isEmpty { pending = beautyHub.drain(uuid) }
            if pending.isEmpty { continue }
            let frame = pending.removeFirst()
            var chunk = Data()
            chunk.append(Data(String(format: "%x\r\n", frame.count).utf8))
            chunk.append(contentsOf: frame)
            chunk.append(contentsOf: [13, 10])
            if !sendAll(fd, chunk) { return }
        }
        _ = sendAll(fd, Data("0\r\n\r\n".utf8))
    }

    private func mimeOf(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "wasm": return "application/wasm"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "task", "tflite": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}
