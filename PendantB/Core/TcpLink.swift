import Foundation
import Darwin

/// TCP 链路：51 字节询问帧，400ms 周期 + 按键即时发（与安卓 TcpLink / LinkBase 对齐）。
/// iOS 没有 USB 串口，所以只有网络这一种接法。
final class TcpLink {

    private let lock = NSLock()
    private let writeLock = NSLock()        // 轮询帧和按键帧可能同时写，字节不能交错
    private var sock: Int32 = -1
    private var running = false
    private var keys = "0000"

    var onOpen: (() -> Void)?
    var onClose: ((String) -> Void)?
    var onLine: ((PendantLine) -> Void)?
    var onSync: (() -> Void)?
    /// 每写出一帧，回传这帧实际用的 4 位键码（前端据此判断使能位 8 还在不在）
    var onKeys: ((String) -> Void)?

    func setKeys(_ k: String) {
        let kk = (k.count == 4) ? k.uppercased() : "0000"
        lock.lock()
        keys = kk
        lock.unlock()
        sendNow(kk)                        // 即时发一帧，屏显不用等下一拍轮询
    }

    func keysUp() { setKeys("0000") }

    func connect(host: String, port: Int) {
        disconnect()
        lock.lock()
        running = true
        keys = "0000"
        lock.unlock()

        let t = Thread { [weak self] in
            guard let self = self else { return }
            do {
                try self.openSocket(host: host, port: port)
            } catch {
                let msg = (error as NSError).localizedDescription
                self.markClosed(msg)
                return
            }
            DispatchQueue.main.async { self.onOpen?() }
            self.startPoll()
            self.readLoop()
        }
        t.name = "pendant-tcp"
        t.start()
    }

    func disconnect() {
        lock.lock()
        running = false
        let fd = sock
        sock = -1
        lock.unlock()
        if fd >= 0 { Darwin.close(fd) }
    }

    // MARK: - 私有

    private func markClosed(_ reason: String) {
        lock.lock()
        let was = running
        running = false
        let fd = sock
        sock = -1
        lock.unlock()
        if fd >= 0 { Darwin.close(fd) }
        if was || !reason.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.onClose?(reason) }
        }
    }

    private func openSocket(host: String, port: Int) throws {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var res: UnsafeMutablePointer<addrinfo>? = nil
        let rc = Darwin.getaddrinfo(host, String(port), &hints, &res)
        guard rc == 0, let first = res else {
            throw NSError(domain: "tcp", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "地址解析失败 \(host)"])
        }
        defer { Darwin.freeaddrinfo(res) }

        var fd: Int32 = -1
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let cur = p {
            fd = Darwin.socket(cur.pointee.ai_family, cur.pointee.ai_socktype, cur.pointee.ai_protocol)
            if fd >= 0 {
                if Darwin.connect(fd, cur.pointee.ai_addr, cur.pointee.ai_addrlen) == 0 {
                    break
                }
                Darwin.close(fd)
                fd = -1
            }
            p = cur.pointee.ai_next
        }
        guard fd >= 0 else {
            throw NSError(domain: "tcp", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "连接失败 \(host):\(port)"])
        }
        var one: Int32 = 1
        Darwin.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        // 接收超时 6 秒：半开连接/设备静默时 recv 超时返回，判为通信超时断开
        var tv = timeval(tv_sec: 6, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        lock.lock()
        if running {
            sock = fd
        } else {
            Darwin.close(fd)
        }
        lock.unlock()
    }

    /// 400ms 周期询问；按键帧走 setKeys -> sendNow，另算一帧
    private func startPoll() {
        let t = Thread { [weak self] in
            guard let self = self else { return }
            while true {
                self.lock.lock()
                let go = self.running
                let k = self.keys
                self.lock.unlock()
                if !go { return }
                self.sendNow(k)
                Darwin.usleep(400_000)
            }
        }
        t.name = "pendant-poller"
        t.start()
    }

    private func readLoop() {
        var buf = [UInt8](repeating: 0, count: 4096)
        var pending: [UInt8] = []
        while true {
            lock.lock()
            let go = running
            let fd = sock
            lock.unlock()
            if !go || fd < 0 { return }

            let n = buf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.recv(fd, base, 4096, 0)
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    markClosed("通信超时：设备无响应")
                } else {
                    markClosed("连接断开")
                }
                return
            }
            if n == 0 {
                markClosed("设备关闭了连接")
                return
            }
            pending.append(contentsOf: buf[0..<n])
            let batch = PendantProtocol.extract(pending)
            pending = batch.rest
            if pending.count > 1024 { pending = [] }
            for ln in batch.lines {
                DispatchQueue.main.async { [weak self] in self?.onLine?(ln) }
            }
            if batch.sync {
                DispatchQueue.main.async { [weak self] in self?.onSync?() }
            }
        }
    }

    /// 按当前键码组帧并写出去；写完把这帧用的键码回传前端
    private func sendNow(_ key4: String) {
        lock.lock()
        let fd = sock
        lock.unlock()
        guard fd >= 0 else { return }
        let frame = PendantProtocol.buildKey(key4)
        var off = 0
        writeLock.lock()
        while off < frame.count {
            let n = frame.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: off), frame.count - off, 0)
            }
            if n <= 0 { break }
            off += n
        }
        writeLock.unlock()
        if off >= frame.count { onKeys?(key4) }
    }
}
