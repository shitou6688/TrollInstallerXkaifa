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

// MARK: - KernelPreloader 后台预加载
class KernelPreloader {
    static let shared = KernelPreloader()
    
    private var isPreloading = false
    private var preloadComplete = false
    private var preloadSuccess = false
    private let lock = NSLock()
    private var retryCount = 0
    private let maxRetries = 3
    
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
        // 已完成或正式文件已存在 → 跳过
        guard !preloadComplete && !fileManager.fileExists(atPath: kernelPath) else {
            if preloadComplete {
                NSLog("[KernelPreloader] 预加载已完成(success=%@)，跳过", preloadSuccess ? "yes" : "no")
            }
            if fileManager.fileExists(atPath: kernelPath) {
                NSLog("[KernelPreloader] 内核文件已存在，跳过")
            }
            lock.unlock()
            return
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
            let success = grab_kernelcache(kernelPreloadPath)
            
            lock.lock()
            if success && fileManager.fileExists(atPath: kernelPreloadPath) {
                // 成功：原子移动到正式路径
                isPreloading = false
                preloadComplete = true
                preloadSuccess = true
                lock.unlock()
                
                try? fileManager.removeItem(atPath: kernelPath)
                do {
                    try fileManager.moveItem(atPath: kernelPreloadPath, toPath: kernelPath)
                    if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
                       let size = attrs[.size] as? UInt64 {
                        let sizeMB = String(format: "%.1f", Double(size) / 1048576.0)
                        NSLog("[KernelPreloader] 预加载完成 (%@ MB)", sizeMB)
                    }
                } catch {
                    NSLog("[KernelPreloader] 移动预加载文件失败: %@", error.localizedDescription)
                    try? fileManager.removeItem(atPath: kernelPreloadPath)
                    lock.lock()
                    preloadSuccess = false
                    lock.unlock()
                }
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
        retryCount = maxRetries // 阻止重试
        lock.unlock()
        // 清理预加载临时文件
        try? fileManager.removeItem(atPath: kernelPreloadPath)
    }
}

func checkForMDCUnsandbox() -> Bool {
    return fileManager.fileExists(atPath: docsDir + "/full_disk_access_sandbox_token.txt")
}

func getKernel(_ device: Device) -> Bool {
    // 最优先：本地获取（MDC/Bundle），秒完成，不需要网络
    if fileManager.fileExists(atPath: kernelPath) {
        Logger.log("内核缓存已存在")
        KernelPreloader.shared.cancelPreload() // 停止无用的后台下载
        return true
    }
    
    if fileManager.fileExists(atPath: Bundle.main.path(forResource: "kernelcache", ofType: "") ?? "") {
        do {
            try fileManager.copyItem(atPath: Bundle.main.path(forResource: "kernelcache", ofType: "")!, toPath: kernelPath)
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
    
    if preloadStatus.isComplete && preloadStatus.isSuccess && fileManager.fileExists(atPath: kernelPath) {
        // 预加载已完成，直接用
        if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
           let size = attrs[.size] as? UInt64 {
            let sizeMB = String(format: "%.1f", Double(size) / 1048576.0)
            Logger.log("下载内核完成 (\(sizeMB) MB)", type: .success)
        }
        return true
    }
    
    if preloadStatus.isPreloading {
        // 预加载还在进行中，等待它完成
        Logger.log("正在下载内核，请稍后......")
        if preloader.waitForPreload(timeout: 120) && fileManager.fileExists(atPath: kernelPath) {
            if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
               let size = attrs[.size] as? UInt64 {
                let sizeMB = String(format: "%.1f", Double(size) / 1048576.0)
                Logger.log("下载内核完成 (\(sizeMB) MB)", type: .success)
            }
            return true
        }
        // 预加载失败或超时，取消并走正式流程
        preloader.cancelPreload()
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
    
    // 每1.5秒监控下载进度 + 检测卡死
    var lastReportedSize: UInt64 = 0
    var lastSizeChangeTime = Date()
    let estimatedTotalMB: Double = 25.0
    var progressTimer: DispatchSourceTimer?
    progressTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
    progressTimer?.schedule(deadline: .now() + 3, repeating: .seconds(2))
    progressTimer?.setEventHandler {
        if !kernelDownloaded {
            if fileManager.fileExists(atPath: kernelPath) {
                if let attrs = try? fileManager.attributesOfItem(atPath: kernelPath),
                   let size = attrs[.size] as? UInt64, size > 0 {
                    if size != lastReportedSize {
                        // 文件在增长，更新进度
                        lastReportedSize = size
                        lastSizeChangeTime = Date()
                        let sizeMB = Double(size) / 1048576.0
                        let sizeStr = String(format: "%.1f", sizeMB)
                        let percent = min(Int(sizeMB / estimatedTotalMB * 100), 99)
                        Logger.log("📥 下载进度: \(percent)% (\(sizeStr) MB)")
                    } else if Date().timeIntervalSince(lastSizeChangeTime) > 3.0 {
                        // 文件超过3秒没变化，卡住了 → 删掉重新下载
                        Logger.log("⚠️ 下载卡住，自动重试中...", type: .warning)
                        try? fileManager.removeItem(atPath: kernelPath)
                        lastReportedSize = 0
                        lastSizeChangeTime = Date()
                    }
                }
            }
        } else {
            progressTimer?.cancel()
        }
    }
    progressTimer?.resume()
    
    while true {
        // 本地方式已在函数开头检查过，这里只处理网络下载
        
        // Apple 官方源 grab_kernelcache（300 秒超时）
        Logger.log("正在下载内核（Apple 官方源）")
        let officialSemaphore = DispatchSemaphore(value: 0)
        var officialDone = false
        var officialSuccess = false

        DispatchQueue.global().async {
            officialSuccess = grab_kernelcache(kernelPath)
            officialDone = true
            officialSemaphore.signal()
        }

        let officialWait = officialSemaphore.wait(timeout: .now() + 300)

        if officialDone && officialSuccess && fileManager.fileExists(atPath: kernelPath) {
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

        if !officialDone {
            Logger.log("下载超时，请关机重启设备后再来点击安装！", type: .warning)
        } else {
            Logger.log("官方源下载失败，将重试...", type: .warning)
        }
        try? fileManager.removeItem(atPath: kernelPath)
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

func doIndirectInstall(_ device: Device) async -> Bool {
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
    var exploitActive = true
    defer {
        if exploitActive && !exploit.deinitialise() {
            Logger.log("清理 \(exploit.name) 失败，请正常关机重启后再操作", type: .error)
        }
    }
    Logger.log("成功利用内核", type: .success)
    post_kernel_exploit(false)
    
    guard let apps = get_installed_apps() as? [String] else {
        Logger.log("读取应用列表失败，请正常关机重启后重试", type: .error)
        return false
    }
    var candidates = [InstalledApp]()
    // Keep the configured priority (Tips, Measure, Compass...), not filesystem order.
    for candidate in persistenceHelperCandidates {
        if let app = apps.first(where: { ($0 as NSString).lastPathComponent == candidate.bundleName + ".app" }) {
            var installed = candidate
            installed.isInstalled = true
            installed.bundlePath = "/var/containers/Bundle/Application/" + app
            candidates.append(installed)
        }
    }
    
    persistenceHelperCandidates = candidates
    
    var existingPath: UnsafePointer<CChar>? = nil
    let helperStatus = is_persistence_helper_installed(&existingPath)
    guard helperStatus >= 0 else {
        Logger.log("检查已有助手失败，请正常关机重启后再操作", type: .error)
        return false
    }
    let hasExistingHelper = helperStatus == 1
    var target = candidates.first
    if hasExistingHelper, let path = existingPath {
        let bundleName = String(cString: path)
        guard let existing = candidates.first(where: { $0.bundleName + ".app" == bundleName }) else {
            Logger.log("已存在持久性助手（\(bundleName)），请先打开它继续安装，避免重复注入", type: .warning)
            return false
        }
        target = existing
        Logger.log("检测到已有助手，将校验并保留原始备份")
    }
    if let firstCandidate = target {
        Logger.log("正在自动注入持久性助手到 \(firstCandidate.displayName)")
        let pathToInstall = firstCandidate.bundlePath!
        if !install_persistence_helper_via_vnode(pathToInstall) {
            Logger.log("安装持久性助手失败", type: .error)
            Logger.log(persistence_helper_last_error() ?? "请正常关机重启后重试", type: .error)
            return false
        }
        // Finish kernel cleanup before allowing the user to restart the desktop.
        exploitActive = false
        guard exploit.deinitialise() else {
            Logger.log("助手文件已写入，但安装环境清理失败，请正常关机重启后打开“\(firstCandidate.displayName)”", type: .error)
            return false
        }
        UserDefaults.standard.set(firstCandidate.displayName, forKey: "indirectInstallHelperName")
        Logger.log("持久性助手文件已替换并校验完成：\(firstCandidate.displayName)", type: .success)
        Logger.log("请阅读下一步说明，点击“我已了解，注销桌面”后，再打开“\(firstCandidate.displayName)”继续安装")
        return true
    }
    
    Logger.log("未找到可用的应用来安装持久性助手", type: .error)
    return false
}

