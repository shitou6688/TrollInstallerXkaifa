//
//  Installation.swift
//  TrollInstallerX
//
//  Created by Alfie on 22/03/2024.
//

import SwiftUI

let fileManager = FileManager.default
let docsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
let docsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0].path
let kernelPath = docsDir + "/kernelcache"
let kernelPreloadPath = docsDir + "/kernelcache.preload"

/// 当前设备机型标识与系统 build，用于绑定内核缓存。
func currentKernelIdentity() -> (model: String, build: String) {
    var sysinfo = utsname()
    uname(&sysinfo)
    let model = String(bytes: Data(bytes: &sysinfo.machine, count: Int(_SYS_NAMELEN)), encoding: .ascii)?
        .trimmingCharacters(in: .controlCharacters) ?? ""
    var size = 0
    var build = ""
    if sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 {
        var buffer = [CChar](repeating: 0, count: size)
        if sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 {
            build = String(cString: buffer)
        }
    }
    return (model, build)
}


// MARK: - 服务器内核索引（三级回退：服务器 -> 包内 -> 官方 grab）
// 服务器只放索引文件，内核仍直连苹果 CDN。服务器拉不到/超时/校验不过
// 立刻用包内索引，不弹窗、不等；包内未命中再走官方 grab_kernelcache。
let serverKernelIndexURLString = "https://www.modelscope.cn/datasets/qwer1234561476/jumo/resolve/master/KernelIndex.plist"
let serverKernelIndexCachePath = docsDir + "/KernelIndex.server.plist"
private var lastServerKernelIndexFetchAttempt: Date?
private let serverKernelIndexFetchLock = NSLock()

func kernelIndexEntryFingerprint(_ entry: [String: Any]) -> String? {
    guard let url = entry["url"] as? String,
          let offset = (entry["offset"] as? NSNumber)?.int64Value,
          let length = (entry["length"] as? NSNumber)?.int64Value,
          let uncompressedSize = (entry["uncompressedSize"] as? NSNumber)?.int64Value,
          let crc32 = (entry["crc32"] as? NSNumber)?.uint32Value,
          offset >= 0, length > 0, uncompressedSize > 0 else { return nil }
    return "\(url)|\(offset)|\(length)|\(uncompressedSize)|\(crc32)"
}

func kernelIndexGeneratedAt(_ index: [String: Any]) -> Date? {
    guard let raw = index["generatedAt"] as? String else { return nil }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: raw) { return date }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: raw)
}

func parseKernelIndexData(_ data: Data) -> [String: Any]? {
    guard data.count >= 100 * 1024, data.count <= 2 * 1024 * 1024,
          let index = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
          (index["schema"] as? NSNumber)?.intValue == 2,
          let entries = index["entries"] as? [String: Any], !entries.isEmpty,
          kernelIndexGeneratedAt(index) != nil else { return nil }
    return index
}

func loadBundledKernelIndex() -> [String: Any]? {
    guard let url = Bundle.main.url(forResource: "KernelIndex", withExtension: "plist"),
          let data = try? Data(contentsOf: url),
          let index = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
          (index["schema"] as? NSNumber)?.intValue == 2,
          index["entries"] is [String: Any] else { return nil }
    return index
}

// 服务器/缓存索引校验：条数不少于包内、生成时间不早于包内、本机条目
// 必须存在且指向苹果 CDN。任一不过整份丢弃，防旧版/半截/错误页盖回来。
func validatedServerKernelIndex(_ data: Data, bundled: [String: Any]) -> [String: Any]? {
    guard let index = parseKernelIndexData(data),
          let entries = index["entries"] as? [String: Any],
          let bundledEntries = bundled["entries"] as? [String: Any],
          entries.count >= bundledEntries.count,
          let generatedAt = kernelIndexGeneratedAt(index),
          let bundledGeneratedAt = kernelIndexGeneratedAt(bundled),
          generatedAt >= bundledGeneratedAt else { return nil }
    let identity = currentKernelIdentity()
    guard let entry = entries["\(identity.model)|\(identity.build)"] as? [String: Any],
          let urlString = entry["url"] as? String,
          let url = URL(string: urlString),
          url.scheme == "https",
          ["updates.cdn-apple.com", "adcdownload.apple.com", "download.developer.apple.com"].contains(url.host ?? ""),
          kernelIndexEntryFingerprint(entry) != nil else { return nil }
    return index
}

func loadCachedServerKernelIndex(bundled: [String: Any]) -> [String: Any]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: serverKernelIndexCachePath)) else { return nil }
    guard let index = validatedServerKernelIndex(data, bundled: bundled) else {
        try? fileManager.removeItem(atPath: serverKernelIndexCachePath)
        return nil
    }
    return index
}

// 本地最优索引（不联网）：沙盒里上次校验通过的服务器索引优先，否则包内。
func bestLocalKernelIndex() -> (index: [String: Any], source: String)? {
    guard let bundled = loadBundledKernelIndex() else { return nil }
    if let cached = loadCachedServerKernelIndex(bundled: bundled) {
        return (cached, "服务器缓存索引")
    }
    return (bundled, "包内索引")
}

func currentKernelIndexEntry() -> [String: Any]? {
    guard let best = bestLocalKernelIndex(),
          let entries = best.index["entries"] as? [String: Any] else { return nil }
    let identity = currentKernelIdentity()
    return entries["\(identity.model)|\(identity.build)"] as? [String: Any]
}

// 短超时拉服务器索引并缓存。15 秒内不重复拉，避免重试循环反复等 4 秒。
@discardableResult
func fetchServerKernelIndex() -> Bool {
    serverKernelIndexFetchLock.lock()
    if let last = lastServerKernelIndexFetchAttempt, Date().timeIntervalSince(last) < 15 {
        serverKernelIndexFetchLock.unlock()
        return false
    }
    lastServerKernelIndexFetchAttempt = Date()
    serverKernelIndexFetchLock.unlock()
    guard let bundled = loadBundledKernelIndex(),
          let url = URL(string: serverKernelIndexURLString) else { return false }
    var request = URLRequest(url: url)
    request.timeoutInterval = 4
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 4
    config.timeoutIntervalForResource = 4
    let session = URLSession(configuration: config)
    let semaphore = DispatchSemaphore(value: 0)
    var resultData: Data?
    var statusCode = 0
    let task = session.dataTask(with: request) { data, response, _ in
        resultData = data
        statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        semaphore.signal()
    }
    task.resume()
    if semaphore.wait(timeout: .now() + 5) == .timedOut {
        task.cancel()
        session.invalidateAndCancel()
        NSLog("[KernelIndex] 服务器索引拉取超时，用本地索引")
        return false
    }
    session.finishTasksAndInvalidate()
    guard statusCode == 200, let data = resultData,
          let index = validatedServerKernelIndex(data, bundled: bundled),
          let entries = index["entries"] as? [String: Any] else {
        NSLog("[KernelIndex] 服务器索引不可用 HTTP %d，用本地索引", statusCode)
        return false
    }
    try? data.write(to: URL(fileURLWithPath: serverKernelIndexCachePath), options: .atomic)
    NSLog("[KernelIndex] 服务器索引校验通过，%d 条", entries.count)
    return true
}

