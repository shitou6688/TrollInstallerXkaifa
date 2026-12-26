//
// LaunchView.swift
// TrollInstallerX
//
// Created by Alfie on 22/03/2024.
//

import SwiftUI
import UIKit
import Security

// MARK: - 设备码持久化（Keychain 跨重装保持，企业签有效）
func saveDeviceCodeToKeychain(_ code: String) {
    let data = code.data(using: .utf8)!
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrAccount as String: "com.trollinstaller.devicecode",
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
    ]
    SecItemDelete(query as CFDictionary)
    SecItemAdd(query as CFDictionary, nil)
}

func loadDeviceCodeFromKeychain() -> String? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrAccount as String: "com.trollinstaller.devicecode",
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data,
          let code = String(data: data, encoding: .utf8), !code.isEmpty else {
        return nil
    }
    return code
}

func getDeviceCode() -> String {
    // 优先从 Keychain 读取（重装后还在）
    if let saved = loadDeviceCodeFromKeychain(), !saved.isEmpty {
        return saved
    }
    // 尝试读序列号
    var size: Int = 0
    sysctlbyname("hw.serialnumber", nil, &size, nil, 0)
    if size > 0 {
        var buf = [Int8](repeating: 0, count: size)
        sysctlbyname("hw.serialnumber", &buf, &size, nil, 0)
        let serial = String(cString: buf).trimmingCharacters(in: .controlCharacters)
        if !serial.isEmpty {
            saveDeviceCodeToKeychain(serial)
            return serial
        }
    }
    // 用 identifierForVendor，但存到 Keychain 保证重装不变
    let uuid = UIDevice.current.identifierForVendor?.uuidString ?? "unknown"
    saveDeviceCodeToKeychain(uuid)
    return uuid
}

struct ActivationView: View {
    @State private var kamiText = ""
    @State private var isLoading = false
    @State private var errorMessage = ""
    @State private var isPressed = false
    @State private var showComputerAssist = false
    @State private var showSpecialCardHint = false
    @State private var lastPrewarmTime = Date.distantPast
    let onVerified: () -> Void

    private var needsComputerAssist: Bool {
        let device = Device()
        let v = device.version
        return (v >= Version("17.0") && v <= Version("17.0"))
    }

    private var isVersionSupported: Bool {
        let device = Device()
        let v = device.version
        if showComputerAssist || needsComputerAssist { return true }
        return (v >= Version("14.0") && v <= Version("16.6.1")) || (v >= Version("15.7.2") && v <= Version("15.9.9"))
    }

    private var currentVersion: String {
        return UIDevice.current.systemVersion
    }

