import Combine
import CoreMedia
import CoreImage
import CoreML
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UIKit
import UserNotifications
import Vision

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
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Form {
                Section("监控") {
                    Text(check.status)
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        if check.isRunning {
                            if let latest = check.lastSessionAnalysis {
                                let fresh = max(context.date, .now).timeIntervalSince(latest) < 12
                                LabeledContent("画面分析", value: fresh ? "刚收到分析结果" : "等待实时画面")
                                LabeledContent("最近分析", value: latest.formatted(date: .omitted, time: .standard))
                                if !fresh {
                                    Text("查看 ScreenCheck 时会暂停画面分析。切回小鹰看看实时预览后，再查看这个时间是否更新。")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            } else {
                                Text("请切回小鹰看看并打开实时画面，等待第一次分析。")
                            }
                        }
                    }
                    Button("开始整屏采集") { Task { await check.presentPicker() } }
                        .disabled(check.isBusy || check.isRunning)
                    Button("停止采集") { Task { await check.stop() } }
                        .disabled(!check.isRunning || check.isBusy)
                }
                Section("现在在做什么") {
                    CareActivityRow(observation: check.lastActivity, monitoring: check.isRunning)
                    if check.regions.bed == nil {
                        NavigationLink("设置床区以开启睡眠估计") { CareCalibrationView(check: check) }
                    }
                }
                Section("异常提醒") {
                    NavigationLink {
                        CareAlertsView(check: check)
                    } label: {
                        LabeledContent("查看告警记录", value: "\(check.pendingAlertCount) 条待查看")
                    }
                    if let danger = check.careEvents.first(where: { $0.kind.isAlert }) {
                        LabeledContent(danger.kind.title,
                                       value: danger.date.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let problem = check.alertProblem {
                        Text(problem).foregroundStyle(.secondary)
                    }
                }
                Section("看护数据") {
                    NavigationLink("最近 12 小时") { CareReportView(check: check) }
                    NavigationLink {
                        CareCalibrationView(check: check)
                    } label: {
                        LabeledContent("设置监控区域", value: check.regions.setupLabel)
                    }
                    if check.regions.bed == nil {
                        Text("打开区域设置，识别画面后核对黄色床框。保存后即可尝试识别床上休息。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("通知与声音") {
                    LabeledContent("系统设置", value: check.notificationSettingsLabel)
                    if check.notificationNeedsSetup, let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        Button("打开系统设置") { openURL(settingsURL) }
                    }
                    Button("10 秒后发送测试通知") {
                        Task { await check.armSoundTest() }
                    }
                    Text(check.notificationStatus)
                }
                Section("采集详情") {
                    Text(check.detectionStatus)
                    LabeledContent("本次已分析画面", value: "\(check.analyzedFrames)")
                }
                Section {
                    Text("开始采集后，切回小鹰看看，保持和区域设置时相同的实时预览布局，并保持亮屏。")
                    Text("监控画面中断时，请重新打开实时画面，并确认「最近分析」的时间有更新。")
                    Text("画面在手机上处理。跌倒提醒为试用功能，可能误报或漏报。")
                }
            }
            .navigationTitle("ScreenCheck")
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await check.refreshNotificationSettings()
            }
        }
    }
}

final class ScreenCheck: NSObject, ObservableObject, SCContentSharingPickerObserver, SCStreamOutput, SCStreamDelegate {
    @Published private(set) var status = "等待开始"
    @Published private(set) var isBusy = false
    @Published private(set) var isRunning = false
    @Published private(set) var notificationStatus = "等待测试"
    @Published private(set) var notificationSettingsLabel = "正在检查"
    @Published private(set) var notificationNeedsSetup = false
    @Published private(set) var lastSessionAnalysis: Date?
    @Published private(set) var coverage = CareStore.load(CareCoverage.self, key: "care-coverage") ?? CareCoverage()

    @Published private(set) var detectionStatus = "等待采集"
    @Published private(set) var analyzedFrames = 0
    @Published private(set) var alertProblem: String?

    @Published private(set) var lastActivity: CareActivityObservation?

    @Published private(set) var careEvents = CareStore.load([CareEvent].self, key: "care-events") ?? []
    @Published private(set) var regions = CareStore.load(CareRegions.self, key: "care-regions") ?? CareRegions()
    @Published private(set) var calibrationImage: CGImage?
    @Published private(set) var needsCalibrationImage = false

    private var careTracker = CareTracker()
    private var activityTracker = CareActivityTracker()
    private var presenceRequest: UUID?
    private var lastActivitySample = Date.distantPast
    private var lastCareSample = -Double.infinity
    private var regionRevision = UUID()
    private var calibrationReadyAt = Date.distantFuture
    private var lastFallID: UUID?
    private var lastCoverageSave: Date?

    var pendingAlertCount: Int {
        careEvents.filter(\.requiresReview).count
    }

    private let poseQueue = DispatchQueue(label: "ScreenCheck.pose", qos: .userInitiated)
    private var detector = FallDetector()
    private var analysisInProgress = false
    private var captureID = UUID()
    private var lastAnalysisTime = -Double.infinity
    private let picker = SCContentSharingPicker.shared
    private var stream: SCStream?
    private var lastPresentationTime = CMTime.invalid
    private let testNotificationID = "screen-check.sound-test"

