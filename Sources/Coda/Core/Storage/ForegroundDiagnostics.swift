import Darwin
import Foundation
import os
#if os(iOS)
import MetricKit
import UIKit
#endif

/// 回前台死亡埋点：长时间暂停后台后切回前台进程直接消失、无崩溃报告，
/// 疑似 Jetsam 瞬时内存尖峰强杀（强杀不生成应用崩溃文件，异步日志也会丢）。
///
/// - 每个前台观察者的入口/出口同步落盘（写完 `synchronizeFile` 才返回），
///   附 `phys_footprint` 与 `os_proc_available_memory`，进程被强杀后
///   上一进程的最后几行仍在；
/// - `willEnterForeground` 后 5 秒每 200 ms 采样一次内存，看尖峰斜率；
/// - 下次启动把上一进程的埋点尾部并入运行日志，导出时能一起看到；
/// - MetricKit 的 exit metrics 给出系统侧的定性（内存上限退出计数等），
///   延迟批量送达，只作对照；
/// - 非首帧模块的唤醒用 `stagger` 错峰 0.5–1 秒，避免回前台瞬间
///   多个模块同时解码/刷新把内存尖峰叠到一起。
enum ForegroundDiagnostics {
    private static let lock = NSLock()
    private static var started = false
    private static var observers: [NSObjectProtocol] = []
    private static var foregroundBeganAt: TimeInterval = 0
    private static var sampleTimer: DispatchSourceTimer?
    private static var sampleCount = 0
    #if os(iOS)
    private static var metricSubscriber: MetricSubscriber?
    #endif

    private static var fileURL: URL {
        CodaPaths.applicationSupport
            .appendingPathComponent("Diagnostics", isDirectory: true)
            .appendingPathComponent("foreground-breadcrumbs.log")
    }

    private static let maximumBytes = 256 * 1024

    /// 由各平台应用代理在启动完成时调用一次（与 `PerformanceMonitor.start`
    /// 同处）。先把上一进程的埋点尾部并入运行日志，再开始本进程记录。
    static func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()