    var body: some View {
        ZStack {
            LinearGradient(stops: [.init(color: Color(red: 0.04, green: 0.06, blue: 0.10), location: 0), .init(color: Color(red: 0.08, green: 0.11, blue: 0.18), location: 0.35), .init(color: Color(red: 0.12, green: 0.16, blue: 0.25), location: 0.7), .init(color: Color(red: 0.18, green: 0.22, blue: 0.33), location: 1)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            if showComputerAssist || needsComputerAssist {
                computerAssistView
            } else if isVersionSupported {
                activationFormView
            } else {
                unsupportedView
            }
        }
    }

    private var activationFormView: some View {
        VStack(spacing: 20) {
            Spacer()
            Text("巨魔安装器").font(.system(size: 28, weight: .bold, design: .rounded)).foregroundColor(.white)
            Text("请输入卡密以激活使用").font(.subheadline).foregroundColor(Color(white: 0.6))
            VStack(spacing: 16) {
                TextField("请输入卡密", text: $kamiText)
                    .padding(.vertical, 12).padding(.leading, 12).padding(.trailing, 80)
                    .background(Color.white.opacity(0.10)).cornerRadius(10).foregroundColor(.white).autocapitalization(.none).disableAutocorrection(true).keyboardType(.asciiCapable)
                    .overlay(
                        HStack(spacing: 0) {
                            Spacer()
                            Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1, height: 24)
                            Button("粘贴") {
                                if let clip = UIPasteboard.general.string {
                                    kamiText = Self.sanitizedKami(clip)
                                    if kamiText.isEmpty { errorMessage = "剪贴板没有卡密，请先复制卡密再点粘贴" } else { errorMessage = "" }
                                } else { errorMessage = "剪贴板没有卡密，请先复制卡密再点粘贴" }
                            }
                            .font(.system(size: 17, weight: .semibold)).foregroundColor(.white.opacity(0.65))
                            .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                        }
                    )
                if !errorMessage.isEmpty { Text(errorMessage).font(.caption).foregroundColor(.red) }
                Button(action: {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    verifyCard()
                }) {
                    Group {
                        if isLoading { ProgressView().progressViewStyle(CircularProgressViewStyle(tint: .white)) }
                        else { Text("验证激活").fontWeight(.semibold).foregroundColor(.white) }
                    }
                    .frame(maxWidth: .infinity).padding()
                    .background(LinearGradient(colors: [Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.31, green: 0.40, blue: 0.90)], startPoint: .leading, endPoint: .trailing))
                    .cornerRadius(12)
                    .contentShape(Rectangle())
                }
                .disabled(isLoading)
                .scaleEffect(isPressed ? 0.96 : 1.0)
                .animation(.easeInOut(duration: 0.15), value: isPressed)
            }
            .padding(20).background(Color.white.opacity(0.08)).cornerRadius(16).padding(.horizontal, 30)
            Spacer()
            VStack(spacing: 6) {
                Text("版本：2.1").font(.caption2).foregroundColor(.gray)
                Text("设备码：\(getDeviceCode())").font(.caption2).foregroundColor(.gray)
            }.padding(.bottom, 30)
        }
        .onAppear { prewarmCardServerConnection() }
        .onChange(of: kamiText) { _ in prewarmCardServerConnection() }
    }

    // 提前与卡密服务器建好连接，点验证时复用，省掉 DNS 与 TLS 握手等待
    private func prewarmCardServerConnection() {
        // 30 秒内只预热一次，避免输入时反复发请求
        guard Date().timeIntervalSince(lastPrewarmTime) > 30 else { return }
        lastPrewarmTime = Date()
        guard let url = URL(string: "https://aa.jm2.top/") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
    }