    @MainActor
    func presentPicker() async {
        guard !isBusy, stream == nil else { return }
        isBusy = true
        alertProblem = nil
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            alertProblem = "无法获取通知权限：\(error.localizedDescription)"
        }
        await refreshNotificationSettings()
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
        configuration.capturesAudio = false
        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        lastSessionAnalysis = nil
        lastCoverageSave = nil
        lastFallID = nil
        lastPresentationTime = .invalid
        lastAnalysisTime = -Double.infinity
        captureID = UUID()
        detector = FallDetector()
        careTracker = CareTracker()
        resetActivity()
        lastCareSample = -Double.infinity
        analyzedFrames = 0
        detectionStatus = "等待切回监控画面"
        stream = newStream
        status = "正在启动采集"

        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            try await newStream.startCapture()
            guard stream === newStream else { return }
            isRunning = true
            isBusy = false
            status = "采集中，可以切回监控 App"
            record(.monitoringStarted, at: .now)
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
        if isRunning {
            record(.monitoringStopped, at: .now)
            saveCoverage()
        }
        stream = nil
        captureID = UUID()
        detectionStatus = "检测已停止"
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
        guard type == .screen, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // The screen output is registered on DispatchQueue.main.
        MainActor.assumeIsolated {
            guard self.stream === stream, UIApplication.shared.applicationState == .background,
                  timestamp.isValid, timestamp != lastPresentationTime else { return }
            lastPresentationTime = timestamp
            let seconds = timestamp.seconds
            guard isRunning, !analysisInProgress, seconds.isFinite else { return }
            if seconds < lastAnalysisTime {
                detector = FallDetector()
                careTracker = CareTracker()
                resetActivity()
                lastCareSample = -Double.infinity
                lastAnalysisTime = -Double.infinity
            }
            guard seconds - lastAnalysisTime >= 0.22 else { return }
            lastAnalysisTime = seconds
            analyze(pixelBuffer, at: seconds)
        }
    }

    @MainActor
    private func analyze(_ pixelBuffer: CVPixelBuffer, at seconds: Double) {
        analysisInProgress = true
        let capture = captureID
        let sampleCare = seconds - lastCareSample >= 0.95
        if sampleCare { lastCareSample = seconds }
        let capturePreview = needsCalibrationImage && Date.now >= calibrationReadyAt
        let configuredRegions = regions
        let revision = regionRevision
        let observedAt = Date()
        poseQueue.async { [weak self] in
            let result = Result { try BodyPose.measure(in: pixelBuffer, region: configuredRegions.video) }
            let pose = try? result.get()
            let bedFace: BedFace?
            if sampleCare, case .success(.none) = result, let bed = configuredRegions.bed {
                bedFace = CareFrame.bedFace(pixelBuffer, in: bed)
            } else {
                bedFace = nil
            }
            let light = sampleCare ? CareFrame.brightness(pixelBuffer, in: configuredRegions.video) : nil
            let preview = capturePreview ? CareFrame.thumbnail(pixelBuffer) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.analysisInProgress = false
                guard self.captureID == capture, self.isRunning, self.regionRevision == revision else { return }
                self.consumeAnalysis(result, at: seconds)
                if case .success = result,
                   self.lastSessionAnalysis.map({ observedAt.timeIntervalSince($0) >= 0.95 || observedAt < $0 }) ?? true {
                    self.observeCoverage(at: observedAt)
                }
                if self.needsCalibrationImage, let preview {
                    self.calibrationImage = preview
                    self.needsCalibrationImage = false
                }
                if sampleCare {
                    let events = self.careTracker.update(pose: pose, bedFace: bedFace, brightness: light,
                                                         regions: configuredRegions, at: observedAt)
                    let activity = self.careTracker.activity(for: pose, bedFace: bedFace, regions: configuredRegions)
                    let checkOtherView = configuredRegions.toilet.map {
                        configuredRegions.secondVideo?.contains($0) == true
                    } ?? false
                    if activity == .atToilet || (!checkOtherView && (pose != nil || bedFace != nil)) {
                        self.observeActivity(activity, pose: pose, at: observedAt)
                    } else {
                        self.checkPersonPresence(in: pixelBuffer, regions: configuredRegions, pose: pose,
                                                 knownActivity: activity, at: observedAt)
                    }
                    for event in events {
                        guard event.kind == .possibleDanger else {
                            self.record(event.kind, at: event.date)
                            continue
                        }
                        let relatedFall = self.careEvents.first { $0.id == self.lastFallID }
                        let merged = relatedFall.map {
                            $0.delivery == .submitted && (0..<180).contains(event.date.timeIntervalSince($0.date))
                        } ?? false
                        let danger = self.record(.possibleDanger, at: event.date, delivery: merged ? .merged : .pending)
                        if !merged { self.sendCareAlert(danger) }
                    }
                }
            }
        }
    }

    @MainActor
    private func consumeAnalysis(_ result: Result<BodyPose?, Error>, at seconds: Double) {
        switch result {
        case .success(let pose):
            analyzedFrames += 1
            let state = detector.update(with: pose, at: seconds)
            if detectionStatus != state.label {
                detectionStatus = state.label
            }
            if state == .fall {
                let fall = record(.possibleFall, at: .now, delivery: .pending)
                lastFallID = fall.id
                sendCareAlert(fall)
            }
        case .failure:
            _ = detector.update(with: nil, at: seconds)
            detectionStatus = "人体姿态分析暂时失败，正在重试"
        }
    }

    @MainActor
    func requestCalibrationImage() {
        calibrationImage = nil
        calibrationReadyAt = Date.now.addingTimeInterval(7)
        needsCalibrationImage = true
    }

    @MainActor
    func saveRegions(_ selection: CareRegions) {
        regions = selection
        CareStore.save(selection, key: "care-regions")
        calibrationImage = nil
        needsCalibrationImage = false
        regionRevision = UUID()
        careTracker = CareTracker()
        resetActivity()
        detector = FallDetector()
    }

    @MainActor
    private func resetActivity() {
        activityTracker = CareActivityTracker()
        presenceRequest = nil
        lastActivitySample = .distantPast
        lastActivity = nil
    }

    @MainActor
    private func checkPersonPresence(in frame: CVPixelBuffer, regions: CareRegions, pose: BodyPose?,
                                     knownActivity: CareActivity, at date: Date) {
        guard presenceRequest == nil else { return }
        let request = UUID()
        presenceRequest = request
        Task { [weak self] in
            let activity = await SceneDetector.personPresence(in: frame, regions: regions)
            guard let self, self.presenceRequest == request else { return }
            self.presenceRequest = nil
            guard self.isRunning, date >= self.lastActivitySample,
                  Date.now.timeIntervalSince(date) < 3.5 else { return }
            if activity == .atToilet || knownActivity == .unclear {
                self.observeActivity(activity, pose: nil, at: date)
            } else {
                self.observeActivity(knownActivity, pose: pose, at: date)
            }
        }
    }

    @MainActor
    private func observeActivity(_ activity: CareActivity, pose: BodyPose?, at date: Date) {
        lastActivitySample = date
        if let observation = activityTracker.observe(activity, pose: pose, at: date) {
            lastActivity = observation
        }
    }

    @MainActor
    private func observeCoverage(at date: Date) {
        lastSessionAnalysis = date
        coverage.observe(at: date)
        if lastCoverageSave.map({ date.timeIntervalSince($0) < 0 || date.timeIntervalSince($0) >= 15 }) ?? true {
            saveCoverage()
        }
    }

    @MainActor
    private func saveCoverage() {
        CareStore.save(coverage, key: "care-coverage")
        lastCoverageSave = .now
    }

    @MainActor
    @discardableResult
    private func record(_ kind: CareEvent.Kind, at date: Date, delivery: CareEvent.Delivery? = nil) -> CareEvent {
        let event = CareEvent(kind: kind, date: date, delivery: delivery)
        let cutoff = Date.now.addingTimeInterval(-30 * 24 * 3600)
        var entries = careEvents.filter { $0.date >= cutoff }
        entries.append(event)
        careEvents = Array(entries.sorted { $0.date > $1.date }.prefix(2000))
        CareStore.save(careEvents, key: "care-events")
        return event
    }

    @MainActor
    func reviewAlert(_ id: UUID) {
        guard let index = careEvents.firstIndex(where: { $0.id == id && $0.requiresReview }) else { return }
        careEvents[index].reviewedAt = .now
        CareStore.save(careEvents, key: "care-events")
    }

    @MainActor
    private func updateDelivery(_ delivery: CareEvent.Delivery, for id: UUID) {
        guard let index = careEvents.firstIndex(where: { $0.id == id }) else { return }
        careEvents[index].delivery = delivery
        CareStore.save(careEvents, key: "care-events")
    }

    @MainActor
    func refreshNotificationSettings() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if Task.isCancelled { return }
        let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .ephemeral
        notificationNeedsSetup = !allowed || settings.alertSetting != .enabled || settings.soundSetting != .enabled
        if !allowed {
            notificationSettingsLabel = "未允许完整通知"
        } else if settings.alertSetting != .enabled || settings.soundSetting != .enabled {
            notificationSettingsLabel = "提醒样式或声音未开启"
        } else {
            notificationSettingsLabel = "已允许提醒与声音"
            if alertProblem == "系统通知权限未开启。" { alertProblem = nil }
        }
    }

    @MainActor
    private func sendCareAlert(_ event: CareEvent) {
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus != .denied, settings.authorizationStatus != .notDetermined else {
                updateDelivery(.blocked, for: event.id)
                alertProblem = "系统通知权限未开启。"
                return
            }

            let content = UNMutableNotificationContent()
            content.title = event.kind == .possibleFall ? "疑似跌倒" : "请查看监控"
            content.body = event.kind == .possibleFall
                ? "检测到疑似跌倒，请查看实时画面。"
                : "检测到疑似异常，请查看实时画面。"
            content.sound = .default
            let request = UNNotificationRequest(identifier: event.id.uuidString, content: content, trigger: nil)
            do {
                try await center.add(request)
                let soundEnabled = settings.soundSetting == .enabled && settings.authorizationStatus != .provisional
                updateDelivery(soundEnabled ? .submitted : .silent, for: event.id)
                alertProblem = nil
            } catch {
                updateDelivery(.failed, for: event.id)
                alertProblem = "\(event.kind.title)，通知提交失败：\(error.localizedDescription)"
            }
        }
    }

    @MainActor
    func armSoundTest() async {
        let center = UNUserNotificationCenter.current()
        do {
            let authorized = try await center.requestAuthorization(options: [.alert, .sound])
            await refreshNotificationSettings()
            guard authorized else {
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


private struct BodyPose {
    var center: CGPoint
    var torsoLength: CGFloat
    var roomPosition: CGPoint
    var verticalFraction: CGFloat

    static func measure(in frame: CVPixelBuffer, region: CGRect?) throws -> BodyPose? {
        let request = VNDetectHumanBodyPoseRequest()
        try VNImageRequestHandler(cvPixelBuffer: frame, options: [:]).perform([request])
        let aspect = CGFloat(CVPixelBufferGetWidth(frame)) / CGFloat(CVPixelBufferGetHeight(frame))
        let poses = (request.results ?? []).compactMap { observation -> BodyPose? in
            guard let points = try? observation.recognizedPoints(.all) else { return nil }
            func midpoint(_ left: VNHumanBodyPoseObservation.JointName, _ right: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                let reliable = [points[left], points[right]].compactMap { $0 }.filter { $0.confidence >= 0.35 }
                guard !reliable.isEmpty else { return nil }
                let count = CGFloat(reliable.count)
                let sum = reliable.reduce(CGPoint.zero) { total, point in
                    CGPoint(x: total.x + point.location.x, y: total.y + point.location.y)
                }
                return CGPoint(x: aspect * sum.x / count, y: sum.y / count)
            }
            guard let shoulder = midpoint(.leftShoulder, .rightShoulder),
                  let hip = midpoint(.leftHip, .rightHip) else { return nil }
            let position = CGPoint(x: hip.x / aspect, y: 1 - hip.y)
            if let region, !region.contains(position) { return nil }
            let height = abs(shoulder.y - hip.y)
            let length = hypot(shoulder.x - hip.x, height)
            guard length >= 0.025 else { return nil }
            return BodyPose(
                center: CGPoint(x: (shoulder.x + hip.x) / 2, y: (shoulder.y + hip.y) / 2),
                torsoLength: length,
                roomPosition: position,
                verticalFraction: height / length
            )
        }
        // Do not join postures from different people into a fall.
        return poses.count == 1 ? poses.first : nil
    }
}

private struct FallDetector {
    enum State {
        case waiting, upright, watching, fall, alerted

        var label: String {
            switch self {
            case .waiting: "等待清晰的单人画面"
            case .upright: "已识别站立姿态"
            case .watching: "正在确认疑似倒地"
            case .fall, .alerted: "检测到疑似跌倒，请查看监控"
            }
        }
    }

    private var lastTime: Double?
    private var uprightSince: Double?
    private var reference: (pose: BodyPose, time: Double)?
    private var candidateSince: Double?
    private var didAlert = false

    mutating func update(with pose: BodyPose?, at time: Double) -> State {
        if let lastTime, time - lastTime > 0.85 || time < lastTime {
            self = FallDetector()
        }
        lastTime = time
        guard let pose else {
            uprightSince = nil
            reference = nil
            candidateSince = nil
            return didAlert ? .alerted : .waiting
        }

        if pose.verticalFraction >= 0.82 {
            candidateSince = nil
            uprightSince = uprightSince ?? time
            if let uprightSince, time - uprightSince >= 0.45 {
                reference = (pose, time)
                didAlert = false
            }
            return didAlert ? .alerted : .upright
        }

        uprightSince = nil
        if didAlert { return .alerted }
        guard pose.verticalFraction <= 0.47, let reference,
              abs(pose.center.x - reference.pose.center.x) <= 2.0 * reference.pose.torsoLength,
              reference.pose.center.y - pose.center.y >= 0.55 * reference.pose.torsoLength else {
            candidateSince = nil
            return .waiting
        }

        if let candidateSince {
            if time - candidateSince >= 1.25 {
                didAlert = true
                return .fall
            }
            return .watching
        }

        guard time - reference.time <= 1.45 else { return .waiting }
        candidateSince = time
        return .watching
    }
}

enum CareStore {
    static func load<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save<Value: Encodable>(_ value: Value, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

struct CareEvent: Identifiable, Codable {
    enum Kind: String, Codable {
        case lightsOn, lightsOff, toilet, possibleSleep, leftBed, possibleFall, possibleDanger
        case monitoringStarted, monitoringStopped

        var isAlert: Bool { self == .possibleFall || self == .possibleDanger }

        var title: String {
            switch self {
            case .lightsOn: "疑似开灯"
            case .lightsOff: "疑似关灯"
            case .toilet: "进入马桶区并停留"
            case .possibleSleep: "疑似入睡"
            case .leftBed: "疑似入睡后离开床区"
            case .possibleFall: "疑似跌倒"
            case .possibleDanger: "床区外持续低位不动"
            case .monitoringStarted: "开始监控"
            case .monitoringStopped: "监控停止或中断"
            }
        }
    }

    enum Delivery: String, Codable {
        case pending, submitted, silent, blocked, failed, merged

        var label: String {
            switch self {
            case .pending: "通知提交结果未确认"
            case .submitted: "已提交系统通知，响铃情况以设备为准"
            case .silent: "已提交系统通知，系统未开放声音"
            case .blocked: "系统通知权限未开启"
            case .failed: "通知提交失败"
            case .merged: "已合并到刚才的疑似跌倒通知"
            }
        }
    }

    var id = UUID()
    var kind: Kind
    var date: Date
    var delivery: Delivery? = nil
    var reviewedAt: Date? = nil

    var requiresReview: Bool { kind.isAlert && delivery != .merged && reviewedAt == nil }
}

struct CareCoverage: Codable {
    private var observedMinutes: Set<Int> = []
    private(set) var lastAnalysis: Date?

    mutating func observe(at date: Date) {
        let minute = Self.minute(at: date)
        if observedMinutes.insert(minute).inserted {
            // Retain enough history for the rolling report and bound the stored data.
            observedMinutes = observedMinutes.filter { (minute - 1440...minute).contains($0) }
        }
        lastAnalysis = date
    }

    struct Gap: Identifiable {
        let start: Date
        let end: Date
        var id: Date { start }
    }

    func report(endingAt date: Date) -> (sampled: Int, gaps: [Gap]) {
        let endMinute = Self.minute(at: date)
        var sampled = 0
        var gaps: [Gap] = []
        var gapStart: Int?
        for minute in (endMinute - 719)...endMinute {
            if observedMinutes.contains(minute) {
                sampled += 1
                if let start = gapStart {
                    gaps.append(Gap(start: Self.date(at: start), end: Self.date(at: minute)))
                    gapStart = nil
                }
            } else if gapStart == nil {
                gapStart = minute
            }
        }
        if let start = gapStart {
            gaps.append(Gap(start: Self.date(at: start), end: date))
        }
        return (sampled, gaps)
    }

    private static func date(at minute: Int) -> Date {
        Date(timeIntervalSince1970: Double(minute) * 60)
    }

    private static func minute(at date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / 60))
    }
}

struct CareRegions: Codable, Equatable {
    enum Area: String, CaseIterable, Identifiable {
        case video = "画面一"
        case secondVideo = "画面二"
        case bed = "床"
        case toilet = "马桶"
        var id: Self { self }
        var color: Color {
            switch self {
            case .video: .blue
            case .secondVideo: .teal
            case .bed: .yellow
            case .toilet: .purple
            }
        }
    }

    var video: CGRect?
    var secondVideo: CGRect?
    var bed: CGRect?
    var toilet: CGRect?

    var videoSources: [CGRect] { [video, secondVideo].compactMap { $0 } }

    subscript(area: Area) -> CGRect? {
        get {
            switch area {
            case .video: video
            case .secondVideo: secondVideo
            case .bed: bed
            case .toilet: toilet
            }
        }
        set {
            switch area {
            case .video: video = newValue
            case .secondVideo: secondVideo = newValue
            case .bed: bed = newValue
            case .toilet: toilet = newValue
            }
        }
    }

    var canSave: Bool {
        guard let video else { return false }
        if let secondVideo, !video.intersection(secondVideo).isEmpty { return false }
        if let bed, !videoSources.contains(where: { $0.contains(bed) }) { return false }
        if let toilet, !videoSources.contains(where: { $0.contains(toilet) }) { return false }
        if let bed, let toilet, bed.intersects(toilet) { return false }
        return true
    }

    var fullyConfigured: Bool { canSave && bed != nil && toilet != nil }

    var setupLabel: String {
        if fullyConfigured { return "已设置" }
        if bed != nil { return "已设置床区" }
        return "床区待设置"
    }

    static func toVision(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
    }
}

private struct BedFace {
    // Coordinates in the same normalized screen space as the saved regions.
    let position: CGPoint
    let isSideways: Bool
}

private enum CareFrame {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func thumbnail(_ frame: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: frame)
        let factor = min(1, 1280 / max(image.extent.width, image.extent.height))
        let thumbnail = image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        return context.createCGImage(thumbnail, from: thumbnail.extent)
    }

    static func bedFace(_ frame: CVPixelBuffer, in rect: CGRect) -> BedFace? {
        let normalized = CareRegions.toVision(rect)
        let image = CIImage(cvPixelBuffer: frame)
        let bounds = CGRect(x: normalized.minX * image.extent.width, y: normalized.minY * image.extent.height,
                            width: normalized.width * image.extent.width, height: normalized.height * image.extent.height)
            .integral.intersection(image.extent)
        guard !bounds.isNull, bounds.width >= 48, bounds.height >= 48,
              let crop = context.createCGImage(image, from: bounds) else { return nil }

        guard let face = visibleFaces(in: crop).first else { return nil }
        let position = CGPoint(
            x: (bounds.minX + face.rect.midX * bounds.width) / image.extent.width,
            y: 1 - (bounds.minY + face.rect.midY * bounds.height) / image.extent.height
        )
        return BedFace(position: position, isSideways: face.isSideways)
    }

    static func visibleFaces(in image: CGImage, singleOnly: Bool = true) -> [(rect: CGRect, isSideways: Bool)] {
        // Try a quarter turn if a person's head lies sideways.
        for orientation in [CGImagePropertyOrientation.up, .left, .right] {
            let request = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
            do { try handler.perform([request]) } catch { continue }
            let faces = (request.results ?? []).filter { $0.confidence >= 0.65 }
            if singleOnly && faces.count > 1 { return [] }
            if faces.isEmpty { continue }
            return faces.map { face in
                let box = face.boundingBox
                let original: CGRect
                switch orientation {
                case .left:
                    original = CGRect(x: box.minY, y: 1 - box.maxX, width: box.height, height: box.width)
                case .right:
                    original = CGRect(x: 1 - box.maxY, y: box.minX, width: box.height, height: box.width)
                default:
                    original = box
                }
                let sideways = face.roll.map { roll in
                    switch orientation {
                    case .left, .right: abs(roll.doubleValue) <= 0.45
                    default: (1.10...2.04).contains(abs(roll.doubleValue))
                    }
                } ?? false
                return (original, sideways)
            }
        }
        return []
    }

    static func brightness(_ frame: CVPixelBuffer, in rect: CGRect?) -> Double? {
        guard let rect else { return nil }
        let normalized = CareRegions.toVision(rect)
        let image = CIImage(cvPixelBuffer: frame)
        let bounds = CGRect(x: normalized.minX * image.extent.width, y: normalized.minY * image.extent.height,
                            width: normalized.width * image.extent.width, height: normalized.height * image.extent.height)
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: bounds)])
        var sample = [UInt8](repeating: 0, count: 4)
        sample.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress else { return }
            context.render(average, toBitmap: address, rowBytes: 4, bounds: average.extent, format: .RGBA8,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        guard sample[3] > 0 else { return nil }
        return (0.2126 * Double(sample[0]) + 0.7152 * Double(sample[1]) + 0.0722 * Double(sample[2])) / 255
    }
}

