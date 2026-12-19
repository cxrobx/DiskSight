import Foundation
import Logging
import MCP

/// Newline-delimited JSON-RPC over stdin/stdout with BLOCKING reads on a
/// dedicated thread.
///
/// The SDK's StdioTransport (0.10.2 through 0.12.1) puts stdin in non-blocking
/// mode and retries every 10 ms on EAGAIN, so an idle helper wakes ~100 times a
/// second and burns about 1% of a core for as long as its Claude session lives.
/// Two such helpers had used 70 and 33 minutes of CPU while idle on the Mac
/// mini (T714). Here the reader thread sleeps in read(2) until bytes arrive.
actor BlockingStdioTransport: Transport {
    nonisolated let logger = Logger(label: "disksight.mcp.stdio", factory: { _ in SwiftLogNoOpLogHandler() })

    private let input: Int32
    private let output: Int32
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var connected = false

    init(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO) {
        self.input = input
        self.output = output
        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.stream = stream
        self.continuation = continuation
    }

    func connect() async throws {
        guard !connected else { return }
        connected = true
        let fd = input
        let continuation = continuation
        let thread = Thread {
            Self.readLoop(fd: fd, continuation: continuation)
        }
        thread.name = "DiskSightMCP.stdin"
        thread.start()
    }

    /// Runs on its own thread. Blocks in read(2); yields one Data per line.
    private static func readLoop(fd: Int32, continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var pending = Data()
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n == 0 { break }                        // EOF: client went away
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN {                  // inherited O_NONBLOCK: wait for data
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    _ = poll(&pfd, 1, -1)
                    continue
                }
                continuation.finish(throwing: MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
                return
            }
            pending.append(contentsOf: buffer[0..<n])
            while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let line = pending[pending.startIndex..<newline]
                pending = Data(pending[pending.index(after: newline)...])
                if !line.isEmpty { continuation.yield(Data(line)) }
            }
        }
        continuation.finish()
    }

    func disconnect() async {
        guard connected else { return }
        connected = false
        continuation.finish()
    }

    func send(_ data: Data) async throws {
        var message = data
        message.append(UInt8(ascii: "\n"))
        let fd = output
        try message.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&pfd, 1, -1)
                        continue
                    }
                    throw MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                }
                offset += n
            }
        }
    }

    nonisolated func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        stream
    }
}