    private var computerAssistView: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "desktopcomputer")
                .font(.system(size: 56))
                .foregroundColor(.blue)
                .padding(.bottom, 8)

            Text("巨魔安装器")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundColor(.white)

            Text("当前系统版本需要特殊处理")
                .font(.title3)
                .foregroundColor(.white.opacity(0.9))

            VStack(spacing: 12) {
                HStack {
                    Text("当前版本")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.6))
                    Spacer()
                    Text("iOS \(currentVersion)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.blue)
                }
            }
            .padding(16)
            .background(Color(white: 0.1))
            .cornerRadius(12)
            .padding(.horizontal, 36)

            Text("当前版本需要特殊处理，请联系客服")
                .font(.subheadline)
                .foregroundColor(.orange)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            if showSpecialCardHint {
                Text("普通卡密请联系客服换专用卡，卡密不会失效；也请确认卡密输入无误。")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }

            Spacer()

            VStack(spacing: 6) {
                Text("版本：2.1").font(.caption2).foregroundColor(.gray)
            }.padding(.bottom, 30)
        }
    }

    private var unsupportedView: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56))
                .foregroundColor(.orange)
                .padding(.bottom, 8)

            Text("巨魔安装器")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundColor(.white)

            Text("当前系统版本不支持")
                .font(.title3)
                .foregroundColor(.white.opacity(0.9))

            VStack(spacing: 12) {
                HStack {
                    Text("当前版本")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.6))
                    Spacer()
                    Text("iOS \(currentVersion)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.orange)
                }

                Rectangle()
                    .frame(height: 1)
                    .foregroundColor(.white.opacity(0.1))

                HStack {
                    Text("支持范围")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.6))
                    Spacer()
                    Text("iOS 14.0 - 16.6.1")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.green)
                }
            }
            .padding(16)
            .background(Color(white: 0.1))
            .cornerRadius(12)
            .padding(.horizontal, 36)


            Spacer()

            VStack(spacing: 6) {
                Text("版本：2.1").font(.caption2).foregroundColor(.gray)
            }.padding(.bottom, 30)
        }
    }


    private var is1587Device: Bool {
        let v = Device().version
        return v >= Version("15.8.7") && v <= Version("15.9.9")
    }

    private func finishVerification(encodedKami: String) {
        isLoading = false
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UserDefaults.standard.set(true, forKey: "isActivated")
        UserDefaults.standard.set(encodedKami, forKey: "last_kami")
        registerDevice()
        // 验证成功说明网络已授权且通畅，此时再启动预下载；
        // 授权前启动只会让请求全挂、失败状态毒化预加载。
        KernelPreloader.shared.startPreload()
        onVerified()
    }

    // completion: (成功, 提示文案, 是否网络错误)。网络错误与卡密业务失败
    // 必须区分：网络错误时再验第二个 app 只会多等一个超时，还会误导客户
    // 以为卡密有问题。弹窗文案与 10002/10003 规则本身不变。
    private func verifyWithApp(_ app: String, encodedKami: String, markcode: String, completion: @escaping (Bool, String?, Bool) -> Void) {
        // 只使用主地址验证，不再走备用地址，避免失败重试拖慢验证速度
        let urlString = "https://aa.jm2.top/api.php?api=kmlogon&app=\(app)&kami=\(encodedKami)&markcode=\(markcode)"
        guard let url = URL(string: urlString) else { completion(false, "网络请求失败", true); return }
        var req = URLRequest(url: url); req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req) { data, response, error in
            DispatchQueue.main.async {
                if error != nil {
                    completion(false, "网络请求失败", true)
                } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    completion(false, "网络请求失败", true)
                } else if let data = data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let code = json["code"] as? Int {
                    if code == 200 { completion(true, nil, false) }
                    else { completion(false, (json["msg"] as? String) ?? "验证失败", false) }
                } else {
                    completion(false, "网络请求失败", true)
                }
            }
        }.resume()
    }

    static func sanitizedKami(_ text: String) -> String {
        String(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }.map { Character($0) })
    }

    func verifyCard() {
        // 先收键盘结束输入法组词，等内容落入输入框再读
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.performVerifyCard() }
    }

    private func performVerifyCard() {
        let rawKami = Self.sanitizedKami(kamiText)
        kamiText = rawKami
        guard !rawKami.isEmpty else { errorMessage = "请先输入卡密（英文输入请先点右下角确认）"; return }
        isLoading = true; errorMessage = ""
        let encodedKami = rawKami.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? rawKami
        let markcode = getDeviceCode()

        if is1587Device {
            // 15.8.7-15.9.9：只验证 10003，绝不调用 10002，避免普通卡密被后台标记已使用
            verifyWithApp("10003", encodedKami: encodedKami, markcode: markcode) { success, msg, isNetworkError in
                if success {
                    self.finishVerification(encodedKami: encodedKami)
                } else if isNetworkError {
                    self.isLoading = false
                    self.errorMessage = "网络请求失败，请检查网络后重试"
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                } else {
                    // 10003 验证不通过（普通卡密/输错/过期）→ 特殊处理窗口，卡密未被消耗
                    self.isLoading = false
                    self.showSpecialCardHint = true
                    self.showComputerAssist = true
                }
            }
        } else {
            // 普通版本：先验证 10002（主力卡密，占比最高）
            verifyWithApp("10002", encodedKami: encodedKami, markcode: markcode) { success, msg, isNetworkError in
                if success {
                    self.finishVerification(encodedKami: encodedKami)
                } else if isNetworkError {
                    // 网络错误不双验：直接提示查网络，不多等一个超时
                    self.isLoading = false
                    self.errorMessage = "网络请求失败，请检查网络后重试"
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                } else {
                    // 10002 失败，再试 10003
                    // 10003 卡密现已放开到全系统可用，不再局限于 15.8.7-15.9.9 设备
                    self.verifyWithApp("10003", encodedKami: encodedKami, markcode: markcode) { success2, msg2, isNetworkError2 in
                        if success2 {
                            self.finishVerification(encodedKami: encodedKami)
                        } else if isNetworkError2 {
                            self.isLoading = false
                            self.errorMessage = "网络请求失败，请检查网络后重试"
                            UINotificationFeedbackGenerator().notificationOccurred(.error)
                        } else {
                            // 两种卡密都验证失败，优先展示 10002 的报错（主力类型）
                            self.isLoading = false
                            self.errorMessage = msg ?? msg2 ?? "验证失败"
                            UINotificationFeedbackGenerator().notificationOccurred(.error)
                        }
                    }
                }
            }
        }
    }

}