private struct CareTracker {
    private var lastSample: Date?
    private var ambient: Double?
    private var changingLight: (on: Bool, start: Date)?
    private var toiletSince: Date?
    private var toiletExitSince: Date?
    private var toiletArmed = false
    private var resting: (position: CGPoint, start: Date)?
    private var sleepRecorded = false
    private var continuousSleepEvidence = false
    private var lastRestingPose: Date?
    private var restingFromFace = false
    private var awayFromBedSince: Date?
    private var floorRest: (position: CGPoint, start: Date)?
    private var floorDangerRecorded = false

    mutating func update(pose: BodyPose?, bedFace: BedFace?, brightness: Double?, regions: CareRegions, at date: Date)
        -> [(kind: CareEvent.Kind, date: Date)] {
        if let lastSample, !(0...3.5).contains(date.timeIntervalSince(lastSample)) {
            // Keep confirmed states, but do not add time across a monitoring gap.
            ambient = nil
            changingLight = nil
            toiletSince = nil
            toiletExitSince = nil
            toiletArmed = false
            resting = nil
            lastRestingPose = nil
            continuousSleepEvidence = false
            awayFromBedSince = nil
            floorRest = nil
        }
        lastSample = date
        var events: [(kind: CareEvent.Kind, date: Date)] = []
        if let brightness, let light = updateLight(brightness, at: date) { events.append(light) }
        guard let pose else {
            toiletSince = nil
            toiletExitSince = nil
            awayFromBedSince = nil
            floorRest = nil
            if let bedFace {
                let event = updateBed(inBed: true, restingPoint: bedFace.isSideways ? bedFace.position : nil,
                                      fromFace: true, at: date)
                if let event { events.append(event) }
            } else if lastRestingPose.map({ date.timeIntervalSince($0) > 8 }) ?? true {
                resting = nil
                continuousSleepEvidence = false
            }
            return events
        }
        let atToilet = regions.toilet?.contains(pose.roomPosition) == true
        let inBed = regions.bed?.contains(pose.roomPosition) == true
        if regions.toilet != nil, let event = updateToilet(atToilet, at: date) { events.append(event) }
        if regions.bed != nil,
           let event = updateBed(inBed: inBed, restingPoint: pose.verticalFraction <= 0.60 ? pose.roomPosition : nil,
                                 fromFace: false, at: date) {
            events.append(event)
        }
        if regions.fullyConfigured, let event = updateFloor(pose, outsideCareAreas: !inBed && !atToilet, at: date) {
            events.append(event)
        }
        return events
    }

