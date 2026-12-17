import Foundation

enum MeetingLifecycleState: Equatable {
    case idle
    case cdpUnavailable
    case waitingOrLobby
    case inMeeting(participantCount: Int?)
    case ended(reason: String)

    var displayText: String {
        switch self {
        case .idle:
            return "未进入 Zoom 会议"
        case .cdpUnavailable:
            return "无法检测会议结束，请在下次入会前重开隔离 Chrome"
        case .waitingOrLobby:
            return "等候室 / 入会准备页"
        case .inMeeting(let count):
            if let count, count > 0 {
                return "会议进行中（\(count) 人）"
            }
            return "会议进行中"
        case .ended(let reason):
            return "会议已结束（\(reason)）"
        }
    }
}

/// Inspects the isolated Chrome instance strictly over local loopback CDP (127.0.0.1)
/// to determine true Zoom Web Client meeting state (in-meeting vs ended vs room-emptied),
/// avoiding false auto-stops during long silent breaks where everyone is muted.
final class ZoomMeetingMonitor {
    private let chromeManager: ChromeManager
    private let queue = DispatchQueue(label: "com.isozoom.cdp.monitor", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let session: URLSession

    private(set) var currentState: MeetingLifecycleState = .idle
    var onStateChanged: ((MeetingLifecycleState) -> Void)?
    var onMeetingEnded: ((String) -> Void)?

    // Tracking state across polls (accessed on `queue`)
    private var hasSeenActiveMeeting = false
    private var maxParticipantsSeen = 0
    private var aloneSince: Date?
    private var missingMeetingPolls = 0
    private var endedNotifiedForCurrentSession = false
    private var isPolling = false
    private var hookedTargetIDs: Set<String> = []
    private var attemptedDOMMicSwitchForSession = false
    private var fastBurstUntil: Date = .distantPast
    private var currentPollInterval: TimeInterval = 0
    private var isRunningMonitor = false

    /// If room previously had >= 2 participants and drops to only 1 (just us) for this long, treat as ended.
    private let aloneAutoEndSeconds: TimeInterval = 120

    init(chromeManager: ChromeManager) {
        self.chromeManager = chromeManager
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.8
        cfg.timeoutIntervalForResource = 2.5
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isRunningMonitor = true
            if self.chromeManager.isRunning {
                self.fastBurstUntil = Date().addingTimeInterval(15)
                self.rescheduleTimerLocked(interval: 1.5, immediate: true)
            } else {
                self.stopTimerLocked()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isRunningMonitor = false
            self.stopTimerLocked()
        }
    }

    /// Wakes CDP polling when isolated Chrome starts or navigates to a new Zoom URL.
    /// Uses fast 1.5s polling briefly so the BlackHole WebRTC hook attaches before Join Audio,
    /// then automatically throttles to low-power 5.0s polling (and 0 polling when Chrome is closed).
    func wakeForChromeActivity(fastBurstSeconds: TimeInterval = 18) {
        queue.async { [weak self] in
            guard let self, self.isRunningMonitor else { return }
            self.fastBurstUntil = max(self.fastBurstUntil, Date().addingTimeInterval(fastBurstSeconds))
            self.rescheduleTimerLocked(interval: 1.5, immediate: true)
        }
    }

    /// Allows smart meeting-end detection to fire cleanly for a newly started recording session.
    func clearEndedNotificationFlag() {
        queue.async { [weak self] in
            self?.endedNotifiedForCurrentSession = false
        }
    }

    private func stopTimerLocked() {
        timer?.cancel()
        timer = nil
        currentPollInterval = 0
    }

    private func rescheduleTimerLocked(interval: TimeInterval, immediate: Bool) {
        guard isRunningMonitor else { return }
        if timer != nil && abs(currentPollInterval - interval) < 0.01 && !immediate {
            return
        }
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        let leeway: DispatchTimeInterval = interval >= 4.0 ? .milliseconds(1000) : .milliseconds(250)
        let startDelay: DispatchTime = immediate ? .now() + 0.5 : .now() + interval
        t.schedule(deadline: startDelay, repeating: interval, leeway: leeway)
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        timer = t
        currentPollInterval = interval
    }

    func resetSession() {
        queue.async { [weak self] in
            guard let self else { return }
            self.hasSeenActiveMeeting = false
            self.maxParticipantsSeen = 0
            self.aloneSince = nil
            self.missingMeetingPolls = 0
            self.endedNotifiedForCurrentSession = false
            self.hookedTargetIDs.removeAll()
            self.attemptedDOMMicSwitchForSession = false
            self.publishState(.idle)
        }
    }

    /// Fallback for an already-joined Zoom meeting that somehow opened a real mic before the WebRTC hook ran:
    /// opens Zoom's audio menu once per session and selects "BlackHole 2ch" under Select a Microphone.
    func trySwitchActiveZoomMicToBlackHoleIfNeeded() {
        queue.async { [weak self] in
            guard let self, !self.attemptedDOMMicSwitchForSession else { return }
            guard AudioDeviceDiscovery.isBlackHoleAvailable,
                  self.chromeManager.effectiveMicModeForLaunch == .blackHoleSpeakable,
                  let port = self.chromeManager.activeDebugPort() else { return }
            self.attemptedDOMMicSwitchForSession = true
            self.fetchTargetList(port: port) { targets in
                guard let targets else { return }
                let zoomTargets = targets.filter { target in
                    (target.type == "page" || target.type == "iframe") &&
                    Self.isZoomURL(target.url) &&
                    target.webSocketDebuggerUrl != nil
                }
                for target in zoomTargets {
                    guard let wsStr = target.webSocketDebuggerUrl, let wsURL = URL(string: wsStr) else { continue }
                    self.evaluateBool(wsURL: wsURL, expression: Self.domSelectBlackHoleMicJS) { _ in }
                }
            }
        }
    }

    /// Best-effort sync of Zoom Web Client's mute/unmute button via local loopback CDP.
    /// Idempotent: only clicks if Zoom's current button state differs from `muted`.
    func setZoomMuted(_ muted: Bool, completion: ((Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, let port = self.chromeManager.activeDebugPort() else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.fetchTargetList(port: port) { targets in
                guard let targets else {
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
                let zoomTargets = targets.filter { target in
                    (target.type == "page" || target.type == "iframe") &&
                    Self.isZoomURL(target.url) &&
                    target.webSocketDebuggerUrl != nil
                }
                guard !zoomTargets.isEmpty else {
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
                let js = Self.makeToggleMuteJS(wantMuted: muted)
                let group = DispatchGroup()
                var anyHandled = false
                let lock = NSLock()
                for target in zoomTargets {
                    guard let wsStr = target.webSocketDebuggerUrl, let wsURL = URL(string: wsStr) else { continue }
                    group.enter()
                    self.evaluateBool(wsURL: wsURL, expression: js) { ok in
                        if ok {
                            lock.lock()
                            anyHandled = true
                            lock.unlock()
                        }
                        group.leave()
                    }
                }
                group.notify(queue: .main) {
                    completion?(anyHandled)
                }
            }
        }
    }

    // MARK: - Polling

    private func pollOnce() {
        guard !isPolling else { return }

        guard chromeManager.isRunning else {
            hookedTargetIDs.removeAll()
            attemptedDOMMicSwitchForSession = false
            // Zero wakeups while isolated Chrome is closed!
            stopTimerLocked()
            if hasSeenActiveMeeting && !endedNotifiedForCurrentSession {
                triggerEnded(reason: "隔离 Chrome 已关闭")
            } else {
                hasSeenActiveMeeting = false
                maxParticipantsSeen = 0
                aloneSince = nil
                missingMeetingPolls = 0
                endedNotifiedForCurrentSession = false
                publishState(.idle)
            }
            return
        }

        // Adapt polling interval: 1.5s during initial fast burst, then low-power 5.0s steady state
        let desiredInterval: TimeInterval = (Date() < fastBurstUntil) ? 1.5 : 5.0
        rescheduleTimerLocked(interval: desiredInterval, immediate: false)

        guard let port = chromeManager.activeDebugPort() else {
            publishState(.cdpUnavailable)
            return
        }

        isPolling = true
        fetchTargetList(port: port) { [weak self] targets in
            guard let self else { return }
            guard let targets else {
                self.queue.async {
                    self.isPolling = false
                    self.publishState(.cdpUnavailable)
                }
                return
            }

            let zoomTargets = targets.filter { target in
                let typeOk = target.type == "page" || target.type == "iframe"
                return typeOk && Self.isZoomURL(target.url) && target.webSocketDebuggerUrl != nil
            }

            if zoomTargets.isEmpty {
                self.queue.async {
                    self.handleNoZoomMeetingPresent(reasonIfEnded: "会议标签页已关闭")
                    self.isPolling = false
                }
                return
            }

            // Auto-lock WebRTC microphone to BlackHole 2ch on every new Zoom page/iframe target
            // BEFORE the user clicks Join Audio (and also register for future reloads/navigations).
            let shouldHookBlackHole = AudioDeviceDiscovery.isBlackHoleAvailable &&
                                      self.chromeManager.effectiveMicModeForLaunch == .blackHoleSpeakable

            // Probe all Zoom page & iframe targets in parallel
            let group = DispatchGroup()
            var probes: [ZoomDOMProbe] = []
            let probeLock = NSLock()

            for target in zoomTargets {
                guard let wsStr = target.webSocketDebuggerUrl, let wsURL = URL(string: wsStr) else { continue }
                if shouldHookBlackHole, let tid = target.id {
                    self.queue.async {
                        if !self.hookedTargetIDs.contains(tid) {
                            self.hookedTargetIDs.insert(tid)
                            self.installBlackHoleMicHook(wsURL: wsURL)
                        }
                    }
                }
                group.enter()
                self.evaluateProbe(wsURL: wsURL) { probe in
                    if let probe {
                        probeLock.lock()
                        probes.append(probe)
                        probeLock.unlock()
                    }
                    group.leave()
                }
            }

            group.notify(queue: self.queue) {
                self.processProbes(probes, targetURLs: zoomTargets.map(\.url))
                self.isPolling = false
            }
        }
    }

    private func processProbes(_ rawProbes: [ZoomDOMProbe], targetURLs: [String]) {
        // Sort deterministically by URL so parallel page + iframe probes never oscillate state
        let probes = rawProbes.sorted { $0.url < $1.url }

        // 1. Explicit "meeting ended / removed" modal text in ANY Zoom page or iframe
        if let ended = probes.first(where: { !$0.endedHit.isEmpty }) {
            let reason = ended.endedHit.contains("removed") || ended.endedHit.contains("移出")
                ? "已被移出会议"
                : "主持人已结束会议"
            triggerEnded(reason: reason)
            return
        }

        // 2. Active in-meeting controls found -> DEFINITELY still in meeting (even during 20-min silent break!)
        if let active = probes.first(where: { $0.hasLeaveBtn || $0.hasMeetingToolbar }) {
            hasSeenActiveMeeting = true
            endedNotifiedForCurrentSession = false
            missingMeetingPolls = 0

            let participants = probes.compactMap { $0.participantCount > 0 ? $0.participantCount : nil }.max()
            if let p = participants {
                if p > maxParticipantsSeen {
                    maxParticipantsSeen = p
                }
                // Check if room dropped from >=2 people down to ONLY us (1 person)
                if maxParticipantsSeen >= 2 && p == 1 {
                    if aloneSince == nil {
                        aloneSince = Date()
                    }
                    if let since = aloneSince, Date().timeIntervalSince(since) >= aloneAutoEndSeconds {
                        triggerEnded(reason: "其他参会者已全部离开")
                        return
                    }
                } else {
                    aloneSince = nil
                }
            } else {
                aloneSince = nil
            }

            let countToDisplay = participants ?? (active.participantCount > 0 ? active.participantCount : nil)
            publishState(.inMeeting(participantCount: countToDisplay))
            return
        }

        // 3. Breakout room switch or brief network reconnect -> hold steady, NEVER false-stop
        if probes.contains(where: { $0.transitioning }) {
            missingMeetingPolls = 0
            return
        }

        // 4. Waiting room
        if probes.contains(where: { $0.waitingRoom }) {
            missingMeetingPolls = 0
            publishState(.waitingOrLobby)
            return
        }

        // 5. Post-meeting redirect URL after previously being in a meeting
        let onPostMeetingURL = targetURLs.contains { Self.isPostMeetingURL($0) }
        if hasSeenActiveMeeting && onPostMeetingURL {
            missingMeetingPolls += 1
            let needed = currentPollInterval >= 4.0 ? 2 : 4
            if missingMeetingPolls >= needed {
                triggerEnded(reason: "已离开会议页面")
            }
            return
        }

        // 6. Still on a /wc/<id>/join URL without toolbar yet (pre-join preview or brief reload)
        let onMeetingURL = targetURLs.contains { Self.isMeetingJoinURL($0) }
        if hasSeenActiveMeeting {
            missingMeetingPolls += 1
            // Wait ~15s before concluding exit when still on a Zoom URL, to survive reconnects/reloads
            let needed = currentPollInterval >= 4.0 ? (onMeetingURL ? 3 : 2) : (onMeetingURL ? 10 : 4)
            if missingMeetingPolls >= needed {
                triggerEnded(reason: "已退出会议")
            }
        } else {
            publishState(onMeetingURL ? .waitingOrLobby : .idle)
        }
    }

    private func handleNoZoomMeetingPresent(reasonIfEnded: String) {
        if hasSeenActiveMeeting {
            missingMeetingPolls += 1
            let needed = currentPollInterval >= 4.0 ? 2 : 4
            if missingMeetingPolls >= needed {
                triggerEnded(reason: reasonIfEnded)
            }
        } else {
            publishState(.idle)
        }
    }

    private func triggerEnded(reason: String) {
        let shouldFire = !endedNotifiedForCurrentSession
        hasSeenActiveMeeting = false
        maxParticipantsSeen = 0
        aloneSince = nil
        missingMeetingPolls = 0
        endedNotifiedForCurrentSession = true

        publishState(.ended(reason: reason))
        if shouldFire {
            DispatchQueue.main.async { [weak self] in
                self?.onMeetingEnded?(reason)
            }
        }
    }

    private func publishState(_ newState: MeetingLifecycleState) {
        guard currentState != newState else { return }
        currentState = newState
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(newState)
        }
    }

    // MARK: - CDP HTTP & WebSocket

    private struct CDPTarget: Decodable {
        let id: String?
        let type: String
        let title: String?
        let url: String
        let webSocketDebuggerUrl: String?
    }

    private struct ZoomDOMProbe: Decodable {
        let url: String
        let endedHit: String
        let transitioning: Bool
        let waitingRoom: Bool
        let hasLeaveBtn: Bool
        let hasMeetingToolbar: Bool
        let participantCount: Int
    }

    private func fetchTargetList(port: Int, completion: @escaping ([CDPTarget]?) -> Void) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/list") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        session.dataTask(with: req) { data, _, _ in
            guard let data,
                  let targets = try? JSONDecoder().decode([CDPTarget].self, from: data) else {
                completion(nil)
                return
            }
            completion(targets)
        }.resume()
    }

    private func evaluateProbe(wsURL: URL, completion: @escaping (ZoomDOMProbe?) -> Void) {
        let task = session.webSocketTask(with: wsURL)
        task.resume()

        var finished = false
        let finishLock = NSLock()
        func finish(_ result: ZoomDOMProbe?) {
            finishLock.lock()
            if finished {
                finishLock.unlock()
                return
            }
            finished = true
            finishLock.unlock()
            task.cancel(with: .normalClosure, reason: nil)
            completion(result)
        }

        // Guard timeout so a frozen tab never blocks polling
        queue.asyncAfter(deadline: .now() + 1.8) {
            finish(nil)
        }

        let payload: [String: Any] = [
            "id": 1,
            "method": "Runtime.evaluate",
            "params": [
                "expression": Self.probeJS,
                "returnByValue": true
            ]
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            finish(nil)
            return
        }

        task.send(.string(jsonStr)) { err in
            if err != nil {
                finish(nil)
                return
            }
            task.receive { result in
                switch result {
                case .success(let message):
                    let rawData: Data?
                    switch message {
                    case .string(let s): rawData = s.data(using: .utf8)
                    case .data(let d): rawData = d
                    @unknown default: rawData = nil
                    }
                    guard let rawData,
                          let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                          let res = root["result"] as? [String: Any],
                          let inner = res["result"] as? [String: Any],
                          let value = inner["value"] as? [String: Any],
                          let valueData = try? JSONSerialization.data(withJSONObject: value),
                          let probe = try? JSONDecoder().decode(ZoomDOMProbe.self, from: valueData) else {
                        finish(nil)
                        return
                    }
                    finish(probe)
                case .failure:
                    finish(nil)
                }
            }
        }
    }

    private func installBlackHoleMicHook(wsURL: URL) {
        let task = session.webSocketTask(with: wsURL)
        task.resume()

        let cmds: [[String: Any]] = [
            ["id": 10, "method": "Page.enable", "params": [:]],
            [
                "id": 11,
                "method": "Page.addScriptToEvaluateOnNewDocument",
                "params": ["source": Self.blackHoleMicHookJS]
            ],
            [
                "id": 12,
                "method": "Runtime.evaluate",
                "params": [
                    "expression": Self.blackHoleMicHookJS,
                    "returnByValue": true
                ]
            ]
        ]

        let sendGroup = DispatchGroup()
        for cmd in cmds {
            guard let data = try? JSONSerialization.data(withJSONObject: cmd),
                  let str = String(data: data, encoding: .utf8) else { continue }
            sendGroup.enter()
            task.send(.string(str)) { _ in
                sendGroup.leave()
            }
        }
        sendGroup.notify(queue: queue) {
            // Keep socket open briefly so Chrome processes the CDP commands before close
            self.queue.asyncAfter(deadline: .now() + 0.35) {
                task.cancel(with: .normalClosure, reason: nil)
            }
        }
    }

    private func evaluateBool(wsURL: URL, expression: String, completion: @escaping (Bool) -> Void) {
        let task = session.webSocketTask(with: wsURL)
        task.resume()

        var finished = false
        let finishLock = NSLock()
        func finish(_ value: Bool) {
            finishLock.lock()
            if finished {
                finishLock.unlock()
                return
            }
            finished = true
            finishLock.unlock()
            task.cancel(with: .normalClosure, reason: nil)
            completion(value)
        }

        queue.asyncAfter(deadline: .now() + 1.5) {
            finish(false)
        }

        let payload: [String: Any] = [
            "id": 2,
            "method": "Runtime.evaluate",
            "params": [
                "expression": expression,
                "returnByValue": true
            ]
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            finish(false)
            return
        }

        task.send(.string(jsonStr)) { err in
            if err != nil {
                finish(false)
                return
            }
            task.receive { result in
                switch result {
                case .success(let message):
                    let rawData: Data?
                    switch message {
                    case .string(let s): rawData = s.data(using: .utf8)
                    case .data(let d): rawData = d
                    @unknown default: rawData = nil
                    }
                    guard let rawData,
                          let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                          let res = root["result"] as? [String: Any],
                          let inner = res["result"] as? [String: Any],
                          let ok = inner["value"] as? Bool else {
                        finish(false)
                        return
                    }
                    finish(ok)
                case .failure:
                    finish(false)
                }
            }
        }
    }

    private static func makeToggleMuteJS(wantMuted: Bool) -> String {
        let targetFlag = wantMuted ? "true" : "false"
        return """
        (() => {
          const wantMuted = \(targetFlag);
          const selectors = [
            'button.join-audio-container__btn',
            'button.send-audio-button',
            'button[aria-label*="unmute"]',
            'button[aria-label*="Unmute"]',
            'button[aria-label*="mute"]',
            'button[aria-label*="Mute"]',
            'button[aria-label*="取消静音"]',
            'button[aria-label*="解除静音"]',
            'button[aria-label*="静音"]'
          ];
          const buttons = Array.from(document.querySelectorAll(selectors.join(',')));
          for (const btn of buttons) {
            const label = ((btn.getAttribute('aria-label') || '') + ' ' + (btn.innerText || '')).toLowerCase();
            if (label.includes('more') || label.includes('setting') || label.includes('菜单') || label.includes('设置') || label.includes('audio options')) {
              continue;
            }
            const isCurrentlyMuted =
              label.includes('unmute') ||
              label.includes('取消静音') ||
              label.includes('解除静音');
            const isCurrentlyUnmuted =
              !isCurrentlyMuted && (label.includes('mute') || label.includes('静音'));
            if (!isCurrentlyMuted && !isCurrentlyUnmuted) continue;
            if (wantMuted && isCurrentlyUnmuted) {
              btn.click();
              return true;
            }
            if (!wantMuted && isCurrentlyMuted) {
              btn.click();
              return true;
            }
            return true;
          }
          return false;
        })()
        """
    }

    private static let blackHoleMicHookJS = #"""
    (() => {
      if (window.__isoZoomBlackHoleHooked) return true;
      const md = navigator.mediaDevices;
      if (!md || typeof md.getUserMedia !== 'function' || typeof md.enumerateDevices !== 'function') {
        return false;
      }
      window.__isoZoomBlackHoleHooked = true;
      const origEnum = md.enumerateDevices.bind(md);
      const origGUM = md.getUserMedia.bind(md);
      const isBH = (d) => /blackhole\s*2ch/i.test((d && d.label) || '');

      async function findBlackHoleInput() {
        try {
          const list = await origEnum();
          return list.find(d => d.kind === 'audioinput' && isBH(d)) || null;
        } catch (_) {
          return null;
        }
      }

      md.enumerateDevices = async function() {
        const list = await origEnum();
        const bhIn = list.find(d => d.kind === 'audioinput' && isBH(d));
        if (!bhIn) return list;
        return list.filter(d => {
          if (d.kind === 'audioinput') return d.deviceId === bhIn.deviceId;
          if (d.kind === 'audiooutput') return !isBH(d);
          return true;
        });
      };

      md.getUserMedia = async function(constraints) {
        if (!constraints || !constraints.audio) {
          return origGUM(constraints);
        }
        const bhIn = await findBlackHoleInput();
        if (bhIn) {
          const audioObj = (typeof constraints.audio === 'object' && constraints.audio !== null)
            ? Object.assign({}, constraints.audio)
            : {};
          audioObj.deviceId = { exact: bhIn.deviceId };
          return origGUM(Object.assign({}, constraints, { audio: audioObj }));
        }
        // First visit on a new domain before mic permission is granted (labels are hidden until first GUM):
        // obtain permission once, immediately release real mic tracks, and return BlackHole 2ch stream instead.
        const initialStream = await origGUM(constraints);
        const bhAfter = await findBlackHoleInput();
        if (!bhAfter) return initialStream;
        const alreadyBH = initialStream.getAudioTracks().some(t => /blackhole\s*2ch/i.test(t.label || ''));
        if (alreadyBH) return initialStream;
        const videoTracks = initialStream.getVideoTracks();
        initialStream.getAudioTracks().forEach(t => t.stop());
        const audioOnly = (typeof constraints.audio === 'object' && constraints.audio !== null)
          ? Object.assign({}, constraints.audio, { deviceId: { exact: bhAfter.deviceId } })
          : { deviceId: { exact: bhAfter.deviceId } };
        const bhStream = await origGUM({ audio: audioOnly, video: false });
        videoTracks.forEach(vt => bhStream.addTrack(vt));
        return bhStream;
      };
      return true;
    })()
    """#

    private static let domSelectBlackHoleMicJS = #"""
    (() => {
      const arrowSelectors = [
        'button[aria-label*="audio settings"]',
        'button[aria-label*="Audio settings"]',
        'button[aria-label*="More audio"]',
        'button[aria-label*="音频设置"]',
        'button[aria-label*="更多音频"]',
        '.join-audio-container__btn ~ button',
        '#audioOptionMenu'
      ];
      const arrow = document.querySelector(arrowSelectors.join(','));
      if (!arrow) return false;
      arrow.click();
      setTimeout(() => {
        const items = Array.from(document.querySelectorAll('a, li, button, [role="menuitem"], [role="menuitemradio"]'));
        // In Zoom's audio menu, "Select a Microphone" is always above "Select a Speaker",
        // so the FIRST "BlackHole 2ch" item corresponds to the Microphone section.
        const bhMicItem = items.find(el => {
          const txt = (el.innerText || el.textContent || '').trim();
          return /blackhole\s*2ch/i.test(txt) && txt.length < 64;
        });
        if (bhMicItem) {
          bhMicItem.click();
        } else {
          // Close menu if not found
          arrow.click();
        }
      }, 280);
      return true;
    })()
    """#

    private static func isZoomURL(_ urlStr: String) -> Bool {
        guard let host = URL(string: urlStr)?.host?.lowercased() else { return false }
        return host == "zoom.us" || host.hasSuffix(".zoom.us") ||
               host == "zoom.com" || host.hasSuffix(".zoom.com") ||
               host == "zoom.com.cn" || host.hasSuffix(".zoom.com.cn")
    }

    private static func isMeetingJoinURL(_ urlStr: String) -> Bool {
        let lower = urlStr.lowercased()
        return lower.contains("/wc/") && (lower.contains("/join") || lower.contains("/start"))
    }

    private static func isPostMeetingURL(_ urlStr: String) -> Bool {
        let lower = urlStr.lowercased()
        return lower.contains("/postattendee") ||
               lower.contains("/wc/leave") ||
               lower.contains("/wc/home") ||
               lower.contains("/feedback")
    }

    private static let probeJS = #"""
    (() => {
      const url = location.href || "";
      const endedPatterns = [
        "this meeting has been ended",
        "the host has ended this meeting",
        "meeting has been ended by host",
        "meeting has ended",
        "you have been removed",
        "removed by the host",
        "your connection has timed out",
        "会议已被主持人结束",
        "主持人已结束此会议",
        "此会议已结束",
        "会议已结束",
        "您已被主持人移出",
        "已被主持人移出",
        "已被移出会议"
      ];

      const transitioningPatterns = [
        "joining breakout room",
        "returning to main session",
        "reconnecting",
        "正在加入分组讨论",
        "正在返回主会议",
        "正在重新连接"
      ];

      const waitingPatterns = [
        "please wait, the meeting host will let you in",
        "waiting room",
        "请稍候，会议主持人很快就会让您进入",
        "等候室"
      ];

      function isVisible(el) {
        if (!el) return false;
        if (el.hidden || el.getAttribute('aria-hidden') === 'true') return false;
        const style = window.getComputedStyle ? window.getComputedStyle(el) : null;
        if (style && (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0')) {
          return false;
        }
        const rect = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
        return !rect || (rect.width > 0 && rect.height > 0);
      }

      // Extract ONLY visible text (never <script>/<style>/<template> i18n bundles) from targeted UI containers.
      function collectVisibleText(selector) {
        const nodes = document.querySelectorAll(selector);
        let out = "";
        for (const el of nodes) {
          if (!isVisible(el)) continue;
          const t = (typeof el.innerText === 'string' && el.innerText.length > 0)
            ? el.innerText
            : (el.textContent || "");
          if (t) out += " " + t;
        }
        return out.toLowerCase();
      }

      const hasLeaveBtn = Boolean(
        document.querySelector(
          'button.footer__leave-btn, button[aria-label*="Leave"], button[aria-label*="End"], button[aria-label*="离开"], button[aria-label*="结束"], [class*="leave-btn"], [class*="leave-meeting"]'
        )
      );
      const hasMeetingToolbar = Boolean(
        document.querySelector(
          '#wc-footer, .meeting-client-inner, [class*="footer-button"], button[aria-label*="Participants"], button[aria-label*="参会者"], button[aria-label*="Mute"], button[aria-label*="Unmute"], button[aria-label*="静音"], button[aria-label*="取消静音"]'
        )
      );

      // 1. Check visible modals/dialogs/alerts first (fast, zero full-page reflow, immune to <script> text)
      const modalText = collectVisibleText(
        '[role="dialog"], [role="alertdialog"], [role="alert"], .zm-modal, .zm-modal-body, .zm-modal-legacy, .modal-content, [class*="modal-body"], [class*="dialog"]'
      );
      let endedHit = endedPatterns.find(p => modalText.includes(p)) || "";

      // 2. Only if no active meeting toolbar is visible, also check visible headings / main page text
      let fallbackText = modalText;
      if (!hasLeaveBtn && !hasMeetingToolbar) {
        const pageVisible = collectVisibleText('h1, h2, h3, h4, p, [class*="wr-"], [class*="waiting"], [class*="ended"], [class*="leave"]');
        fallbackText += " " + pageVisible;
        if (!endedHit) {
          endedHit = endedPatterns.find(p => pageVisible.includes(p)) || "";
        }
      }

      const transitioning = transitioningPatterns.some(p => fallbackText.includes(p));
      const waitingRoom = !hasLeaveBtn && waitingPatterns.some(p => fallbackText.includes(p));

      let participantCount = -1;
      const badge = document.querySelector('.footer-button__number-counter, [class*="participants-count"], [class*="number-counter"]');
      if (badge && badge.textContent) {
        const m = badge.textContent.match(/\d+/);
        if (m) participantCount = parseInt(m[0], 10);
      }

      return {
        url,
        endedHit,
        transitioning,
        waitingRoom,
        hasLeaveBtn,
        hasMeetingToolbar,
        participantCount
      };
    })()
    """#
}