func saveKamiToFile(_ kami: String) {
    let filePath = "/var/mobile/Library/Caches/jumo_kami.txt"
    let markcode = getDeviceCode()
    let content = kami + "|" + markcode
    do {
        try content.write(toFile: filePath, atomically: true, encoding: .utf8)
        // 不打印卡密/设备码，避免诊断日志外发时泄漏
    } catch {
        print("[TrollInstallerX] Failed to save kami: \(error)")
    }
}

private var didRegisterDeviceThisRun = false

func registerDevice() {
    // 本次运行只注册一次，避免每次进主界面重复请求与重复写文件
    guard !didRegisterDeviceThisRun else { return }
    didRegisterDeviceThisRun = true
    guard let savedKami = UserDefaults.standard.string(forKey: "last_kami"), !savedKami.isEmpty else { return }
    saveKamiToFile(savedKami)
    var systemInfo = utsname()
    uname(&systemInfo)
    let modelCode = withUnsafeBytes(of: systemInfo.machine) { rawPtr -> String in
        let ptr = rawPtr.baseAddress!.assumingMemoryBound(to: CChar.self)
        return String(cString: ptr)
    }
    let iosVersion = UIDevice.current.systemVersion
    let markcode = getDeviceCode()
    // serial 尽量用真实序列号，给后台管理用
    var serial = ""
    var serialSize: Int = 0
    sysctlbyname("hw.serialnumber", nil, &serialSize, nil, 0)
    if serialSize > 0 {
        var buf = [Int8](repeating: 0, count: serialSize)
        sysctlbyname("hw.serialnumber", &buf, &serialSize, nil, 0)
        serial = String(cString: buf)
    }
    let eKami = savedKami.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlQueryAllowed) ?? savedKami
    let eModel = modelCode.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlQueryAllowed) ?? modelCode
    let eMark = markcode.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlQueryAllowed) ?? markcode
    let eSerial = serial.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlQueryAllowed) ?? serial
    let urlString = "https://aa.jm2.top/trollstore-device-api.php?api=ts_register&serial=\(eSerial)&markcode=\(eMark)&kami=\(eKami)&model=\(eModel)&ios=\(iosVersion)"
    guard let url = URL(string: urlString) else { return }
    URLSession.shared.dataTask(with: url) { _, _, _ in }.resume()
}

struct MainView: View {
    @State private var isInstalling = false
    @State private var showDownloadHint = false
    @State private var showActivation = false
    @State private var device: Device = Device()
    @State private var isShowingMDCAlert = false
    @State private var isShowingOTAAlert = false
    @State private var isShowingHelperAlert = false
    @State private var isShowingSettings = false
    @State private var isShowingCredits = false
    @State private var installedSuccessfully = false
    @State private var installationFinished = false
    @State private var indirectHelperName: String? = nil
    @State private var isRespringing = false
    @State private var showRefreshConfirmation = false
    @AppStorage("pendingIndirectHelperName") private var pendingHelperName = ""
    @AppStorage("pendingIndirectHelperBundleID") private var pendingHelperBundleID = ""
    @State private var showOpenHelperError = false
    @State private var showReinjectConfirmation = false
    @ObservedObject var helperView = HelperAlert.shared

    private var usesDirectInstall: Bool {
#if TIX_FORCE_INDIRECT_TEST
        return false
#else
        return device.supportsDirectInstall
#endif
    }