    func activity(for pose: BodyPose?, bedFace: BedFace?, regions: CareRegions) -> CareActivity {
        guard let pose else {
            guard let bedFace else { return .unclear }
            if bedFace.isSideways {
                return continuousSleepEvidence ? .possibleSleepFromFace : .restingWithCover
            }
            return .faceInBed
        }
        if regions.bed?.contains(pose.roomPosition) == true {
            if continuousSleepEvidence { return .possibleSleep }
            return pose.verticalFraction <= 0.60 ? .lyingInBed : .inBed
        }
        if regions.toilet?.contains(pose.roomPosition) == true { return .atToilet }
        if pose.verticalFraction <= 0.47 {
            return regions.fullyConfigured ? .lowOutsideBed : .horizontal
        }
        if pose.verticalFraction >= 0.82 { return .upright }
        return .unclearPosture
    }

    private mutating func updateLight(_ level: Double, at date: Date) -> (CareEvent.Kind, Date)? {
        guard let ambient else {
            self.ambient = level
            return nil
        }
        let difference = level - ambient
        guard abs(difference) >= 0.14 else {
            changingLight = nil
            self.ambient = 0.95 * ambient + 0.05 * level
            return nil
        }
        let on = difference > 0
        if let changingLight, changingLight.on == on {
            if date.timeIntervalSince(changingLight.start) >= 8 {
                self.changingLight = nil
                self.ambient = level
                return (on ? .lightsOn : .lightsOff, changingLight.start)
            }
        } else {
            changingLight = (on, date)
        }
        return nil
    }

