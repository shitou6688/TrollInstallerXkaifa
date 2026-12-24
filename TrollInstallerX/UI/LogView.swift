import SwiftUI

struct StdoutLog: Identifiable, Equatable {
    let message: String
    let id = UUID()
}

struct LogView: View {
    @StateObject var logger = Logger.shared
    @Binding var installationFinished: Bool
    
    @AppStorage("verbose", store: TIXDefaults()) var verbose: Bool = false
    
    let pipe = Pipe()
    let sema = DispatchSemaphore(value: 0)
    @State private var stdoutString = ""
    @State private var stdoutItems = [StdoutLog]()
    
    @State var verboseID = UUID()
    
    var body: some View {
        GeometryReader { geometry in
            ZStack {
            VStack(spacing: 8) {
            // 进度卡固定在日志区顶部，不随日志滚动隐藏：
            // 点安装等待预下载时也能一直看到百分比。
            if let progress = logger.kernelDownloadProgress {
                KernelDownloadCard(progress: progress, detail: logger.kernelDownloadDetail)
                    .padding(.horizontal, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    if verbose {
                        ForEach(stdoutItems) { item in
                            HStack {
                                Text(item.message)
                                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                                    .multilineTextAlignment(.leading)
                                    .foregroundColor(.white)
                                    .id(item.id)
                                Spacer()
                            }
                            .frame(width: geometry.size.width)
                        }
                        .onChange(of: stdoutItems) { _ in
                            DispatchQueue.main.async {
                                proxy.scrollTo(stdoutItems.last!.id, anchor: .bottom)
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            Spacer()
                            ForEach(Array(logger.logItems.enumerated()), id: \.element.id) { index, log in
                                StepCardView(
                                    index: index,
                                    log: log,
                                    isLast: index == logger.logItems.count - 1
                                )
                                .id(log.id)
                                .padding(.horizontal, 6)
                                .transition(.asymmetric(
                                    insertion: .move(edge: .bottom).combined(with: .opacity),
                                    removal: .opacity
                                ))
                            }
                        }
                        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: logger.logItems.count)
                        .onChange(of: geometry.size.height) { _ in
                            DispatchQueue.main.async {
                                withAnimation {
                                    proxy.scrollTo(logger.logItems.last?.id, anchor: .bottom)
                                }
                            }
                        }
                        .onChange(of: logger.logItems) { _ in
                            DispatchQueue.main.async {
                                withAnimation {
                                    proxy.scrollTo(logger.logItems.last?.id, anchor: .bottom)
                                }
                            }
                        }
                    }
                }
                .onAppear {
                    if verbose {
                        pipe.fileHandleForReading.readabilityHandler = { fileHandle in
                            let data = fileHandle.availableData
                            if data.isEmpty  {
                                fileHandle.readabilityHandler = nil
                                sema.signal()
                            } else {
                                if let text = String(data: data, encoding: .utf8) {
                                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmed.isEmpty {
                                        stdoutString += text
                                        stdoutItems.append(StdoutLog(message: text))
                                    }
                                }
                            }
                        }
                        print("Redirecting stdout")
                        setvbuf(stdout, nil, _IONBF, 0)
                        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
                    }
                }
            }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: logger.kernelDownloadProgress == nil)
            .contextMenu {
                Button {
                    UIPasteboard.general.string = verbose ? stdoutString : Logger.shared.logString
                } label: {
                    Label("复制到剪贴板", systemImage: "doc.on.doc")
                }
            }
            }
        }
    }
}


// MARK: - 内核下载进度卡片

struct KernelDownloadCard: View {
    let progress: Double
    let detail: (received: Int64, total: Int64, speed: Double)?

    private let accent = Color(red: 80.0 / 255, green: 231.0 / 255, blue: 246.0 / 255)
    private let gradient = LinearGradient(
        colors: [Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 80.0 / 255, green: 231.0 / 255, blue: 246.0 / 255)],
        startPoint: .leading, endPoint: .trailing)

    private func mb(_ bytes: Int64) -> String {
        String(format: "%.1f", Double(bytes) / 1024 / 1024)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(gradient).frame(width: 38, height: 38)
                        .shadow(color: Color(red: 0.23, green: 0.51, blue: 0.96).opacity(0.45), radius: 10, x: 0, y: 4)
                    Image(systemName: "arrow.down")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(progress >= 1 ? "内核下载完成" : "正在下载内核")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                    Text("请保持网络畅通，不要关闭应用")
                        .font(.system(size: 12, weight: .regular, design: .rounded))
                        .foregroundColor(.white.opacity(0.55))
                }
                Spacer()
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundColor(accent)
                    .modifier(NumericTextTransition())
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.10))
                    Capsule().fill(gradient)
                        .frame(width: max(geo.size.width * progress, progress > 0 ? 8 : 0))
                        .shadow(color: accent.opacity(0.55), radius: 6, x: 0, y: 0)
                }
            }
            .frame(height: 8)
            .animation(.easeOut(duration: 0.35), value: progress)
            if let detail = detail, detail.total > 0 {
                HStack {
                    Text("\(mb(detail.received)) MB / \(mb(detail.total)) MB")
                    Spacer()
                    // 预计剩余时间：速度太低时估算不准，不显示假数字
                    if progress < 1, detail.speed > 200 * 1024 {
                        let remainSeconds = Double(detail.total - detail.received) / detail.speed
                        if remainSeconds >= 1 && remainSeconds <= 600 {
                            Text(remainSeconds < 60
                                 ? "约剩 \(Int(remainSeconds.rounded())) 秒"
                                 : "约剩 \(Int((remainSeconds / 60).rounded())) 分钟")
                        }
                    }
                    if detail.speed > 0 && progress < 1 {
                        Text(String(format: "%.1f MB/s", detail.speed / 1024 / 1024))
                    }
                }
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundColor(.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [Color.white.opacity(0.05), Color.clear],
                                         startPoint: .top, endPoint: .center))
            }
        )
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(Color.white.opacity(0.12), lineWidth: 1))
    }
}

// MARK: - 步骤卡片视图

struct StepCardView: View {
    let index: Int
    let log: LogItem
    let isLast: Bool
    
    // iOS 26 超通透玻璃
    private let cardBg = Color.white.opacity(0.05)
    private let cardBorder = Color.white.opacity(0.10)
    
    private var stepColor: Color {
        switch log.type {
        case .success:
            return Color(red: 0.20, green: 0.78, blue: 0.35)
        case .warning:
            return Color.orange
        case .error:
            return Color.red
        case .info:
            return Color(red: 0.35, green: 0.60, blue: 0.95)
        }
    }
    
    private var iconName: String {
        switch log.type {
        case .success:
            return "checkmark.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "xmark.circle.fill"
        case .info:
            return "arrow.right.circle.fill"
        }
    }
    
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 14))
                .foregroundColor(stepColor)
            
            Text(log.message)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundColor(.white.opacity(0.92))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(cardBg)
                // 顶部微高光
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(
                        colors: [Color.white.opacity(0.04), Color.clear],
                        startPoint: .top, endPoint: .center
                    ))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(cardBorder, lineWidth: 1)
        )
        .padding(.bottom, isLast ? 0 : 8)
    }
}

// contentTransition(.numericText()) 仅 iOS 16+ 可用，低版本降级为普通文本更新
private struct NumericTextTransition: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.contentTransition(.numericText())
        } else {
            content
        }
    }
}