    private var hasPendingIndirectInstallation: Bool {
        !usesDirectInstall && !pendingHelperName.isEmpty
    }

    private var versionLabel: String {
        // 应用内显示版本固定 2.1，IPA 包版本号保持不变
        #if TIX_FORCE_INDIRECT_TEST
        return "版本号：2.1（强制间接测试）"
#else
        return "版本号：2.1"
#endif
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ZStack {
                    LinearGradient(stops: [.init(color: Color(red: 0.04, green: 0.06, blue: 0.10), location: 0), .init(color: Color(red: 0.08, green: 0.11, blue: 0.18), location: 0.35), .init(color: Color(red: 0.12, green: 0.16, blue: 0.25), location: 0.7), .init(color: Color(red: 0.18, green: 0.22, blue: 0.33), location: 1)], startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea()
                    VStack {
                        VStack {
                            Image("Icon")
                                .resizable()
                                .cornerRadius(22)
                                .frame(maxWidth: 110, maxHeight: 110)
                                .shadow(color: Color(red: 0.23, green: 0.51, blue: 0.96).opacity(0.4), radius: 20, x: 0, y: 5)
                                .shadow(color: Color(red: 0.23, green: 0.51, blue: 0.96).opacity(0.2), radius: 40, x: 0, y: 10)
                            Text("巨魔安装器")
                                .font(.system(size: 28, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                                .padding(.top, 4)
                            Text(versionLabel)
                                .font(.system(size: 14, weight: .regular, design: .rounded))
                                .foregroundColor(.white.opacity(0.45))
                        }
                        .padding(.vertical)
                        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowDownloadHint"))) { _ in
                            withAnimation { showDownloadHint = true }
                        }
                        if isInstalling && showDownloadHint {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 12))
                                    .foregroundColor(.orange)
                                Text("如长时间无响应，请关机重启设备后再来安装")
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                                    .foregroundColor(.orange.opacity(0.9))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.orange.opacity(0.12))
                            )
                            .frame(maxWidth: geometry.size.width / 1.2)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        if !isInstalling && !hasPendingIndirectInstallation {
                            MenuView(isShowingSettings: $isShowingSettings, isShowingCredits: $isShowingCredits, isShowingMDCAlert: $isShowingMDCAlert, isShowingOTAAlert: $isShowingOTAAlert, device: device)
                                .frame(maxWidth: geometry.size.width / 1.2, maxHeight: geometry.size.height / 4)
                                .transition(.scale)
                                .padding()
                                .shadow(radius: 10)
                                .disabled(!device.isSupported)
                        }
                        ZStack {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color.white.opacity(0.05))
                                .frame(maxWidth: geometry.size.width / 1.2)
                                .frame(maxHeight: isInstalling ? geometry.size.height / 1.6 : (hasPendingIndirectInstallation ? 320 : 60))
                                .transition(.scale)
                                .shadow(radius: 10)
                            if isInstalling {
                                VStack(spacing: 8) {
                                    LogView(installationFinished: $installationFinished)
                                        .frame(maxHeight: .infinity)
                                    if installationFinished, let name = indirectHelperName {
                                        respringButton(for: name)
                                    }
                                }
                                .padding()
                                .frame(maxWidth: geometry.size.width / 1.2)
                                .frame(maxHeight: geometry.size.height / 1.6)
                            } else if hasPendingIndirectInstallation {
                                pendingInstallationReminder
                                    .padding()
                                    .frame(maxWidth: geometry.size.width / 1.2)
                            } else {
                                Button(action: {
                                    if !isShowingCredits && !isShowingSettings && !isShowingMDCAlert && !isShowingOTAAlert {
                                        UIImpactFeedbackGenerator().impactOccurred()
                                        showDownloadHint = false; withAnimation { isInstalling.toggle() }
                                    }
                                }, label: {
                                    Text(device.isSupported ? "安装 TrollStore" : "不支持")
                                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                                        .foregroundColor(device.isSupported ? .white : .secondary)
                                        .padding()
                                        .frame(maxWidth: geometry.size.width / 1.2)
                                        .frame(maxHeight: 60)
                                        .contentShape(Rectangle())
                                        .background(
                                            LinearGradient(colors: [Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.31, green: 0.40, blue: 0.90)], startPoint: .leading, endPoint: .trailing)
                                        )
                                        .cornerRadius(14)
                                        .shadow(color: Color(red: 0.23, green: 0.51, blue: 0.96).opacity(0.35), radius: 16, x: 0, y: 8)
                                })
                                .frame(maxWidth: geometry.size.width / 1.2)
                                .frame(maxHeight: 60)
                            }
                        }
                        .padding()
                        .disabled(!device.isSupported)
                    }
                    .blur(radius: (isShowingMDCAlert || isShowingOTAAlert || isShowingSettings || isShowingCredits || helperView.showAlert) ? 10 : 0)
                }
                if isShowingOTAAlert {
                    PopupView(isShowingAlert: $isShowingOTAAlert, content: {
                        TrollHelperOTAView(arm64eVersion: .constant(false))
                    })
                }
                if isShowingMDCAlert {
                    PopupView(isShowingAlert: $isShowingMDCAlert, shouldAllowDismiss: false, content: {
                        UnsandboxView(isShowingMDCAlert: $isShowingMDCAlert)
                    })
                }
                if isShowingSettings {
                    PopupView(isShowingAlert: $isShowingSettings, content: {
                        SettingsView(device: device)
                    })
                }
                if isShowingCredits {
                    PopupView(isShowingAlert: $isShowingCredits, content: {
                        CreditsView()
                    })
                }
                if helperView.showAlert {
                    PopupView(isShowingAlert: $isShowingHelperAlert, shouldAllowDismiss: false, content: {
                        PersistenceHelperView(isShowingHelperAlert: $isShowingHelperAlert, allowNoPersistenceHelper: usesDirectInstall)
                    })
                }
                if showActivation {
                    ZStack {
                        Color.black.opacity(0.8).ignoresSafeArea()
                        ActivationView {
                            withAnimation { showActivation = false }
                        }
                    }
                }
                if showRefreshConfirmation, let name = indirectHelperName {
                    RefreshDesktopConfirmation(helperName: name, onConfirm: confirmDesktopRefresh)
                }
            }
            .alert(isPresented: $showReinjectConfirmation) {
                Alert(
                    title: Text("重新安装？"),
                    message: Text("若打开「\(pendingHelperName)」闪退，请先关机重启。仍无法安装时，再重新安装。"),
                    primaryButton: .destructive(Text("重新安装")) {
                        pendingHelperName = ""
                        pendingHelperBundleID = ""
                        indirectHelperName = nil
                        installationFinished = false
                        installedSuccessfully = false
                        Logger.shared.logItems.removeAll()
                        Logger.shared.logString = ""
                        showDownloadHint = false
                        isInstalling = true
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
            .onChange(of: helperView.showAlert) { new in
                if new { withAnimation { isShowingHelperAlert = true } }
            }
            .onChange(of: isShowingHelperAlert) { new in
                if !new { helperView.showAlert = false }
            }
            .onChange(of: isInstalling) { _ in
                Task {
                    if device.isSupported {
                        if usesDirectInstall {
                            installedSuccessfully = await doDirectInstall(device)
                        } else {
                            installedSuccessfully = await doIndirectInstall(device) { name, bundleID in
                                pendingHelperBundleID = bundleID
                                pendingHelperName = name
                                UserDefaults.standard.synchronize()
                                indirectHelperName = name
                            }
                        }
                        installationFinished = true
                    }
                    UINotificationFeedbackGenerator().notificationOccurred(installedSuccessfully ? .success : .error)
                }
            }
            .onChange(of: isShowingOTAAlert) { new in
                if !new { withAnimation { isShowingMDCAlert = !checkForMDCUnsandbox() && MacDirtyCow.supports(device) } }
            }
            .onAppear {
                if UserDefaults.standard.bool(forKey: "isActivated") { registerDevice(); if !hasPendingIndirectInstallation { KernelPreloader.shared.startPreload() } }
                if !UserDefaults.standard.bool(forKey: "isActivated") { showActivation = true }
                if device.isSupported {
                    withAnimation {
                        isShowingOTAAlert = device.supportsOTA
                        if !isShowingOTAAlert { isShowingMDCAlert = !checkForMDCUnsandbox() && MacDirtyCow.supports(device) }
                    }
                }
                Task { await getUpdatedTrollStore() }
            }
            .onChange(of: isShowingOTAAlert) { new in
                if !new { withAnimation { isShowingMDCAlert = !checkForMDCUnsandbox() && MacDirtyCow.supports(device) } }
            }
        }
    }
}