    private mutating func updateToilet(_ inside: Bool, at date: Date) -> (CareEvent.Kind, Date)? {
        if inside {
            toiletExitSince = nil
            guard toiletArmed else { return nil }
            let start = toiletSince ?? date
            toiletSince = start
            guard date.timeIntervalSince(start) >= 8 else { return nil }
            toiletArmed = false
            toiletSince = nil
            return (.toilet, start)
        }
        toiletSince = nil
        let start = toiletExitSince ?? date
        toiletExitSince = start
        if date.timeIntervalSince(start) >= 3 { toiletArmed = true }
        return nil
    }

    private mutating func updateBed(inBed: Bool, restingPoint: CGPoint?, fromFace: Bool, at date: Date)
        -> (CareEvent.Kind, Date)? {
        guard inBed else {
            resting = nil
            continuousSleepEvidence = false
            guard sleepRecorded else { return nil }
            let start = awayFromBedSince ?? date
            awayFromBedSince = start
            guard date.timeIntervalSince(start) >= 10 else { return nil }
            sleepRecorded = false
            awayFromBedSince = nil
            return (.leftBed, start)
        }
        awayFromBedSince = nil
        guard let restingPoint else {
            resting = nil
            continuousSleepEvidence = false
            return nil
        }
        if restingFromFace != fromFace { resting = nil }
        restingFromFace = fromFace
        lastRestingPose = date
        let state = Self.stationary(restingPoint, previous: resting, at: date)
        resting = state
        continuousSleepEvidence = date.timeIntervalSince(state.start) >= 15 * 60
        guard continuousSleepEvidence, !sleepRecorded else { return nil }
        sleepRecorded = true
        return (.possibleSleep, state.start)
    }

    private mutating func updateFloor(_ pose: BodyPose, outsideCareAreas: Bool, at date: Date) -> (CareEvent.Kind, Date)? {
        guard outsideCareAreas, pose.verticalFraction <= 0.47 else {
            floorRest = nil
            floorDangerRecorded = false
            return nil
        }
        let state = Self.stationary(pose.roomPosition, previous: floorRest, at: date)
        if state.start == date { floorDangerRecorded = false }
        floorRest = state
        guard !floorDangerRecorded, date.timeIntervalSince(state.start) >= 2 * 60 else { return nil }
        floorDangerRecorded = true
        return (.possibleDanger, date)
    }

    private static func stationary(_ point: CGPoint, previous: (position: CGPoint, start: Date)?, at date: Date)
        -> (position: CGPoint, start: Date) {
        if let previous, hypot(previous.position.x - point.x, previous.position.y - point.y) <= 0.035 {
            return previous
        }
        return (point, date)
    }
}

struct CareReportView: View {
    @ObservedObject var check: ScreenCheck