        replayPreviousBreadcrumbs()
        mark("launch")
        #if os(iOS)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                               object: nil, queue: nil) { _ in
                foregroundBeganAt = ProcessInfo.processInfo.systemUptime
                mark("willEnterForeground")
                beginSampling()
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                               object: nil, queue: nil) { _ in
                mark("didBecomeActive")
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                               object: nil, queue: nil) { _ in
                mark("didEnterBackground")
                endSampling()
            },
            center.addObserver(forName: UIApplication.willTerminateNotification,
                               object: nil, queue: nil) { _ in
                mark("willTerminate")
            },
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                               object: nil, queue: nil) { _ in
                mark("memoryWarning")
            },
        ]
        let subscriber = MetricSubscriber()
        metricSubscriber = subscriber
        MXMetricManager.shared.add(subscriber)
        #endif
    }

    /// 一个观察者/模块唤醒的入口与出口。`body` 同步执行，入口先落盘，
    /// 这样进程死在 `body` 里时最后一条就是它的入口。
    static func trace<T>(_ label: String, _ body: () -> T) -> T {
        mark("\(label) enter")
        let began = ProcessInfo.processInfo.systemUptime
        let result = body()
        let elapsedMS = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
        mark("\(label) exit \(elapsedMS)ms")
        return result
    }

    /// 非首帧唤醒错峰：延迟 `delay` 秒后在主线程执行，入口/出口照样埋点。
    /// 回前台后 0.5–1 秒内的模块（下载恢复、灵动岛重试、图片缓存上限
    /// 恢复等）用它，避免与首帧绘制、封面解码叠加成内存尖峰。
    @MainActor
    static func stagger(_ label: String, delay: TimeInterval,
                        _ action: @escaping @MainActor () -> Void) {
        mark("\(label) staggered +\(String(format: "%.1f", delay))s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated {
                trace(label) { action() }
            }
        }
    }

    /// 同步写一行埋点：附距回前台的毫秒数、内存占用与可用余量、线程数。
    /// 调用方不等待队列——写完并同步到磁盘才返回，强杀也丢不了这一行。
    static func mark(_ label: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let sinceForeground = foregroundBeganAt > 0
            ? " fg+\(Int((now - foregroundBeganAt) * 1000))ms" : ""
        let memory = memoryReading()
        let available = memory.available > 0 ? " avail=\(memory.available / 1_048_576)MB" : ""
        let line = "\(timestamp()) \(label)\(sinceForeground) "
            + "footprint=\(memory.footprint / 1_048_576)MB\(available) "
            + "threads=\(threadCount())\n"
        appendSynchronously(line)
    }

    // MARK: - Sampling

    /// 回前台后 5 秒、每 200 ms 一次内存采样（25 个样本），看尖峰斜率。
    /// 采样在专用串行队列上，不占主线程；每行同步落盘。
    private static func beginSampling() {
        endSampling()
        lock.lock()
        sampleCount = 0
        lock.unlock()
        let queue = DispatchQueue(label: "wow.caicai.coda.foreground-sampling")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(200), leeway: .milliseconds(20))
        timer.setEventHandler {
            lock.lock()
            sampleCount += 1
            let count = sampleCount
            lock.unlock()
            mark("sample \(count)")
            if count >= 25 { endSampling() }
        }
        sampleTimer = timer
        timer.resume()
    }

    private static func endSampling() {
        sampleTimer?.cancel()
        sampleTimer = nil
    }

    // MARK: - Storage

    private static func appendSynchronously(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL
        let manager = FileManager.default
        if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > maximumBytes, let data = try? Data(contentsOf: url) {
            var kept = data.suffix(maximumBytes / 2)
            if let newline = kept.firstIndex(of: UInt8(ascii: "\n")) {
                kept = kept[kept.index(after: newline)...]
            }
            try? Data(kept).write(to: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.synchronize()
            try? handle.close()
        } else {
            try? manager.createDirectory(at: url.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
            try? Data(line.utf8).write(to: url)
        }
    }

    /// 上一进程的埋点尾部并入运行日志后清空文件，本进程从头记。
    /// 若上一进程死在回前台，尾部最后几行就是死亡现场。
    private static func replayPreviousBreadcrumbs() {
        let url = fileURL
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(separator: "\n").suffix(60)
        if !lines.isEmpty {
            RunLog.info(.performance, "前台埋点（上一进程尾部 \(lines.count) 行）：")
            for line in lines {
                RunLog.info(.performance, "  \(line)")
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }

    // MARK: - Memory

    private static func memoryReading() -> (footprint: UInt64, available: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = result == KERN_SUCCESS ? info.phys_footprint : 0
        #if os(iOS)
        return (footprint, os_proc_available_memory())
        #else
        return (footprint, 0)
        #endif
    }

    private static func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else {
            return 0
        }
        for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[index]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                      vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        return Int(count)
    }
}

#if os(iOS)
/// MetricKit 退出定性：系统侧累计计数，延迟批量送达。
/// 内存上限退出（Jetsam）计数增长而无崩溃诊断，即支持尖峰强杀判断。
private final class MetricSubscriber: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            guard let exits = payload.applicationExitMetrics else { continue }
            let foreground = exits.foregroundExitData
            let background = exits.backgroundExitData
            RunLog.info(.performance,
                "MetricKit 退出计数 前台：正常 \(foreground.cumulativeNormalAppExitCount) "
                + "内存上限 \(foreground.cumulativeMemoryResourceLimitExitCount) "
                + "异常 \(foreground.cumulativeAbnormalExitCount) "
                + "看门狗 \(foreground.cumulativeAppWatchdogExitCount) "
                + "坏访问 \(foreground.cumulativeBadAccessExitCount)；"
                + "后台：正常 \(background.cumulativeNormalAppExitCount) "
                + "内存上限 \(background.cumulativeMemoryResourceLimitExitCount) "
                + "异常 \(background.cumulativeAbnormalExitCount) "
                + "看门狗 \(background.cumulativeAppWatchdogExitCount)")
            ForegroundDiagnostics.mark(
                "metricKit fgMemLimit=\(foreground.cumulativeMemoryResourceLimitExitCount) "
                + "bgMemLimit=\(background.cumulativeMemoryResourceLimitExitCount)")
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let crashes = payload.crashDiagnostics?.count ?? 0
            let hangs = payload.hangDiagnostics?.count ?? 0
            let memory = payload.memoryExceptionDiagnostics?.count ?? 0
            guard crashes + hangs + memory > 0 else { continue }
            RunLog.warning(.performance,
                "MetricKit 诊断：崩溃 \(crashes) 卡死 \(hangs) 内存异常 \(memory)")
        }
    }
}
#endif