private extension MainView {
    var pendingInstallationReminder: some View {
        VStack(spacing: 14) {
            Text("还差最后一步")
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundColor(.white)
            (Text("1. 打开「")
                + Text(pendingHelperName)
                    .fontWeight(.bold)
                    .foregroundColor(Color(red: 80.0 / 255, green: 231.0 / 255, blue: 246.0 / 255))
                + Text("」App"))
                .font(.system(size: 18, design: .rounded))
                .foregroundColor(.white.opacity(0.95))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("打开「\(pendingHelperName)」") { openPendingHelper() }
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(LinearGradient(colors: [Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.31, green: 0.40, blue: 0.90)], startPoint: .leading, endPoint: .trailing))
                .cornerRadius(12)
            Text("2. 在里面点「安装巨魔商店」")
                .font(.system(size: 18, design: .rounded))
                .foregroundColor(.white.opacity(0.95))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                (Text("打开后闪退？请关机重启，再打开「")
                    + Text(pendingHelperName)
                        .fontWeight(.bold)
                        .foregroundColor(Color(red: 80.0 / 255, green: 231.0 / 255, blue: 246.0 / 255))
                    + Text("」。"))
                    .font(.system(size: 13, design: .rounded))
                    .foregroundColor(Color(red: 255.0 / 255, green: 196.0 / 255, blue: 107.0 / 255).opacity(0.9))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("还是不行？重新安装") { showReinjectConfirmation = true }
                    .font(.system(size: 13, design: .rounded))
                    .foregroundColor(.white.opacity(0.75))
                    .overlay(
                        Rectangle()
                            .frame(height: 1)
                            .foregroundColor(.white.opacity(0.45))
                            .offset(y: 2),
                        alignment: .bottom
                    )
            }
            .padding(.top, 12)
        }
        .padding(14)
        .alert(isPresented: $showOpenHelperError) {
            Alert(
                title: Text("未能打开「\(pendingHelperName)」"),
                message: Text("请返回桌面，手动打开该应用，再点「安装巨魔商店」。"),
                dismissButton: .default(Text("知道了"))
            )
        }
    }

    func openPendingHelper() {
        // Name lookup also supports reminders saved by older installer versions.
        let candidates = persistenceHelperCandidates
        let candidate = pendingHelperBundleID.isEmpty
            ? candidates.first(where: { $0.displayName == pendingHelperName })
            : candidates.first(where: { $0.bundleIdentifier == pendingHelperBundleID })
        guard let helper = candidate else {
            showOpenHelperError = true
            return
        }
        pendingHelperBundleID = helper.bundleIdentifier
        if !open_installed_app(helper.bundleIdentifier) {
            showOpenHelperError = true
        }
        // A launch request is not proof of a successful launch or completed installation.
    }

    func respringButton(for helperName: String) -> some View {
        VStack(spacing: 12) {
            VStack(spacing: 6) {
                (Text("点刷新桌面后打开「")
                    + Text(helperName)
                        .fontWeight(.semibold)
                        .foregroundColor(Color(red: 80.0 / 255, green: 231.0 / 255, blue: 246.0 / 255))
                    + Text("」app应用"))
                    .font(.system(size: 15, weight: .regular, design: .rounded))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text("再点「安装巨魔商店」")
                    .font(.system(size: 15, weight: .regular, design: .rounded))
                    .foregroundColor(.white.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: {
                guard !isRespringing else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showRefreshConfirmation = true
            }) {
                Text(isRespringing ? "正在刷新…" : "刷新桌面")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(
                        LinearGradient(colors: [Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.31, green: 0.40, blue: 0.90)], startPoint: .leading, endPoint: .trailing)
                    )
                    .cornerRadius(10)
            }
            .disabled(isRespringing || showRefreshConfirmation)
            .opacity(isRespringing ? 0.65 : 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white.opacity(0.05))
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(
                        colors: [Color.white.opacity(0.04), Color.clear],
                        startPoint: .top, endPoint: .center
                    ))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
        // Match the outer inset used by each glass log card in LogView.
        .padding(.horizontal, 6)
    }

    func confirmDesktopRefresh() {
        guard showRefreshConfirmation && !isRespringing else { return }
        isRespringing = true
        showRefreshConfirmation = false
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            restartBackboard()
            DispatchQueue.main.async {
                isRespringing = false
            }
        }
    }
}