    var body: some View {
        TimelineView(.everyMinute) { context in
            let end = max(context.date, .now)
            let endMinute = floor(end.timeIntervalSince1970 / 60) * 60
            let start = Date(timeIntervalSince1970: endMinute - 719 * 60)
            let events = check.careEvents.filter { (start...end).contains($0.date) }
            let coverage = check.coverage.report(endingAt: end)
            let sampled = coverage.sampled
            List {
                Section("画面记录") {
                    Text("\(start.formatted(date: .abbreviated, time: .shortened)) 至 \(end.formatted(date: .abbreviated, time: .shortened))")
                    if sampled == 0 {
                        Text("这段时间没有可核实的分析记录。升级后会从第一次收到分析结果开始统计。")
                    } else {
                        LabeledContent("有分析结果的分钟", value: "\(sampled) / 720")
                        LabeledContent("没有分析结果的分钟", value: "\(720 - sampled)")
                        Text("某一分钟有结果，表示至少成功分析过一帧。画面中可能没有可辨认的人。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let latest = check.coverage.lastAnalysis {
                        LabeledContent("最近一次分析", value: latest.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                if sampled > 0 && !coverage.gaps.isEmpty {
                    Section("最近没有分析结果的时段") {
                        ForEach(Array(coverage.gaps.suffix(5).reversed())) { gap in
                            if gap.end == end {
                                LabeledContent("至今无结果", value: gap.start.formatted(date: .abbreviated, time: .shortened))
                            } else {
                                Text("\(gap.start.formatted(date: .abbreviated, time: .shortened)) 至 \(gap.end.formatted(date: .abbreviated, time: .shortened))")
                            }
                        }
                        if coverage.gaps.count > 5 {
                            Text("仅显示最近 5 段，共 \(coverage.gaps.count) 段")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("识别到的事件") {
                    if sampled == 0 && events.isEmpty {
                        Text("暂无可统计的记录")
                    } else {
                        LabeledContent("疑似跌倒", value: "\(count(.possibleFall, in: events)) 次")
                        LabeledContent("持续低位不动", value: check.regions.fullyConfigured || count(.possibleDanger, in: events) > 0
                                       ? "\(count(.possibleDanger, in: events)) 次" : "待设置区域")
                        LabeledContent("马桶区停留", value: check.regions.toilet != nil || count(.toilet, in: events) > 0
                                       ? "\(count(.toilet, in: events)) 次" : "待设置区域")
                        LabeledContent("疑似开灯 / 关灯", value: "\(count(.lightsOn, in: events)) / \(count(.lightsOff, in: events)) 次")
                        LabeledContent("疑似入睡", value: check.regions.bed != nil || count(.possibleSleep, in: events) > 0
                                       ? "\(count(.possibleSleep, in: events)) 次" : "待设置区域")
                    }
                }
                Section("最近识别") {
                    CareActivityRow(observation: check.lastActivity, monitoring: check.isRunning)
                }
                Section("事件时间线") {
                    if events.isEmpty {
                        Text(sampled == 0 ? "暂无事件记录" : "已分析的画面中没有识别到事件")
                    }
                    ForEach(events) { event in
                        LabeledContent(event.kind.title, value: event.date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                Section {
                    Text("仅统计采集期间识别到的事件。亮度变化、马桶区停留和疑似入睡均为估计。")
                }
            }
        }
        .navigationTitle("最近 12 小时")
    }

    private func count(_ kind: CareEvent.Kind, in events: [CareEvent]) -> Int {
        events.filter { $0.kind == kind }.count
    }
}

struct CareAlertsView: View {
    @ObservedObject var check: ScreenCheck

    var body: some View {
        let alerts = check.careEvents.filter { $0.kind.isAlert }
        let pending = alerts.filter(\.requiresReview)
        let history = alerts.filter { !$0.requiresReview }
        List {
            Section("待查看") {
                if pending.isEmpty {
                    Text("暂无待查看告警")
                }
                ForEach(pending) { event in
                    alertRow(event)
                }
            }
            if !history.isEmpty {
                Section("告警历史") {
                    ForEach(history) { event in
                        alertRow(event)
                    }
                }
            }
        }
        .navigationTitle("告警记录")
    }

    private func alertRow(_ event: CareEvent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(event.kind.title).font(.headline)
            Text(event.date.formatted(date: .abbreviated, time: .shortened))
            Text(event.delivery?.label ?? "旧版本未记录通知提交结果")
            if let reviewedAt = event.reviewedAt {
                Text("已查看 · \(reviewedAt.formatted(date: .abbreviated, time: .shortened))")
            }
            if event.requiresReview {
                Button("标为已查看") { check.reviewAlert(event.id) }
                    .buttonStyle(.borderless)
            }
        }
        .foregroundStyle(.primary)
    }
}

private struct SceneObject: Identifiable {
    let id = UUID()
    let label: String
    let region: CareRegions.Area?
    let color: Color
    let rect: CGRect
}

private enum SceneDetector {
    private static let queue = DispatchQueue(label: "ScreenCheck.scene", qos: .userInitiated)
    private static let model: VNCoreMLModel? = {
        let bundle = Bundle.main
        let name = "YOLOv3TinyInt8LUT"
        let compiledURL: URL
        if let bundled = bundle.url(forResource: name, withExtension: "mlmodelc") {
            compiledURL = bundled
        } else if let source = bundle.url(forResource: name, withExtension: "mlmodel"),
                  let compiled = try? MLModel.compileModel(at: source) {
            compiledURL = compiled
        } else {
            return nil
        }
        guard let model = try? MLModel(contentsOf: compiledURL) else { return nil }
        return try? VNCoreMLModel(for: model)
    }()

    enum Failure: LocalizedError {
        case modelUnavailable, cropUnavailable

        var errorDescription: String? {
            switch self {
            case .modelUnavailable: "安装包中的物体识别模型无法加载。"
            case .cropUnavailable: "视频框太小，请重新框选视频区域。"
            }
        }
    }

    static func scan(_ image: CGImage, sources: [CGRect]) async throws -> [SceneObject] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    if sources.isEmpty { return try detect(in: image, source: nil) }
                    return try sources.flatMap { try detect(in: image, source: $0) }
                })
            }
        }
    }

    static func personPresence(in frame: CVPixelBuffer, regions: CareRegions) async -> CareActivity {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: detectPerson(in: frame, regions: regions))
            }
        }
    }

    private static func detectPerson(in frame: CVPixelBuffer, regions: CareRegions) -> CareActivity {
        guard let image = CareFrame.thumbnail(frame) else { return .presenceUnavailable }
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        var sources = regions.videoSources
        if !sources.isEmpty {
            // Check the commode view first so a person in the other view cannot hide this result.
            if let toilet = regions.toilet, let index = sources.firstIndex(where: { $0.contains(toilet) }) {
                let toiletSource = sources.remove(at: index)
                sources.insert(toiletSource, at: 0)
            }
        } else if image.height > image.width {
            // Overlapping crops retain more detail in stacked portrait video feeds.
            let offsets: [CGFloat] = [0.10, 0.36, 0.56]
            sources = offsets.map { CGRect(x: 0, y: $0, width: 1, height: 0.44) } + [full]
        } else {
            sources = [full]
        }

        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var detected = false
        var analyzed = false
        for source in sources {
            guard !detected || regions.toilet.map({ source.contains($0) }) == true else { continue }
            guard let (crop, frame) = try? croppedImage(image, to: source) else { continue }
            func activity(for boxes: [CGRect]) -> CareActivity? {
                for box in boxes {
                    let local = CareRegions.toVision(box)
                    let rect = CGRect(x: (frame.minX + local.minX * frame.width) / width,
                                      y: (frame.minY + local.minY * frame.height) / height,
                                      width: local.width * frame.width / width, height: local.height * frame.height / height)
                    detected = true
                    if let toilet = regions.toilet, source.contains(toilet) {
                        let lowerCenter = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.72)
                        if toilet.contains(lowerCenter) { return .atToilet }
                    }
                }
                return nil
            }

            if let boxes = try? upperBodyBoxes(in: crop) {
                analyzed = true
                if let match = activity(for: boxes) { return match }
            }
            if detected, regions.toilet.map({ source.contains($0) }) != true { return .personVisible }
            if let objects = try? recognizeObjects(in: crop) {
                analyzed = true
                let boxes = objects.compactMap { observation -> CGRect? in
                    guard let label = observation.labels.first, label.identifier.lowercased() == "person",
                          min(observation.confidence, label.confidence) >= 0.35 else { return nil }
                    return observation.boundingBox
                }
                if let match = activity(for: boxes) { return match }
            }
        }
        if detected { return .personVisible }
        return analyzed ? .unclear : .presenceUnavailable
    }

