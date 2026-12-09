import Combine
import CoreMedia
import ScreenCaptureKit
import SwiftUI
import UIKit
import UserNotifications

@main
struct ScreenCheckApp: App {
    var body: some Scene {
        WindowGroup {
            CheckView()
        }
    }
}

struct CheckView: View {
    @StateObject private var check = ScreenCheck()

    var body: some View {
        NavigationStack {
            Form {
                Section("整屏测试") {
                    Text(check.status)
                    LabeledContent("后台画面帧数", value: "\(check.backgroundFrames)")
                    if let lastFrame = check.lastBackgroundFrame {
                        LabeledContent("最后一帧", value: lastFrame.formatted(date: .omitted, time: .standard))
                    }
                    Button("开始整屏采集") { check.presentPicker() }
                        .disabled(check.isBusy || check.isRunning)
                    Button("停止采集") { Task { await check.stop() } }
                        .disabled(!check.isRunning || check.isBusy)
                }
                Section("通知测试") {
                    Button("10 秒后发送测试通知") {
                        Task { await check.armSoundTest() }
                    }
                    Text(check.notificationStatus)
                }
                Section {
                    Text("开始采集后，切回监控画面并等待 30 秒，再回来查看后台帧数。测试通知发出前请切到监控 App。")
                    Text("画面只在手机内存中处理。此版本用于测试采集和通知。")
                }
            }
            .navigationTitle("监控测试")
        }
    }
}

final class ScreenCheck: NSObject, ObservableObject, SCContentSharingPickerObserver, SCStreamOutput, SCStreamDelegate {
    @Published private(set) var status = "等待开始"
    @Published private(set) var isBusy = false
    @Published private(set) var isRunning = false
    @Published private(set) var backgroundFrames = 0
    @Published private(set) var lastBackgroundFrame: Date?
    @Published private(set) var notificationStatus = "等待测试"

    private let picker = SCContentSharingPicker.shared
    private var stream: SCStream?
    private var lastPresentationTime = CMTime.invalid
    private let testNotificationID = "screen-check.sound-test"

    @MainActor
    func presentPicker() {
        guard !isBusy, stream == nil else { return }
        var settings = SCContentSharingPickerConfiguration()
        settings.showsMicrophoneControl = false
        picker.defaultConfiguration = settings
        picker.add(self)
        picker.isActive = true
        isBusy = true
        status = "请在系统面板确认共享整个屏幕"
        picker.present()
    }

    @MainActor
    private func start(filter: SCContentFilter) async {
        guard isBusy, stream == nil else { return }

        let configuration = SCStreamConfiguration()
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 5)
        configuration.capturesAudio = false
        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        backgroundFrames = 0
        lastBackgroundFrame = nil
        lastPresentationTime = .invalid
        stream = newStream
        status = "正在启动采集"

        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            try await newStream.startCapture()
            guard stream === newStream else { return }
            isRunning = true
            isBusy = false
            status = "采集中，可以切回监控 App"
        } catch {
            guard stream === newStream else { return }
            finish("启动失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    func stop() async {
        guard let currentStream = stream, !isBusy else { return }
        isBusy = true
        do {
            try await currentStream.stopCapture()
            guard stream === currentStream else { return }
            finish("已停止采集")
        } catch {
            guard stream === currentStream else { return }
            isBusy = false
            status = "停止失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func finish(_ message: String) {
        stream = nil
        isRunning = false
        isBusy = false
        picker.remove(self)
        picker.isActive = false
        status = message
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in await start(filter: filter) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            guard self.stream == nil, isBusy else { return }
            finish("已取消共享")
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in
            guard stream == nil, isBusy else { return }
            finish("无法开启共享：\(error.localizedDescription)")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            finish("采集已中断：\(error.localizedDescription)")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // The screen output is registered on DispatchQueue.main.
        MainActor.assumeIsolated {
            guard self.stream === stream, UIApplication.shared.applicationState == .background,
                  timestamp.isValid, timestamp != lastPresentationTime else { return }
            lastPresentationTime = timestamp
            backgroundFrames += 1
            lastBackgroundFrame = .now
        }
    }

    @MainActor
    func armSoundTest() async {
        let center = UNUserNotificationCenter.current()
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                notificationStatus = "请在系统设置中允许此 App 的通知和声音。"
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "监控测试通知"
            content.body = "这是响铃测试。"
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 10, repeats: false)
            try await center.add(UNNotificationRequest(identifier: testNotificationID, content: content, trigger: trigger))
            notificationStatus = "已安排，请在 10 秒内切回监控 App。"
        } catch {
            notificationStatus = "通知设置失败：\(error.localizedDescription)"
        }
    }
}