private struct RefreshDesktopConfirmation: View {
    let helperName: String
    let onConfirm: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 18) {
                Text("记住要打开的应用")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                VStack(spacing: 10) {
                    Text("刷新后解锁手机，打开")
                        .font(.system(size: 15, design: .rounded))
                        .foregroundColor(.white.opacity(0.8))
                    Text(helperName)
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundColor(Color(red: 80.0 / 255, green: 231.0 / 255, blue: 246.0 / 255))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("再点「安装巨魔商店」")
                        .font(.system(size: 15, design: .rounded))
                        .foregroundColor(.white.opacity(0.9))
                }
                Button(action: onConfirm) {
                    Text("知道了")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(LinearGradient(
                            colors: [Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.31, green: 0.40, blue: 0.90)],
                            startPoint: .leading, endPoint: .trailing
                        ))
                        .cornerRadius(12)
                }
                .buttonStyle(PlainButtonStyle())
            }
            .padding(24)
            .frame(maxWidth: 320)
            .background(Color(red: 0.12, green: 0.16, blue: 0.25))
            .cornerRadius(20)
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
            .padding(24)
            .accessibilityElement(children: .contain)
        }
    }
}

struct MainView_Previews: PreviewProvider {
    static var previews: some View {
        MainView()
    }
}


struct StarryOverlay: View {
    @State private var drift: CGFloat = 0
    
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Ellipse()
                    .fill(Color(red: 0.04, green: 0.06, blue: 0.15).opacity(0.35))
                    .frame(width: geo.size.width * 0.85, height: geo.size.height * 0.12)
                    .blur(radius: 35)
                    .offset(x: -geo.size.width * 0.05 + drift * 0.3, y: geo.size.height * 0.05)
                