    private static func upperBodyBoxes(in image: CGImage) throws -> [CGRect] {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).filter { $0.confidence >= 0.60 }.map(\.boundingBox)
    }

    private static func croppedImage(_ image: CGImage, to normalized: CGRect) throws -> (CGImage, CGRect) {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let limits = CGRect(x: 0, y: 0, width: width, height: height)
        let frame = CGRect(x: normalized.minX * width, y: normalized.minY * height,
                           width: normalized.width * width, height: normalized.height * height)
            .integral.intersection(limits)
        guard !frame.isNull, frame.width >= 48, frame.height >= 48, let crop = image.cropping(to: frame) else {
            throw Failure.cropUnavailable
        }
        return (crop, frame)
    }

    private static func recognizeObjects(in image: CGImage) throws -> [VNRecognizedObjectObservation] {
        guard let model else { throw Failure.modelUnavailable }
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        guard let observations = request.results as? [VNRecognizedObjectObservation] else {
            throw Failure.modelUnavailable
        }
        return observations
    }

    private static func detect(in image: CGImage, source: CGRect?) throws -> [SceneObject] {
        let normalized = source ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let (crop, frame) = try croppedImage(image, to: normalized)
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)

        func inScreenshot(_ local: CGRect) -> CGRect {
            CGRect(x: (frame.minX + local.minX * frame.width) / width,
                   y: (frame.minY + local.minY * frame.height) / height,
                   width: local.width * frame.width / width, height: local.height * frame.height / height)
                .intersection(normalized)
        }

        let observations = try recognizeObjects(in: crop)
        let commonNames = ["person": "人", "chair": "椅子", "couch": "沙发", "dining table": "桌子",
                           "bottle": "瓶子", "cup": "杯子", "cat": "猫", "dog": "狗",
                           "backpack": "背包", "cell phone": "手机", "cellphone": "手机", "remote": "遥控器", "book": "书",
                           "tv": "电视", "tvmonitor": "电视", "potted plant": "盆栽", "pottedplant": "盆栽",
                           "teddy bear": "毛绒玩具", "teddybear": "毛绒玩具", "diningtable": "桌子", "sofa": "沙发"]
        var objects: [SceneObject] = []
        for observation in observations.sorted(by: { $0.confidence > $1.confidence }) {
            guard let label = observation.labels.first else { continue }
            let name = label.identifier.lowercased()
            let region: CareRegions.Area? = name == "bed" ? .bed : name == "toilet" ? .toilet : nil
            let confidence = min(observation.confidence, label.confidence)
            guard confidence >= (region == nil ? 0.45 : 0.30) else { continue }
            let rect = inScreenshot(CareRegions.toVision(observation.boundingBox))
            guard !rect.isNull, rect.width > 0, rect.height > 0 else { continue }
            objects.append(SceneObject(label: region?.rawValue ?? commonNames[name] ?? name,
                                       region: region, color: region?.color ?? .cyan, rect: rect))
        }
        let important = objects.filter { $0.region != nil }
        let other = objects.filter { $0.region == nil }.prefix(10)
        let people = ((try? upperBodyBoxes(in: crop)) ?? []).compactMap { box -> SceneObject? in
            let rect = inScreenshot(CareRegions.toVision(box))
            if objects.contains(where: { $0.label == "人" && $0.rect.intersects(rect) }) { return nil }
            return SceneObject(label: "上半身", region: nil, color: .cyan, rect: rect)
        }
        let faces = CareFrame.visibleFaces(in: crop, singleOnly: false).map {
            SceneObject(label: "头脸", region: nil, color: .red, rect: inScreenshot(CareRegions.toVision($0.rect)))
        }
        let shoes = footwear(in: crop).map {
            SceneObject(label: "疑似鞋／拖鞋", region: nil, color: .mint, rect: inScreenshot($0))
        }
        return (important + people + faces + shoes + Array(other)).filter { !$0.rect.isNull && !$0.rect.isEmpty }
    }

    private static func footwear(in image: CGImage) -> [CGRect] {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let saliency = VNGenerateObjectnessBasedSaliencyImageRequest()
        try? handler.perform([saliency])
        var proposals = (saliency.results?.first?.salientObjects ?? []).map {
            CareRegions.toVision($0.boundingBox)
        }.filter { rect in
            rect.width >= 0.045 && rect.height >= 0.055 && rect.width * rect.height <= 0.30
        }
        // Include small regions the saliency model might miss, such as shoes beside a bed.
        for y in [0.0, 0.31, 0.62] {
            for x in [0.0, 0.23, 0.46, 0.69] {
                proposals.append(CGRect(x: x, y: y, width: 0.31, height: 0.38))
            }
        }
        let labels: Set<String> = ["shoe", "shoes", "slipper", "slippers", "sandal", "sandals",
                                   "footwear", "sneaker", "sneakers", "running shoe", "loafer"]
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var found: [CGRect] = []
        for rect in proposals {
            if found.contains(where: {
                let overlap = $0.intersection(rect)
                return !overlap.isNull && overlap.width * overlap.height / (rect.width * rect.height) > 0.55
            }) { continue }
            let bounds = CGRect(x: rect.minX * width, y: rect.minY * height,
                                width: rect.width * width, height: rect.height * height).integral
            guard let crop = image.cropping(to: bounds) else { continue }
            let classify = VNClassifyImageRequest()
            let regionHandler = VNImageRequestHandler(cgImage: crop, options: [:])
            guard (try? regionHandler.perform([classify])) != nil,
                  let first = classify.results?.first, first.confidence >= 0.55 else { continue }
            let categories = first.identifier.lowercased().split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: " ")
            }
            if categories.contains(where: { labels.contains($0) }) {
                found.append(rect)
                if found.count == 3 { break }
            }
        }
        return found
    }
}

struct CareCalibrationView: View {
    @ObservedObject var check: ScreenCheck
    @State private var draft = CareRegions()
    @State private var area = CareRegions.Area.video
    @State private var drag: CGRect?
    @State private var editing = false
    @State private var objects: [SceneObject] = []
    @State private var isScanning = false
    @State private var scanError: String?