func kernelCacheCRC32(_ data: Data) -> UInt32 {
    var table = [UInt32](repeating: 0, count: 256)
    for i in 0..<256 {
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        table[i] = c
    }
    var crc: UInt32 = 0xFFFFFFFF
    for byte in data {
        crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFFFFFF
}

/// 下载成功后写 sidecar 元数据（机型/build/大小），复用前核对。
/// 客户 OTA 升级系统或换机恢复数据后，旧版本 kernelcache 大小再合理
/// 也不能复用，拿错内核初始化漏洞必然失败且难排查。
func writeKernelCacheMeta(for path: String, fingerprint: String? = nil) {
    let identity = currentKernelIdentity()
    let size = (try? fileManager.attributesOfItem(atPath: path))?[.size] as? UInt64 ?? 0
    var meta: [String: Any] = ["model": identity.model, "build": identity.build, "size": NSNumber(value: size), "indexVersion": NSNumber(value: 2)]
    if let fingerprint = fingerprint {
        meta["entryFingerprint"] = fingerprint
    } else if let oldData = try? Data(contentsOf: URL(fileURLWithPath: path + ".meta")),
              let oldMeta = (try? PropertyListSerialization.propertyList(from: oldData, options: [], format: nil)) as? [String: Any],
              (oldMeta["size"] as? NSNumber)?.uint64Value == size,
              let oldFingerprint = oldMeta["entryFingerprint"] as? String {
        // 正式下载成功后补写 meta 时保留索引指纹，别把刚写的指纹抹掉。
        meta["entryFingerprint"] = oldFingerprint
    }
    if let data = try? PropertyListSerialization.data(fromPropertyList: meta, format: .binary, options: 0) {
        try? data.write(to: URL(fileURLWithPath: path + ".meta"), options: .atomic)
    }
}

/// 已下载 kernelcache 是否可直接复用：大小合理，且 sidecar 元数据与
/// 当前机型/build/大小一致。无元数据（旧版本遗留缓存）一律重新下载，
/// 升级后只多下一次。不做全文件 CRC：元数据核对成本近零。
func kernelCacheIsUsable(_ path: String) -> Bool {
    guard let attrs = try? fileManager.attributesOfItem(atPath: path),
          let size = attrs[.size] as? UInt64, size >= 8 * 1024 * 1024,
          let metaData = try? Data(contentsOf: URL(fileURLWithPath: path + ".meta")),
          let meta = (try? PropertyListSerialization.propertyList(from: metaData, options: [], format: nil)) as? [String: Any],
          let metaModel = meta["model"] as? String,
          let metaBuild = meta["build"] as? String,
          let metaSize = (meta["size"] as? NSNumber)?.uint64Value else { return false }
    // indexVersion 2: schema-1 index could pick the wrong kernelcache in
    // multi-kernel IPSWs; caches written before the fix (no field) must
    // be re-downloaded even when model/build/size match.
    guard (meta["indexVersion"] as? NSNumber)?.intValue == 2 else { return false }
    let identity = currentKernelIdentity()
    guard metaModel == identity.model && metaBuild == identity.build && metaSize == size else { return false }
    // 条目指纹：服务器索引修了本机条目后，旧缓存指纹对不上就重新下载，
    // 不用等发新包。无指纹的旧缓存拿当前条目 CRC 实测，测不过重下；
    // 索引里没有本机条目时（官方回退/MDC 来源）维持原复用规则。
    guard let entry = currentKernelIndexEntry(),
          let currentFingerprint = kernelIndexEntryFingerprint(entry) else { return true }
    if let metaFingerprint = meta["entryFingerprint"] as? String {
        return metaFingerprint == currentFingerprint
    }
    guard let expectedCRC = (entry["crc32"] as? NSNumber)?.uint32Value,
          let uncompressedSize = (entry["uncompressedSize"] as? NSNumber)?.uint64Value,
          size == uncompressedSize,
          let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
    guard kernelCacheCRC32(data) == expectedCRC else { return false }
    // 旧缓存实测通过后补上指纹，下次直接比指纹，不再全文件 CRC。
    writeKernelCacheMeta(for: path, fingerprint: currentFingerprint)
    return true
}


// MARK: - KernelIndex 构建时索引直连下载
// 打包时生成的 KernelIndex.plist 记录了每个 <机型>|<build> 的固件 URL 与
// kernelcache 在 IPSW 中的字节范围。命中时只对苹果 CDN 发一个 Range 请求
// 拉 kernelcache 段，不再运行时查询 api.appledb.dev（国内不可靠）。
// 未命中/失败/校验不过一律返回 false，由调用方回退 grab_kernelcache。
import Compression

private func kernelIndexSysctl(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
    return String(cString: buffer)
}

private func kernelIndexCRC32(_ data: Data) -> UInt32 {
    var table = [UInt32](repeating: 0, count: 256)
    for i in 0..<256 {
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        table[i] = c
    }
    var crc: UInt32 = 0xFFFFFFFF
    for byte in data {
        crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFFFFFF
}


/// 分片下载 delegate：响应头一到就校验。CDN 若忽略 Range 返回 200，
/// 整包 IPSW（数 GB）会被 completion-handler 先下载进内存再判失败，
/// 慢且可能 OOM 闪退。这里非 206 或 Content-Length 超出分片长度
/// 立即取消；累计字节超限也取消。
final class KernelChunkDelegate: NSObject, URLSessionDataDelegate {
    private let lock = NSLock()
    private var handlers: [Int: (Data?, URLResponse?, Error?) -> Void] = [:]
    private var buffers: [Int: Data] = [:]
    private var responses: [Int: URLResponse] = [:]
    private var maxBytes: [Int: Int64] = [:]

    func register(task: URLSessionDataTask, maxBytes limit: Int64, handler: @escaping (Data?, URLResponse?, Error?) -> Void) {
        lock.lock()
        handlers[task.taskIdentifier] = handler
        buffers[task.taskIdentifier] = Data()
        maxBytes[task.taskIdentifier] = limit
        lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        lock.lock()
        let limit = maxBytes[dataTask.taskIdentifier] ?? 0
        responses[dataTask.taskIdentifier] = response
        lock.unlock()
        if status != 206 || (response.expectedContentLength > 0 && response.expectedContentLength > limit) {
            NSLog("[KernelIndex] 分片响应异常 HTTP %d Content-Length %lld，上限 %lld，立即取消", status, response.expectedContentLength, limit)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        buffers[dataTask.taskIdentifier, default: Data()].append(data)
        let overLimit = Int64(buffers[dataTask.taskIdentifier]?.count ?? 0) > (maxBytes[dataTask.taskIdentifier] ?? 0)
        lock.unlock()
        if overLimit { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let handler = handlers.removeValue(forKey: task.taskIdentifier)
        let buffer = buffers.removeValue(forKey: task.taskIdentifier)
        let response = responses.removeValue(forKey: task.taskIdentifier)
        maxBytes.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        handler?(buffer, response, error)
    }
}

func tryKernelIndexDownload(_ outPath: String, isPreload: Bool = false) -> Bool {
    // 三级回退第一级：先短超时拉服务器索引（校验通过才缓存使用），
    // 拉不到用沙盒缓存的服务器索引，再不行用包内索引。
    fetchServerKernelIndex()
    guard let best = bestLocalKernelIndex(),
          let entries = best.index["entries"] as? [String: Any] else {
        NSLog("[KernelIndex] 无可用索引，跳过直连")
        return false
    }
    NSLog("[KernelIndex] 使用%@", best.source)
    var sysinfo = utsname()
    uname(&sysinfo)
    let model = String(bytes: Data(bytes: &sysinfo.machine, count: Int(_SYS_NAMELEN)), encoding: .ascii)?
        .trimmingCharacters(in: .controlCharacters) ?? ""
    guard let build = kernelIndexSysctl("kern.osversion"),
          let entry = entries["\(model)|\(build)"] as? [String: Any],
          let urlString = entry["url"] as? String,
          let url = URL(string: urlString),
          let offset = (entry["offset"] as? NSNumber)?.int64Value,
          let length = (entry["length"] as? NSNumber)?.int64Value,
          let uncompressedSize = (entry["uncompressedSize"] as? NSNumber)?.intValue,
          let expectedCRC = (entry["crc32"] as? NSNumber)?.uint32Value,
          length > 0, uncompressedSize > 0 else {
        NSLog("[KernelIndex] 索引未命中 %@，回退官方源", model)
        return false
    }
    let compression = (entry["compression"] as? NSNumber)?.intValue ?? 8
    NSLog("[KernelIndex] 索引命中 %@|%@，直连苹果 CDN 下载 %lld 字节", model, build, length)

    // 分片并发：单连接碰上 CDN 远节点会慢（实测 26 秒），切 8 片并行
    // Range 下载，每片独立连接、失败/超时换新连接重试，拼回后统一校验。
    let startTime = Date()
    Logger.setKernelDownloadProgress(0)
    var downloadSucceeded = false
    defer { if !downloadSucceeded { Logger.setKernelDownloadProgress(nil) } }
    let chunkSize: Int64 = 2 * 1024 * 1024 + 512 * 1024
    let chunkCount = max(1, min(8, Int((length + chunkSize - 1) / chunkSize)))
    let actualChunkSize = (length + Int64(chunkCount) - 1) / Int64(chunkCount)
    NSLog("[KernelIndex] 分片并发下载：%d 片，每片约 %lld 字节", chunkCount, actualChunkSize)

    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = 240
    config.httpMaximumConnectionsPerHost = 16
    let chunkDelegate = KernelChunkDelegate()
    let session = URLSession(configuration: config, delegate: chunkDelegate, delegateQueue: nil)
    // 按来源注册到预加载器的双槽位：cancelPreload 只真取消预下载
    // session（invalidateAndCancel），避免转正式下载后旧预下载还在
    // 后台抢带宽、覆盖进度；正式下载 session 独立槽位，绝不被误取消。
    KernelPreloader.shared.registerDownloadSession(session, isPreload: isPreload)
    defer { KernelPreloader.shared.unregisterDownloadSession(session, isPreload: isPreload) }

    var chunks = [Data?](repeating: nil, count: chunkCount)
    var chunkTasks = [Int: URLSessionDataTask]()
    var hedgedChunks = Set<Int>()
    let chunksLock = NSLock()
    let group = DispatchGroup()
    let downloadDeadline = Date().addingTimeInterval(210)
    for index in 0..<chunkCount {
        let chunkStart = offset + Int64(index) * actualChunkSize
        let chunkLength = min(actualChunkSize, offset + length - chunkStart)
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            for attempt in 1...3 {
                // 预下载已被本地内核/正式流程取消：不再发新请求。
                if isPreload && KernelPreloader.shared.isCancelled { return }
                // 竞速补发已把本片下完，或整体已超时：不再发新请求。
                // 超时后 session 会被 invalidate，在已失效 session 上建任务不安全。
                chunksLock.lock()
                let alreadyFilled = chunks[index] != nil
                chunksLock.unlock()
                if alreadyFilled || Date() >= downloadDeadline { return }
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                request.setValue("bytes=\(chunkStart)-\(chunkStart + chunkLength - 1)", forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
                let semaphore = DispatchSemaphore(value: 0)
                var resultData: Data?
                var statusCode = 0
                var taskError: Error?
                let task = session.dataTask(with: request)
                chunkDelegate.register(task: task, maxBytes: chunkLength) { data, response, error in
                    resultData = data
                    statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                    taskError = error
                    semaphore.signal()
                }
                chunksLock.lock()
                chunkTasks[index] = task
                chunksLock.unlock()
                task.resume()
                if semaphore.wait(timeout: .now() + 60) == .timedOut {
                    // 单片最多等 60 秒（慢网给足时间，竞速补发会先兜底）；
                    // 超时必须取消任务释放连接，否则挂起的任务会占着连接池，
                    // 后续重试和正式下载都跟着慢（首次网络授权未决时常见）。
                    task.cancel()
                    NSLog("[KernelIndex] 第 %d 片第 %d 次超时，已取消重试", index, attempt)
                    continue
                }
                if statusCode == 206, let data = resultData, data.count == chunkLength {
                    chunksLock.lock()
                    chunks[index] = data
                    chunksLock.unlock()
                    return
                }
                NSLog("[KernelIndex] 第 %d 片第 %d 次失败 HTTP %d %d/%lld error=%@", index, attempt, statusCode, resultData?.count ?? 0, chunkLength, taskError?.localizedDescription ?? "none")
            }
        }
    }
    // 轮询各片已收字节数更新百分比进度（细粒度，不等整片完成）
    var lastSampleTime = Date()
    var lastSampleBytes: Int64 = 0
    var smoothedSpeed: Double = 0
    var maxReceivedSeen: Int64 = 0
    while group.wait(timeout: .now() + 0.2) == .timedOut && Date() < downloadDeadline {
        // 本地内核已可用并取消预下载后，旧线程不能再把进度刷回来。
        if isPreload && KernelPreloader.shared.isCancelled { break }
        chunksLock.lock()
        let rawReceived = chunkTasks.values.reduce(Int64(0)) { $0 + $1.countOfBytesReceived }
        chunksLock.unlock()
        // 分片重试换新任务后计数清零，百分比会倒退；取历史最大值防倒退。
        maxReceivedSeen = max(maxReceivedSeen, rawReceived)
        let received = maxReceivedSeen
        let now = Date()
        let dt = now.timeIntervalSince(lastSampleTime)
        if dt >= 0.5 {
            let instant = Double(max(received - lastSampleBytes, 0)) / dt
            smoothedSpeed = smoothedSpeed == 0 ? instant : smoothedSpeed * 0.6 + instant * 0.4
            lastSampleTime = now
            lastSampleBytes = received
            // detail 节流到 0.5 秒，避免进度卡高频重绘
            Logger.setKernelDownloadDetail(received: min(received, length), total: length, speed: smoothedSpeed)
        }
        Logger.setKernelDownloadProgress(min(Double(received) / Double(length), 0.99))
        // 慢分片竞速补发：过半分片已完成、某片却还没下到一半，
        // 说明它碰上了慢节点。并行补发同一 Range 请求，谁先完成用谁，
        // 取消慢的那个。每片最多补发一次、总共最多补发 2 片，避免浪费带宽。
        if Date().timeIntervalSince(startTime) > 12 {
            chunksLock.lock()
            let completedCount = chunks.filter { $0 != nil }.count
            var hedgeTargets: [Int] = []
            if completedCount >= max(1, chunkCount / 2) && hedgedChunks.count < 2 {
                for index in 0..<chunkCount where chunks[index] == nil && !hedgedChunks.contains(index) {
                    let thisChunkLength = min(actualChunkSize, offset + length - (offset + Int64(index) * actualChunkSize))
                    let got = chunkTasks[index]?.countOfBytesReceived ?? 0
                    if got < thisChunkLength / 2 {
                        hedgedChunks.insert(index)
                        hedgeTargets.append(index)
                        if hedgedChunks.count >= 2 { break }
                    }
                }
            }
            chunksLock.unlock()
            for index in hedgeTargets {
                let chunkStart = offset + Int64(index) * actualChunkSize
                let chunkLength = min(actualChunkSize, offset + length - chunkStart)
                NSLog("[KernelIndex] 第 %d 片明显落后，竞速补发", index)
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                request.setValue("bytes=\(chunkStart)-\(chunkStart + chunkLength - 1)", forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
                let hedgeTask = session.dataTask(with: request)
                chunkDelegate.register(task: hedgeTask, maxBytes: chunkLength) { data, response, _ in
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard code == 206, let data = data, data.count == chunkLength else { return }
                    chunksLock.lock()
                    if chunks[index] == nil {
                        chunks[index] = data
                        let slowTask = chunkTasks[index]
                        chunksLock.unlock()
                        slowTask?.cancel()
                        NSLog("[KernelIndex] 第 %d 片竞速补发胜出", index)
                    } else {
                        chunksLock.unlock()
                    }
                }
                hedgeTask.resume()
            }
        }
    }
    session.invalidateAndCancel()

    guard chunks.allSatisfy({ $0 != nil }) else {
        NSLog("[KernelIndex] 分片下载失败，回退官方源")
        return false
    }
    var payload = Data()
    payload.reserveCapacity(Int(length))
    for chunk in chunks { payload.append(chunk!) }
    guard payload.count == length else {
        NSLog("[KernelIndex] 拼接长度不对 %d/%lld，回退官方源", payload.count, length)
        return false
    }

    let kernel: Data
    if compression == 0 {
        kernel = payload
    } else {
        var dst = Data(count: uncompressedSize)
        let decoded = dst.withUnsafeMutableBytes { dstPtr in
            payload.withUnsafeBytes { srcPtr in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!, uncompressedSize,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!, payload.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == uncompressedSize else {
            NSLog("[KernelIndex] 解压失败 %d/%d", decoded, uncompressedSize)
            return false
        }
        kernel = dst
    }
    guard kernel.count == uncompressedSize, kernelIndexCRC32(kernel) == expectedCRC else {
        NSLog("[KernelIndex] CRC32 校验失败，回退官方源")
        return false
    }
    do {
        try kernel.write(to: URL(fileURLWithPath: outPath), options: .atomic)
        writeKernelCacheMeta(for: outPath, fingerprint: kernelIndexEntryFingerprint(entry))
        downloadSucceeded = true
        Logger.setKernelDownloadProgress(1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if Logger.shared.kernelDownloadProgress == 1 {
                Logger.setKernelDownloadProgress(nil)
            }
        }
        NSLog("[KernelIndex] 直连下载成功 (%.1f MB, %d 片, 耗时 %.1f 秒)", Double(kernel.count) / 1048576.0, chunkCount, Date().timeIntervalSince(startTime))
        return true
    } catch {
        NSLog("[KernelIndex] 写入失败: %@", error.localizedDescription)
        return false
    }
}

// MARK: - KernelPreloader 后台预加载
class KernelPreloader {
    static let shared = KernelPreloader()
    
    private var isPreloading = false
    private var preloadComplete = false
    private var preloadSuccess = false
    private var preloadCancelled = false
    private let lock = NSLock()
    private var retryCount = 0
    private let maxRetries = 3
    // 双槽位：预下载与正式下载 session 分开注册，cancelPreload 只取消
    // 预下载槽。单槽时后注册的正式下载会覆盖预下载，取消预下载可能
    // 误取消正式下载（偶发多等一轮重试）。
    private var preloadDownloadSession: URLSession?
    private var formalDownloadSession: URLSession?

    /// 索引直连下载注册其 session，cancelPreload 时真取消。
    /// grab_kernelcache 是原生调用无法取消，只能靠 publish 守卫防覆盖。
    func registerDownloadSession(_ session: URLSession, isPreload: Bool) {
        lock.lock()
        if isPreload { preloadDownloadSession = session } else { formalDownloadSession = session }
        lock.unlock()
    }

    func unregisterDownloadSession(_ session: URLSession, isPreload: Bool) {
        lock.lock()
        if isPreload {
            if preloadDownloadSession === session { preloadDownloadSession = nil }
        } else if formalDownloadSession === session {
            formalDownloadSession = nil
        }
        lock.unlock()
    }
    
    /// 预下载是否已被取消（本地内核可用或正式流程接管）。
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return preloadCancelled
    }

    /// 当前预加载状态
    var status: (isPreloading: Bool, isComplete: Bool, isSuccess: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (isPreloading, preloadComplete, preloadSuccess)
    }
    
    private init() {}
    
    /// 启动后台预加载
    /// 多次调用安全（自动去重）
    /// 如果 MDC 本地复制可用，则跳过预加载
    func startPreload() {
        lock.lock()
        // MDC 本地可用 → 不需要预加载
        if checkForMDCUnsandbox() {
            NSLog("[KernelPreloader] MDC本地可用，跳过预加载")
            lock.unlock()
            return
        }
        // 已经在预加载 → 不重复启动
        if isPreloading {
            NSLog("[KernelPreloader] 预加载已在进行中，忽略重复调用")
            lock.unlock()
            return
        }
        if kernelCacheIsUsable(kernelPath) {
            NSLog("[KernelPreloader] 内核文件已存在，跳过")
            lock.unlock()
            return
        }
        if preloadComplete && preloadSuccess {
            NSLog("[KernelPreloader] 预加载已完成(success=yes)，跳过")
            lock.unlock()
            return
        }
        if preloadCancelled {
            NSLog("[KernelPreloader] 预加载已被正式流程接管，跳过")
            lock.unlock()
            return
        }
        // 上一轮预加载失败（常见于首次打开网络授权未决时启动、请求全挂）：
        // 允许重新启动。授权通过后 verify/onAppear 会再次调用 startPreload，
        // 不能让失败状态在本次运行内永久毒化预加载。
        if preloadComplete {
            NSLog("[KernelPreloader] 上一轮预加载失败，重新启动")
            preloadComplete = false
            preloadSuccess = false
        }
        isPreloading = true
        retryCount = 0
        lock.unlock()
        
        NSLog("[KernelPreloader] 启动后台预加载")
        doPreload()
    }
    
    /// 实际执行预加载（含重试）
    private func doPreload() {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            NSLog("[KernelPreloader] 开始下载 (尝试 %d/%d)", retryCount + 1, maxRetries)
            var success = tryKernelIndexDownload(kernelPreloadPath, isPreload: true)
            if !success {
                // 索引直连失败常见于首次打开网络信任未决时启动预下载：
                // 此时若直接转入无进度的 grab 回退，用户点安装等待期间
                // 进度为 nil、进度卡不显示（默默运行）。先等几秒重试一次
                // 索引直连（信任通过后大概率成功并实时上报百分比），
                // 仍失败才回退 grab。索引未命中时重试只是本地查表，无代价。
                lock.lock()
                let alreadyTakenOver = preloadComplete
                lock.unlock()
                if !alreadyTakenOver {
                    NSLog("[KernelPreloader] 索引直连失败，3 秒后重试一次再回退")
                    Thread.sleep(forTimeInterval: 3)
                    success = tryKernelIndexDownload(kernelPreloadPath, isPreload: true) || grab_kernelcache(kernelPreloadPath)
                }
            }
            
            lock.lock()
            // Cancellation is logical: an in-flight native download may still finish.
            // Never let that stale worker publish a file over the foreground download.
            guard !preloadComplete else {
                lock.unlock()
                try? fileManager.removeItem(atPath: kernelPreloadPath)
                try? fileManager.removeItem(atPath: kernelPreloadPath + ".meta")
                return
            }
            if success && fileManager.fileExists(atPath: kernelPreloadPath) {
                // Publish the file before exposing completion, under the same lock.
                var published = false
                do {
                    let attrs = try fileManager.attributesOfItem(atPath: kernelPreloadPath)
                    guard let size = attrs[.size] as? UInt64, size > 0 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    if fileManager.fileExists(atPath: kernelPath) {
                        try fileManager.removeItem(atPath: kernelPath)
                    }
                    try fileManager.moveItem(atPath: kernelPreloadPath, toPath: kernelPath)
                    // sidecar 元数据随文件一起发布；grab 回退没写 meta 时补写
                    try? fileManager.removeItem(atPath: kernelPath + ".meta")
                    if fileManager.fileExists(atPath: kernelPreloadPath + ".meta") {
                        try? fileManager.moveItem(atPath: kernelPreloadPath + ".meta", toPath: kernelPath + ".meta")
                    } else {
                        writeKernelCacheMeta(for: kernelPath)
                    }
                    published = true
                    NSLog("[KernelPreloader] 预加载完成 (%.1f MB)", Double(size) / 1048576.0)
                } catch {
                    NSLog("[KernelPreloader] 保存预加载文件失败: %@", error.localizedDescription)
                    try? fileManager.removeItem(atPath: kernelPreloadPath)
                }
                preloadSuccess = published
                preloadComplete = true
                isPreloading = false
                lock.unlock()
                return
            }

            // 失败：清理并决定是否重试
            try? fileManager.removeItem(atPath: kernelPreloadPath)
            retryCount += 1
            
            if retryCount < maxRetries && !preloadComplete {
                NSLog("[KernelPreloader] 预加载失败，%d 秒后重试 (%d/%d)", retryCount * 3, retryCount, maxRetries)
                lock.unlock()
                
                Thread.sleep(forTimeInterval: TimeInterval(retryCount * 3))
                
                lock.lock()
                // 再次检查：如果文件已存在（其他途径获取），停止重试
                if fileManager.fileExists(atPath: kernelPath) || preloadComplete {
                    isPreloading = false
                    lock.unlock()
                    return
                }
                lock.unlock()
                doPreload()
                return
            }
            
            // 所有重试都失败
            NSLog("[KernelPreloader] 预加载失败 (已重试 %d 次)", maxRetries)
            isPreloading = false
            preloadComplete = true
            preloadSuccess = false
            lock.unlock()
        }
    }
    
    /// 等待预加载完成（用户点安装时调用）
    /// - Returns: true = 预加载成功，kernelPath已就绪；false = 预加载失败或超时
    func waitForPreload(timeout: TimeInterval = 120) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            lock.lock()
            let done = preloadComplete || !isPreloading
            let success = preloadSuccess
            lock.unlock()
            
            if done {
                return success && fileManager.fileExists(atPath: kernelPath)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return fileManager.fileExists(atPath: kernelPath)
    }
    
    /// 取消预加载（用户点安装时，预加载还在进行则取消，让正式流程接管）
    func cancelPreload() {
        lock.lock()
        isPreloading = false
        preloadComplete = true
        preloadSuccess = false
        preloadCancelled = true
        retryCount = maxRetries // 阻止重试
        // 只取消预下载槽，正式下载 session 不受影响
        let session = preloadDownloadSession
        preloadDownloadSession = nil
        lock.unlock()
        // 真取消正在跑的索引直连分片任务，释放带宽与连接池，
        // 避免转正式下载后两路并发抢带宽、进度互相覆盖。
        // grab_kernelcache 原生调用无法取消，其结果会被 publish 守卫丢弃。
        session?.invalidateAndCancel()
        // 本地内核已可用/正式流程接管时立即隐藏下载进度条，
        // 不能让已取消的预下载残留百分比一直显示。
        Logger.setKernelDownloadProgress(nil)
        // The worker owns its temporary file and removes it after the native call returns.
    }
}

func checkForMDCUnsandbox() -> Bool {
    return fileManager.fileExists(atPath: docsDir + "/full_disk_access_sandbox_token.txt")
}

func getKernel(_ device: Device) -> Bool {
    // 先刷新服务器索引再判缓存：服务器修了本机条目时，指纹对不上的
    // 旧缓存会被判不可用并重新下载。MDC 本地内核与索引无关，不等网络。
    if !checkForMDCUnsandbox() {
        fetchServerKernelIndex()
    }
    // 最优先：本地获取（MDC/Bundle），秒完成，不需要网络
    if kernelCacheIsUsable(kernelPath) {
        Logger.log("内核缓存已存在")
        KernelPreloader.shared.cancelPreload() // 停止无用的后台下载
        return true
    }
    if fileManager.fileExists(atPath: kernelPath) {
        // 缓存文件残缺/损坏（大小不合理），删掉重新下载，
        // 否则会拿坏文件去初始化漏洞、白白失败。
        NSLog("[KernelCache] 缓存不可用（大小或机型/build 元数据不符），删除重新下载")
        try? fileManager.removeItem(atPath: kernelPath)
        try? fileManager.removeItem(atPath: kernelPath + ".meta")
    }
    
    if fileManager.fileExists(atPath: Bundle.main.path(forResource: "kernelcache", ofType: "") ?? "") {
        do {
            try fileManager.copyItem(atPath: Bundle.main.path(forResource: "kernelcache", ofType: "")!, toPath: kernelPath)
            writeKernelCacheMeta(for: kernelPath)
            if fileManager.fileExists(atPath: kernelPath) {
                Logger.log("已使用捆绑的内核缓存文件")
                KernelPreloader.shared.cancelPreload()
                return true
            }
        } catch {
            Logger.log("复制捆绑内核缓存失败: \(error.localizedDescription)", type: .error)
        }
    }
    
    if MacDirtyCow.supports(device) && checkForMDCUnsandbox() {
        let fd = open(docsDir + "/full_disk_access_sandbox_token.txt", O_RDONLY)
        if fd > 0 {
            let tokenData = get_NSString_from_file(fd)
            sandbox_extension_consume(tokenData)
            let path = get_kernelcache_path()
            do {
                try fileManager.copyItem(atPath: path!, toPath: kernelPath)
                writeKernelCacheMeta(for: kernelPath)
                Logger.log("使用MacDirtyCow获取内核缓存成功")
                KernelPreloader.shared.cancelPreload()
                return true
            } catch {
                Logger.log("复制内核缓存失败: \(error.localizedDescription)", type: .error)
            }
        }
    }
    
    // 本地方式都不可用，再检查预加载结果
    let preloader = KernelPreloader.shared
    let preloadStatus = preloader.status
    
    if preloadStatus.isComplete && preloadStatus.isSuccess && fileManager.fileExists(atPath: kernelPath) && !kernelCacheIsUsable(kernelPath) {
        // 预下载报成功但缓存不可用（grab 回退写出残缺文件等）：删掉走正式下载，
        // 不能只看文件存在就拿去初始化漏洞。
        NSLog("[KernelCache] 预下载缓存不可用，删除转正式下载")
        try? fileManager.removeItem(atPath: kernelPath)
        try? fileManager.removeItem(atPath: kernelPath + ".meta")
    }
    if preloadStatus.isComplete && preloadStatus.isSuccess && kernelCacheIsUsable(kernelPath) {
        // 预加载已完成，直接用，不显示下载进度卡
        Logger.setKernelDownloadProgress(nil)
        if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
           let size = attrs[.size] as? UInt64 {
            let sizeMB = String(format: "%.1f", Double(size) / 1048576.0)
            Logger.log("下载内核完成 (\(sizeMB) MB)", type: .success)
        }
        return true
    }
    
    if preloadStatus.isPreloading {
        // 预加载还在进行中：进度在涨就等它（进度卡同步显示百分比）；
        // 进度为 nil（索引已失败、卡在无进度的 grab 回退/重试里）或
        // 百分比 15 秒不动，说明预加载已挂（首次网络授权未决时启动的
        // 预加载就是这种状态），不要死等 120 秒，立即取消转正式下载，
        // 正式下载会重新走索引直连并显示百分比。
        Logger.log("正在下载内核，请稍后......")
        // 等待预下载期间进度卡必须可见：预下载走索引直连时进度已在
        // 实时上报；若它已转入无进度的 grab 回退，progress 为 nil，
        // 先播种 0% 让卡片显示，避免默默运行无百分比。
        if Logger.shared.kernelDownloadProgress == nil {
            Logger.setKernelDownloadProgress(0)
            // 清掉上一轮残留 detail，避免首轮误判「有进展」干等 15 秒
            Logger.setKernelDownloadDetail(received: 0, total: 0, speed: 0)
        }
        let waitStart = Date()
        var lastReceived: Int64 = Logger.shared.kernelDownloadDetail?.received ?? 0
        var lastProgressChange = Date()
        // 进度在涨就继续等（慢网不截断浪费已下进度），15 秒停滞才转
        // 正式下载；总上限 360 秒兜底，避免极端情况下无限等待。
        while Date().timeIntervalSince(waitStart) < 360 {
            let status = preloader.status
            if status.isComplete || !status.isPreloading { break }
            // 用已收字节数判活（比整数百分比细，慢速下载也不会误判停滞）
            if let detail = Logger.shared.kernelDownloadDetail, detail.received != lastReceived {
                lastReceived = detail.received
                lastProgressChange = Date()
            }
            if Date().timeIntervalSince(lastProgressChange) > 15 {
                NSLog("[KernelPreloader] 预加载进度停滞超过15秒，转正式下载")
                break
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if fileManager.fileExists(atPath: kernelPath) && !kernelCacheIsUsable(kernelPath) {
            // 预下载完成但缓存不可用（残缺文件）：删掉转正式下载
            NSLog("[KernelCache] 预下载缓存不可用，删除转正式下载")
            try? fileManager.removeItem(atPath: kernelPath)
            try? fileManager.removeItem(atPath: kernelPath + ".meta")
        }
        if kernelCacheIsUsable(kernelPath) {
            // 预下载等待期间完成：进度卡显示 100% 后自动消失
            // （grab 回退成功时此前只有播种的 0%，需补齐完成态）
            Logger.setKernelDownloadProgress(1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if Logger.shared.kernelDownloadProgress == 1 {
                    Logger.setKernelDownloadProgress(nil)
                }
            }
            if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
               let size = attrs[.size] as? UInt64 {
                let sizeMB = String(format: "%.1f", Double(size) / 1048576.0)
                Logger.log("下载内核完成 (\(sizeMB) MB)", type: .success)
            }
            return true
        }
        // 预加载失败/停滞/超时，取消并走正式流程
        preloader.cancelPreload()
        Logger.setKernelDownloadProgress(nil)
        Logger.log("正在下载内核，请稍后......")
    } else if preloadStatus.isComplete && !preloadStatus.isSuccess {
        // 预加载已完成但失败，走正式流程
        Logger.log("正在下载内核，请稍后......")
    } else {
        Logger.log("正在下载内核，请稍后......")
    }
    
    Logger.shared.startSuppressing()
    
    // 保持屏幕常亮，防止息屏断网
    DispatchQueue.main.async {
        UIApplication.shared.isIdleTimerDisabled = true
    }
    defer {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
    
    let semaphore = DispatchSemaphore(value: 0)
    var kernelDownloaded = false
    
    // 30秒后如果还没下载成功，显示提示
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
        if !kernelDownloaded {
            NotificationCenter.default.post(name: NSNotification.Name("ShowDownloadHint"), object: nil)
        }
    }
    
    // 文件大小监控只做日志，不再删文件判卡死：索引直连与 grab 回退
    // 都是内存下载完后原子写文件，下载过程中文件大小不变是正常现象，
    // 旧逻辑「3 秒不变删文件重试」会误删刚写好的完整内核、误报卡住。
    // 真卡死由分片超时/预加载停滞判活/正式下载 300 秒超时处理。
    var lastReportedSize: UInt64 = 0
    var progressTimer: DispatchSourceTimer?
    progressTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
    progressTimer?.schedule(deadline: .now() + 3, repeating: .seconds(2))
    progressTimer?.setEventHandler {
        if !kernelDownloaded {
            if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
               let size = attrs[.size] as? UInt64, size > 0, size != lastReportedSize {
                lastReportedSize = size
                NSLog("[KernelDownload] 内核文件已写入 %.1f MB", Double(size) / 1048576.0)
            }
        } else {
            progressTimer?.cancel()
        }
    }
    progressTimer?.resume()
    
    var downloadAttempts = 0
    // 正式下载总预算约 8 分钟：超限明确报错让客户换网重试，
    // 不再理论最坏卡 20 分钟以上才给失败文案。
    let downloadBudgetDeadline = Date().addingTimeInterval(480)
    while true {
        downloadAttempts += 1
        let remaining = downloadBudgetDeadline.timeIntervalSinceNow
        if remaining <= 0 {
            Logger.shared.stopSuppressing()
            Logger.log("内核下载失败，请检查网络：关闭 VPN，切换流量或 WiFi 后重新点击安装", type: .error)
            progressTimer?.cancel()
            Logger.setKernelDownloadProgress(nil)
            return false
        }
        Logger.log("正在下载内核（Apple 官方源）")
        let officialSemaphore = DispatchSemaphore(value: 0)
        var officialDone = false
        var officialSuccess = false

        DispatchQueue.global().async {
            officialSuccess = tryKernelIndexDownload(kernelPath) || grab_kernelcache(kernelPath)
            if officialSuccess {
                // grab 回退没写 meta 时补写，绑定当前机型/build
                writeKernelCacheMeta(for: kernelPath)
            }
            officialDone = true
            officialSemaphore.signal()
        }

        // 单次最多等 240 秒；超时但后台还在跑时不并发开新一轮
        // （两路抢带宽），等它结束或总预算耗尽为止。
        _ = officialSemaphore.wait(timeout: .now() + min(240, remaining))
        if !officialDone {
            let extraWait = downloadBudgetDeadline.timeIntervalSinceNow
            if extraWait > 0 {
                _ = officialSemaphore.wait(timeout: .now() + extraWait)
            }
        }

        if officialDone && officialSuccess && kernelCacheIsUsable(kernelPath) {
            progressTimer?.cancel()
            Logger.shared.stopSuppressing()
            if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
               let size = attrs[.size] as? UInt64 {
                let sizeMB = String(format: "%.1f", Double(size) / 1048576.0)
                Logger.log("内核下载成功 (\(sizeMB) MB)", type: .success)
            }
            kernelDownloaded = true
            return true
        }

        // 失败文案要让客户看见：正式下载期间日志被抑制，先临时解除。
        Logger.shared.stopSuppressing()
        if downloadAttempts >= 5 || Date() >= downloadBudgetDeadline {
            Logger.log("内核下载失败，请检查网络：关闭 VPN，切换流量或 WiFi 后重新点击安装", type: .error)
            progressTimer?.cancel()
            Logger.setKernelDownloadProgress(nil)
            return false
        }
        if !officialDone {
            Logger.log("下载超时，正在自动重试（\(downloadAttempts)/5）。如多次失败，请关闭 VPN、切换流量或 WiFi", type: .warning)
        } else {
            Logger.log("下载失败，正在自动重试（\(downloadAttempts)/5）。请检查网络，关闭 VPN 或切换流量/WiFi", type: .warning)
        }
        Logger.shared.startSuppressing()
        try? fileManager.removeItem(atPath: kernelPath)
        try? fileManager.removeItem(atPath: kernelPath + ".meta")
        Thread.sleep(forTimeInterval: 3)
    }
}


func cleanupPrivatePreboot() -> Bool {
    let fileManager = FileManager.default
    do {
        try fileManager.removeItem(atPath: "/private/preboot/tmp")
    } catch let e {
        print("Failed to remove /private/preboot/tmp! \(e.localizedDescription)")
        return false
    }
    return true
}

func selectExploit(_ device: Device) -> KernelExploit {
    let flavour = (TIXDefaults().string(forKey: "exploitFlavour") ?? (darksword.supports(device) ? "darksword" : (physpuppet.supports(device) ? "physpuppet" : "landa")))
    if flavour == "landa" { return landa }
    if flavour == "physpuppet" { return physpuppet }
    if flavour == "smith" { return smith }
    if flavour == "darksword" { return darksword }
    return landa
}

func getCandidates() -> [InstalledApp] {
    var apps = [InstalledApp]()
    for candidate in persistenceHelperCandidates {
        if candidate.isInstalled { apps.append(candidate) }
    }
    return apps
}

func tryInstallPersistenceHelper(_ candidates: [InstalledApp]) -> Bool {
    for candidate in candidates {
        Logger.log("正在尝试安装持久性助手到 \(candidate.displayName)")
        if install_persistence_helper(candidate.bundleIdentifier) {
            Logger.log("成功安装持久性助手到 \(candidate.displayName)！", type: .success)
            return true
        }
        Logger.log("安装失败，尝试下一个应用", type: .error)
    }
    Logger.log("所有应用都安装失败", type: .error)
    return false
}

func robustInitialiseKernelInfo(_ kernelPath: String, _ iOS14: Bool) -> Bool {
    for attempt in 1...3 {
        Logger.log("正在查找内核漏洞 (尝试 \(attempt)/3)")
        if initialise_kernel_info(kernelPath, iOS14) {
            Logger.log("查找内核漏洞成功")
            return true
        }
        Logger.log("查找内核漏洞失败，将尝试重试", type: .error)
        sleep(1)
    }
    Logger.log("查找内核漏洞失败，已尝试3次", type: .error)
    return false
}

@discardableResult
func doDirectInstall(_ device: Device) async -> Bool {
    
    let exploit = selectExploit(device)
    
    let iOS14 = device.version < Version("15.0")
    let supportsFullPhysRW = !(device.cpuFamily == .A8 && device.version > Version("15.1.1")) && ((device.isArm64e && device.version >= Version(major: 15, minor: 2)) || (!device.isArm64e && device.version >= Version("15.0")))
    
    Logger.log("正运行在 \(device.modelIdentifier) 设备上的 iOS 版本为 \(device.version.readableString)")
    
    if !iOS14 {
        if !(getKernel(device)) {
            Logger.log("获取内核漏洞失败", type: .error)
            return false
        }
    }
    
    Logger.log("正在查找内核漏洞")
    if !robustInitialiseKernelInfo(kernelPath, iOS14) {
        Logger.log("查找内核漏洞失败", type: .error)
        return false
    }
    
    Logger.log("正在利用内核 (\(exploit.name)) 漏洞")
    if !exploit.initialise() {
        Logger.log("利用内核漏洞失败", type: .error)
        return false
    }
    Logger.log("成功利用内核漏洞", type: .success)
    post_kernel_exploit(iOS14)
    
    var trollstoreTarData: Data?
    // 在解除沙盒之前，将加密的 tar 解密到内存
    if let decryptedData = decryptTarToData() {
        trollstoreTarData = decryptedData
    } else if FileManager.default.fileExists(atPath: docsDir + "/TrollStore.tar") {
        trollstoreTarData = try? Data(contentsOf: docsURL.appendingPathComponent("TrollStore.tar"))
    }
    
    if supportsFullPhysRW {
        if device.isArm64e {
            Logger.log("正在绕过 PPL (\(dmaFail.name))")
            if !dmaFail.initialise() {
                Logger.log("绕过 PPL 失败", type: .error)
                return false
            }
            Logger.log("成功绕过 PPL", type: .success)
        }
        
        if #available(iOS 16, *) {
            libjailbreak_kalloc_pt_init()
        }
        
        if !build_physrw_primitive() {
            Logger.log("构建硬件读写条件失败", type: .error)
            return false
        }
        
        if device.isArm64e {
            if !dmaFail.deinitialise() {
                Logger.log("初始化 \(dmaFail.name) 失败", type: .error)
                return false
            }
        }
        
        if !exploit.deinitialise() {
            Logger.log("初始化 \(exploit.name) 失败", type: .error)
            return false
        }
        
        Logger.log("正在解除沙盒")
        if !unsandbox() {
            Logger.log("解除沙盒失败", type: .error)
            return false
        }
        
        Logger.log("提升权限")
        if !get_root_pplrw() {
            Logger.log("提升权限失败", type: .error)
            return false
        }
        if !platformise() {
            Logger.log("平台化失败", type: .error)
            return false
        }
    } else {
        
        Logger.log("解除沙盒并提升权限中")
        if !get_root_krw(iOS14) {
            Logger.log("解除沙盒并提升权限失败", type: .error)
            return false
        }
    }
    
    remount_private_preboot()
    
    // Write kami+markcode file for TrollStore to read (we have root now)
    // Use only POSIX calls to avoid Foundation issues in privileged context
    if let savedKami = UserDefaults.standard.string(forKey: "last_kami"), !savedKami.isEmpty {
        let markcode = getDeviceCode()
        let content = savedKami + "|" + markcode
        let kamiPath = "/var/mobile/Library/Caches/jumo_kami.txt"
        content.withCString { ptr in
            let fd = open(kamiPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            if fd >= 0 {
                write(fd, ptr, strlen(ptr))
                close(fd)
                chmod(kamiPath, 0o644)
                chown(kamiPath, 501, 501) // mobile:mobile
    // Logger.log removed - hide kami file details
            } else {
                Logger.log("Failed to write kami file", type: .error)
            }
        }
    }
        
    if let data = trollstoreTarData {
        do {
            if !FileManager.default.fileExists(atPath: "/private/preboot/tmp") {
                try FileManager.default.createDirectory(atPath: "/private/preboot/tmp", withIntermediateDirectories: true)
            }
            try data.write(to: URL(fileURLWithPath: "/private/preboot/tmp/TrollStore.tar"))
            Logger.log("TrollStore.tar 写入成功 (\(data.count) bytes)", type: .success)
        } catch {
            Logger.log("写入 TrollStore.tar 失败: \(error.localizedDescription)", type: .error)
            // 备用方案：用 POSIX 写
            let wrPath = "/private/preboot/tmp/TrollStore.tar"
            data.withUnsafeBytes { ptr in
                let fd = open(wrPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                if fd >= 0 {
                    write(fd, ptr.baseAddress, data.count)
                    close(fd)
                    Logger.log("TrollStore.tar POSIX 写入成功", type: .success)
                } else {
                    Logger.log("TrollStore.tar POSIX 写入也失败 (fd=\(fd))", type: .error)
                }
            }
        }
    }
    
    let useLocalCopy = FileManager.default.fileExists(atPath: "/private/preboot/tmp/TrollStore.tar")

    if !fileManager.fileExists(atPath: "/private/preboot/tmp/trollstorehelper") {
        Logger.log("正在获取 TrollStore.tar")
        if !extractTrollStore(useLocalCopy) {
            Logger.log("获取 TrollStore.tar 失败", type: .error)
            return false
        }
    }
    
    let newCandidates = getCandidates()
    persistenceHelperCandidates = newCandidates
    
    if !tryInstallPersistenceHelper(newCandidates) {
        Logger.log("无法安装持久性助手", type: .error)
    }
    
    Logger.log("正在安装 TrollStore")
        let tarFilePath = useLocalCopy ? "/private/preboot/tmp/TrollStore.tar" : ""
    if !useLocalCopy, !FileManager.default.fileExists(atPath: tarFilePath) {
        Logger.log("获取 TrollStore.tar 失败", type: .error)
        return false
    }
    if !install_trollstore(useLocalCopy ? "/private/preboot/tmp/TrollStore.tar" : Bundle.main.bundlePath + "/TrollStore.tar") {
        Logger.log("安装 TrollStore 失败", type: .error)
    } else {
        Logger.log("成功安装 TrollStore！", type: .success)
        Logger.log("巨魔已安装成功，返回桌面查找大头巨魔！", type: .success)
        Logger.log("如无显示-请在桌面下拉搜索troll(没有的话重启一下)", type: .warning)
    }
    
    if !cleanupPrivatePreboot() {
        Logger.log("清除 /private/preboot 失败", type: .error)
    }
    
    if !supportsFullPhysRW {
        if !drop_root_krw(iOS14) {
            Logger.log("降低root权限失败", type: .error)
            return false
        }
        if !exploit.deinitialise() {
            Logger.log("初始化 \(exploit.name) 失败", type: .error)
            return false
        }
    }
    
    return true
}

func doIndirectInstall(_ device: Device, onHelperInstalled: ((String, String) -> Void)? = nil) async -> Bool {
    let exploit = selectExploit(device)
    
    Logger.log("正运行在 \(device.modelIdentifier) 设备上的 iOS 版本为 \(device.version.readableString)")
    
    if !extractTrollStoreIndirect() {
        return false
    }
    defer {
        cleanupIndirectInstall()
    }
    
    if !(getKernel(device)) {
        Logger.log("获取内核失败", type: .error)
        return false
    }
    
    Logger.log("正在查找内核漏洞")
    if !robustInitialiseKernelInfo(kernelPath, false) {
        Logger.log("查找内核漏洞失败", type: .error)
        return false
    }
    
    Logger.log("正在利用内核漏洞 (\(exploit.name))")
    if !exploit.initialise() {
        Logger.log("利用内核漏洞失败", type: .error)
        return false
    }
    defer {
        if !exploit.deinitialise() {
            Logger.log("初始化 \(exploit.name) 失败", type: .error)
        }
    }
    Logger.log("成功利用内核", type: .success)
    post_kernel_exploit(false)
    
    let apps = get_installed_apps() as? [String]
    var candidates = [InstalledApp]()
    for app in apps ?? [String]() { print(app) }
    // Use the same candidate priority as direct installation, regardless of directory order.
    for candidate in persistenceHelperCandidates {
        guard let app = apps?.first(where: { ($0 as NSString).lastPathComponent == candidate.bundleName + ".app" }) else { continue }
        var installedCandidate = candidate
        installedCandidate.isInstalled = true
        installedCandidate.bundlePath = "/var/containers/Bundle/Application/" + app
        candidates.append(installedCandidate)
    }
    
    persistenceHelperCandidates = candidates
    
    if let firstCandidate = candidates.first {
        Logger.log("正在自动注入持久性助手到 \(firstCandidate.displayName)")
        let pathToInstall = firstCandidate.bundlePath!
        var success = false
        if !install_persistence_helper_via_vnode(pathToInstall) {
            Logger.log("安装持久性助手失败", type: .error)
            Logger.log("重启手机后，请再来点击安装！", type: .warning)
            Logger.log("5秒后注销...", type: .warning)
            DispatchQueue.global().async {
                sleep(5)
                restartBackboard()
            }
        } else {
            Logger.log("成功安装持久性助手！", type: .success)
            success = true
        }
        
        if success {
            await MainActor.run {
                onHelperInstalled?(firstCandidate.displayName, firstCandidate.bundleIdentifier)
            }
        }
        return success
    }
    
    Logger.log("未找到可用的应用来安装持久性助手", type: .error)
    return false
}


