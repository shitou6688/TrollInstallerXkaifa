//
//  Logger.swift
//  TrollInstallerX
//
//  Created by Alfie on 22/03/2024.
//

import SwiftUI
import Foundation

enum LogType {
    case success
    case warning
    case error
    case info
}

struct LogItem: Identifiable, Equatable {
    let message: String
    let type: LogType
    let date: Date = Date()
    var id = UUID()
    
    var image: String {
        switch self.type {
        case .success:
            return "checkmark"
        case .warning:
            return "exclamationmark.triangle"
        case .error:
            return "xmark"
        case .info:
            return "info"
        }
    }
    
    var colour: Color {
        switch self.type {
        case .success:
            return .init(hex: 0x08d604)
        case .warning:
            return .yellow
        case .error:
            return .red
        case .info:
            return .white
        }
    }
}

class Logger: ObservableObject {
    @Published var logString: String = ""
    @Published var logItems: [LogItem] = [LogItem]()
    /// 内核下载进度 0...1，nil = 不显示（未下载或回退官方源进度不可知）
    @Published var kernelDownloadProgress: Double? = nil
    /// 已下载/总字节与速度（字节/秒），供进度卡显示
    @Published var kernelDownloadDetail: (received: Int64, total: Int64, speed: Double)? = nil
    
    static var shared = Logger()
    
    var suppressing = false
    private var savedStdoutFd: Int32 = -1

    func startSuppressing() {
        guard !suppressing else { return }
        suppressing = true
        savedStdoutFd = Darwin.dup(STDOUT_FILENO)
        let devnull = Darwin.open("/dev/null", O_WRONLY)
        if devnull >= 0 {
            _ = Darwin.dup2(devnull, STDOUT_FILENO)
            Darwin.close(devnull)
        }
    }

    func stopSuppressing() {
        guard suppressing else { return }
        suppressing = false
        if savedStdoutFd >= 0 {
            _ = Darwin.dup2(savedStdoutFd, STDOUT_FILENO)
            Darwin.close(savedStdoutFd)
            savedStdoutFd = -1
        }
    }

    /// 更新内核下载进度。不受 suppressing 影响，正式下载抑制日志时也能显示。
    static func setKernelDownloadDetail(received: Int64, total: Int64, speed: Double) {
        DispatchQueue.main.async {
            shared.kernelDownloadDetail = (received, total, speed)
        }
    }

    static func setKernelDownloadProgress(_ progress: Double?) {
        DispatchQueue.main.async {
            if let progress = progress {
                let clamped = min(max(progress, 0), 1)
                // 只在整数百分比变化时刷新，避免频繁重绘
                if let current = shared.kernelDownloadProgress,
                   Int(current * 100) == Int(clamped * 100), clamped < 1 {
                    return
                }
                shared.kernelDownloadProgress = clamped
            } else {
                shared.kernelDownloadProgress = nil
                shared.kernelDownloadDetail = nil
            }
        }
    }

    static func log(_ logMessage: String, type: LogType? = .info) {
        let newItem = LogItem(message: logMessage, type: type ?? .info)
        if shared.suppressing { return }
        print(logMessage)
        UIImpactFeedbackGenerator().impactOccurred()
        DispatchQueue.main.async {
            shared.logItems.append(newItem)
            shared.logString.append(logMessage + "\n")
            shared.logItems.sort(by: { $0.date < $1.date })
        }
    }
}