                Ellipse()
                    .fill(Color(red: 0.03, green: 0.05, blue: 0.12).opacity(0.30))
                    .frame(width: geo.size.width * 0.65, height: geo.size.height * 0.08)
                    .blur(radius: 25)
                    .offset(x: geo.size.width * 0.05 + drift * 0.5, y: geo.size.height * 0.15)
                
                Circle()
                    .fill(Color(red: 0.15, green: 0.25, blue: 0.50).opacity(0.12))
                    .frame(width: 220, height: 220)
                    .blur(radius: 70)
                    .offset(x: -geo.size.width * 0.15, y: geo.size.height * 0.3)
                
                Circle()
                    .fill(Color(red: 0.20, green: 0.15, blue: 0.40).opacity(0.10))
                    .frame(width: 180, height: 180)
                    .blur(radius: 60)
                    .offset(x: geo.size.width * 0.2, y: geo.size.height * 0.5)
                
                Circle()
                    .fill(Color(red: 0.10, green: 0.30, blue: 0.45).opacity(0.08))
                    .frame(width: 250, height: 250)
                    .blur(radius: 80)
                    .offset(x: geo.size.width * 0.5, y: geo.size.height * 0.7)
            }
            .onAppear {
                withAnimation(.linear(duration: 30).repeatForever(autoreverses: false)) {
                    drift = 1
                }
            }
        }
    }
}