    var body: some View {
        Form {
            if let image = check.calibrationImage {
                Section {
                    if isScanning {
                        ProgressView("正在识别画面")
                    } else if let scanError {
                        Text(scanError)
                    } else if objects.isEmpty {
                        Text("这张画面暂未识别到物体，可手动框选。")
                    } else {
                        Text("黄 床 · 红 头脸 · 紫 马桶 · 绿 疑似鞋")
                            .font(.footnote)
                    }
                    Picker("要框选的区域", selection: $area) {
                        ForEach(CareRegions.Area.allCases) { item in Text(item.rawValue).tag(item) }
                    }
                    .pickerStyle(.segmented)
                    selectionImage(image)
                    Button("重新获取监控画面") { check.requestCalibrationImage() }
                        .disabled(!check.isRunning)
                    Text("双画面请用「画面一」框床所在的那一路，再用「画面二」框另一路。两框对齐视频边缘。")
                        .font(.footnote)
                    ForEach(objects.filter { $0.region != nil }) { object in
                        if let region = object.region {
                            Button("使用这个\(region.rawValue)框") {
                                area = region
                                draft[region] = object.rect
                            }
                            .disabled(draft.video == nil)
                        }
                    }
                    if !draft.canSave && draft.video != nil {
                        Text("两路画面不能重叠。床和马桶各自放在对应的视频框内。")
                            .font(.footnote)
                    }
                    if draft[area] != nil {
                        Button("清除当前框选") { draft[area] = nil }
                    }
                    Button("保存区域") { check.saveRegions(draft) }
                        .disabled(!draft.canSave)
                } footer: {
                    Text("便椅漏检时，选择「马桶」，框住便椅座位和坐下时的腰部位置，再保存。")
                }
                .task(id: draft.videoSources) {
                    await scan(image)
                }
            } else {
                Section {
                    Text(check.regions.bed != nil ? "床区已保存。摄像头位置或预览布局变动后，请重新框选。" : "先开始采集，再获取一张用来框选区域的画面。")
                    Button(check.needsCalibrationImage ? "重新等待监控画面" : "获取校准画面") {
                        draft = check.regions
                        editing = true
                        check.requestCalibrationImage()
                    }
                    .disabled(!check.isRunning)
                    if check.needsCalibrationImage {
                        Text("马上切到小鹰看看，保持实时画面显示至少 10 秒，再回到这里。")
                    }
                }
            }
        }
        .navigationTitle("设置监控区域")
        .onAppear {
            if !editing { draft = check.regions }
        }
    }

    @MainActor
    private func scan(_ image: CGImage) async {
        isScanning = true
        scanError = nil
        objects = []
        let sources = draft.videoSources
        do {
            let detected = try await SceneDetector.scan(image, sources: sources)
            guard !Task.isCancelled, sources == draft.videoSources else { return }
            objects = detected
            if !sources.isEmpty {
                for region in [CareRegions.Area.bed, .toilet] where draft[region] == nil {
                    let candidates = detected.filter { $0.region == region }
                    if candidates.count == 1, let candidate = candidates.first {
                        var proposed = draft
                        proposed[region] = candidate.rect
                        if proposed.canSave { draft = proposed }
                    }
                }
            }
        } catch {
            guard !Task.isCancelled, sources == draft.videoSources else { return }
            scanError = error.localizedDescription
        }
        isScanning = false
    }

    private func selectionImage(_ image: CGImage) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                ForEach(objects) { object in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(object.label)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(.black)
                            .padding(.horizontal, 3)
                            .background(object.color)
                    }
                    .frame(width: max(1, object.rect.width * size.width),
                           height: max(1, object.rect.height * size.height), alignment: .topLeading)
                    .overlay(Rectangle().strokeBorder(object.color, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                    .offset(x: object.rect.minX * size.width, y: object.rect.minY * size.height)
                    .allowsHitTesting(false)
                }
                ForEach(CareRegions.Area.allCases) { item in
                    if let rect = item == area ? (drag ?? draft[item]) : draft[item] {
                        Rectangle()
                            .strokeBorder(item.color, lineWidth: 2)
                            .frame(width: rect.width * size.width, height: rect.height * size.height)
                            .offset(x: rect.minX * size.width, y: rect.minY * size.height)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .onChanged { gesture in drag = region(for: gesture, size: size) }
                .onEnded { gesture in
                    let selection = region(for: gesture, size: size)
                    if selection.width >= 0.025, selection.height >= 0.025 { draft[area] = selection }
                    drag = nil
                })
        }
        .aspectRatio(CGFloat(image.width) / CGFloat(image.height), contentMode: .fit)
    }

    private func region(for gesture: DragGesture.Value, size: CGSize) -> CGRect {
        func normalized(_ point: CGPoint) -> CGPoint {
            CGPoint(x: min(1, max(0, point.x / size.width)), y: min(1, max(0, point.y / size.height)))
        }
        let a = normalized(gesture.startLocation)
        let b = normalized(gesture.location)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

enum CareActivity: String {
    case lyingInBed = "在床上躺卧"
    case restingWithCover = "疑似在床上休息"
    case faceInBed = "床区看到头脸，姿态不清"
    case possibleSleepFromFace = "疑似入睡（遮挡下估计）"
    case possibleSleep = "疑似入睡"
    case inBed = "在床区，身体直起或坐卧"
    case atToilet = "在马桶区域"
    case moving = "在画面中移动"
    case upright = "身体直立或坐直"
    case lowOutsideBed = "在床区外呈低位姿态"
    case horizontal = "检测到横向姿态"
    case unclearPosture = "看到人，暂时无法判断姿态"
    case personVisible = "检测到人，姿态不清"
    case presenceUnavailable = "人员检测暂不可用"
    case unclear = "暂时未检测到人"

    var detail: String? {
        switch self {
        case .lyingInBed: "目前看到躺卧，是否睡着暂无法确认。"
        case .possibleSleep: "床区躺卧且约 15 分钟无明显动作，按画面估计。"
        case .restingWithCover: "床区看到侧向头脸，身体被遮挡。"
        case .possibleSleepFromFace: "床区侧向头脸约 15 分钟无明显移动，按画面估计。"
        case .atToilet: "根据位置识别，无法确认正在如厕。"
        case .personVisible: "画面中检测到人，站立、坐卧等状态还无法判断。"
        case .presenceUnavailable: "人体姿态无法判断，物体模型也未返回可用结果。"
        case .unclear: "俯拍、遮挡和低光可能导致漏检。"
        default: nil
        }
    }
}

struct CareActivityObservation {
    let activity: CareActivity
    let date: Date
}

private struct CareActivityTracker {
    private var previous: (point: CGPoint, date: Date)?
    private var pending: (activity: CareActivity, count: Int)?
    private var displayed: CareActivity?

    mutating func observe(_ measured: CareActivity, pose: BodyPose?, at date: Date) -> CareActivityObservation? {
        if let previous, date.timeIntervalSince(previous.date) > 3.5 { self = CareActivityTracker() }
        var activity = measured
        if let pose {
            if activity == .upright || activity == .unclearPosture,
               let previous,
               hypot(pose.roomPosition.x - previous.point.x, pose.roomPosition.y - previous.point.y) >= 0.025 {
                activity = .moving
            }
            previous = (pose.roomPosition, date)
        } else {
            previous = nil
        }
        let count = pending?.activity == activity ? (pending?.count ?? 0) + 1 : 1
        pending = (activity, min(count, 3))
        if count >= 2 {
            displayed = activity
            return CareActivityObservation(activity: activity, date: date)
        }
        // While a different state is uncertain, do not refresh the old state's timestamp.
        if displayed == activity {
            return CareActivityObservation(activity: activity, date: date)
        }
        return nil
    }
}

struct CareActivityRow: View {
    let observation: CareActivityObservation?
    let monitoring: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            if let observation {
                let recent = monitoring && max(context.date, .now).timeIntervalSince(observation.date) < 12
                VStack(alignment: .leading, spacing: 4) {
                    Text(observation.activity.rawValue)
                        .font(.headline)
                    LabeledContent(recent ? "最近识别" : "最后识别（当前无新结果）",
                                   value: observation.date.formatted(date: .omitted, time: .standard))
                    if let detail = observation.activity.detail {
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(monitoring ? "等待小鹰看看画面中的活动识别结果" : "开始采集后，切回小鹰看看查看监控。")
            }
        }
    }
}
