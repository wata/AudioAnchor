//
//  AppDelegate.swift
//  AudioAnchor
//
//  Created by Wataru Nagasawa on 2021/07/30.
//

import Cocoa
import Sparkle
import IOBluetooth

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    private var deviceListObservation: AudioPropertyObservation?
    private var defaultOutputObservation: AudioPropertyObservation?
    private var deviceObservations = [AudioPropertyObservation]()
    // 通知のたびに接続要求を重ねないよう、接続を試している機器を持っておく
    private var connectingDevice: IOBluetoothDevice?
    /**
     AirPods の自動切り替えで iPhone に音声を取られている間も Bluetooth 接続は残り、Core Audio のデバイス一覧は変化しない。
     固定先が使えない状態の表示を更新するため、Bluetooth の接続・切断を監視する
     */
    private var bluetoothConnectNotification: IOBluetoothUserNotification?
    private var bluetoothDisconnectNotifications = [String: IOBluetoothUserNotification]()
    private var currentDevices = [AudioDirection: [AudioDevice]]()
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private lazy var icon: NSImage = {
        let image = NSImage(named: "Icon")!
        image.size = StatusIcon.size
        return image
    }()
    private lazy var badgedIcon = icon.badged()
    // 灰色の説明文の中でも目に入るよう、警告だけは色付きで描く
    private lazy var warningImage = NSImage.menuIcon("exclamationmark.triangle.fill", isMulticolor: true)
    private weak var warningItem: NSMenuItem?

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // LaunchAtLogin パッケージ 4 以前のヘルパー (SMLoginItemSetEnabled) で登録済みの設定を SMAppService に引き継ぐ。呼ばないと更新後に無効扱いになる
        Settings.migrateLaunchAtLoginIfNeeded()
        start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        unmute()
    }

    private func start() {
        stop()

        // Disable 中はデバイス一覧の変化を監視していないため、始めるたびに取り直す
        loadDevices()

        guard !Settings.isDisabled else {
            // Disable 中に AirPods が戻ってきても気づけないため、ミュートしたままにしない
            unmute()
            setupMenu()
            return
        }

        update()
        setupDeviceNotifications()
        deviceListObservation = AudioDevice.observeDeviceList { [weak self] in
            guard let self else { return }
            loadDevices()
            update()
            setupDeviceNotifications()
        }
        // AirPods が一覧から消えたあとに macOS が既定の出力を切り替えるため、切り替わった先もミュートする
        defaultOutputObservation = AudioDevice.observeDefaultDevice(.output) { [weak self] in
            guard let self else { return }
            updateMute()
            setupMenu()
        }
        bluetoothConnectNotification = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(bluetoothDeviceConnected(_:device:)))
    }

    private func loadDevices() {
        for direction in AudioDirection.allCases {
            currentDevices[direction] = AudioDevice.all(direction)
        }
    }

    private func stop() {
        deviceListObservation = nil
        defaultOutputObservation = nil
        deviceObservations = []
        // IOBluetoothUserNotification は解放しても解除されないため、明示的に解除する
        bluetoothConnectNotification?.unregister()
        bluetoothConnectNotification = nil
        bluetoothDisconnectNotifications.values.forEach { $0.unregister() }
        bluetoothDisconnectNotifications = [:]
    }

    /**
     Bluetooth では Mac につながっているのに Core Audio の出力先に現れないときは、iPhone などに AirPods を奪われている。
     奪われて困るのは再生なので、出力の固定先だけを見る
     */
    private var isAnchoredDeviceTaken: Bool {
        let outputDevices = currentDevices[.output] ?? []
        guard
            !Settings.isDisabled,
            let anchoredDeviceName = Settings.anchoredDeviceName(for: .output),
            !outputDevices.contains(where: { $0.name == anchoredDeviceName })
        else {
            return false
        }
        // 同じ名前のペアリング済み機器が複数あることがあるため、どれか1つでも接続していれば対象とみなす
        return IOBluetoothDevice.paired(named: anchoredDeviceName).contains { $0.isConnected() }
    }

    /**
     奪われている間に Mac で音を出しても、macOS が AirPods を取り戻すのはメディアの再生だけで、それも数秒かかる。
     他の出力先を使っているアプリがあると取り戻しを飛ばし (ログの "PredictiveRoute: Skip, Mac is not idle")、
     公開 API では経路を取り戻せない。ミュートで音が出ない理由が分かるよう、Mac が音を出そうとしている間はユーザーに知らせる
     */
    private var isAnchoredDeviceUnavailable: Bool {
        isAnchoredDeviceTaken && (currentDevices[.output] ?? []).contains { $0.isRunningSomewhere }
    }

    private func update() {
        setupDevice()
        // ミュートを先に解くと、固定先に戻るまでの間にスピーカーから鳴るため、先に戻す
        updateMute()
        setupMenu()
    }

    /**
     AirPods を奪われている間に Mac で音を出すと、効果音はずっと、メディアも取り戻すまでの数秒は Mac のスピーカーから鳴る (2026-12-22 に確認)。
     AirPods を着けたまま周りに音が漏れないよう、その間は既定の出力をミュートする。
     もともとミュートされていたデバイスは記録せず、戻すときにも触らない
     */
    private func updateMute() {
        guard isAnchoredDeviceTaken else {
            unmute()
            return
        }
        let device = AudioDevice.defaultDevice(.output)
        guard
            !Settings.mutedDeviceNames.contains(device.name),
            !device.isMuted,
            device.setMuted(true)
        else {
            return
        }
        Settings.mutedDeviceNames.append(device.name)
    }

    /// 外したディスプレイなど一覧に無いデバイスは戻せないため、次に現れたときに戻せるよう名前を残す
    private func unmute() {
        let outputDevices = currentDevices[.output] ?? []
        Settings.mutedDeviceNames = Settings.mutedDeviceNames.filter { name in
            guard let device = outputDevices.first(where: { $0.name == name }) else {
                return true
            }
            device.setMuted(false)
            return false
        }
    }

    private func setupMenu() {
        let menu = NSMenu()
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ""
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        menu.addItem(makeMenuItem(title: "Disable", selector: #selector(AppDelegate.toggleDisable(_:)), symbolName: "pause.circle", isOn: Settings.isDisabled))
        menu.addItem(.separator())
        let isUnavailable = isAnchoredDeviceUnavailable
        for direction in AudioDirection.allCases {
            menu.addItem(makeSectionHeader(title: direction.title))
            let anchoredDeviceName = Settings.anchoredDeviceName(for: direction)
            for device in currentDevices[direction] ?? [] {
                let item = makeMenuItem(
                    title: device.name,
                    selector: #selector(AppDelegate.anchor(_:)),
                    symbolName: device.symbolName(direction),
                    isOn: device.name == anchoredDeviceName
                )
                // 入出力の両方を持つデバイスは両方の一覧に同じ名前で並ぶため、どちらの行かを持たせる
                item.representedObject = direction
                menu.addItem(item)
            }
            if
                direction == .output,
                isUnavailable,
                let anchoredDeviceName
            {
                // 出力先の行と同じ見た目にすると使えるように見えてしまうため、固定先は行にせず説明の中で名前を出す
                let item = makeMenuItem(title: "", selector: nil)
                item.image = warningImage
                showImage(of: item)
                updateWarning(item, anchoredDeviceName: anchoredDeviceName)
                menu.addItem(item)
                warningItem = item
                // macOS が自分で取り返さない状態でも、コントロールセンターで選び直せば取り返せる (2026-12-22 に確認)
                var hints = ["Reselect in Control Center > Sound"]
                let mutedDeviceNames = Settings.mutedDeviceNames
                if !mutedDeviceNames.isEmpty {
                    hints.insert("\(mutedDeviceNames.joined(separator: ", ")) muted", at: 0)
                }
                // 1行にまとめるとメニューの幅で途中から折り返されて読みにくいため、文ごとに行を分ける
                if #available(macOS 14.4, *) {
                    item.subtitle = hints.joined(separator: "\n")
                } else {
                    for hint in hints {
                        menu.addItem(makeMenuItem(title: hint, selector: nil))
                    }
                }
            }
            menu.addItem(.separator())
        }
        menu.addItem(makeMenuItem(
            title: "Check for Updates…",
            selector: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            target: updaterController,
            symbolName: "arrow.triangle.2.circlepath"
        ))
        menu.addItem(makeMenuItem(title: "Launch at Login", selector: #selector(AppDelegate.toggleLaunchAtLogin(_:)), symbolName: "power", isOn: Settings.isLaunchAtLoginEnabled))
        menu.addItem(makeMenuItem(title: "About \(name) \(version)", selector: #selector(AppDelegate.openGitHub(_:)), symbolName: "info.circle"))
        menu.addItem(.separator())
        menu.addItem(makeMenuItem(title: "Quit \(name)", selector: #selector(AppDelegate.quit(_:)), keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
        // メニューを開かなくても気づけるよう、固定先が使えない間はアイコンにバッジを付ける
        statusItem.button?.image = isUnavailable ? badgedIcon : icon
    }

    /**
     音を出していないアプリでも出力を開いていれば macOS は AirPods を取り戻さないため、そのアプリを名指しして閉じる手がかりにする。
     ヘルパープロセスなどで同じ名前が並ばないよう、重複は除く。
     通知音を鳴らす systemsoundserverd など root のプロセスは名前を取れず、鳴らすのも一瞬なので除く
     */
    private func updateWarning(_ item: NSMenuItem, anchoredDeviceName: String) {
        var seenNames = Set<String>()
        let names = AudioProcess.runningOutput.map(\.name).filter { !$0.isEmpty && seenNames.insert($0).inserted }
        if names.isEmpty {
            item.title = "\(anchoredDeviceName) is unavailable"
        } else {
            item.title = "\(names.joined(separator: ", ")) is blocking \(anchoredDeviceName)"
        }
    }

    /// macOS 14 からの見出しは項目より小さい灰色の文字で描かれ、選べる行と見分けやすい
    private func makeSectionHeader(title: String) -> NSMenuItem {
        if #available(macOS 14, *) {
            return .sectionHeader(title: title)
        } else {
            return makeMenuItem(title: title, selector: nil)
        }
    }

    /// macOS 27 からはメニュー項目の画像が既定で隠れるため、出すものは明示する
    private func showImage(of item: NSMenuItem) {
        if #available(macOS 27, *) {
            item.preferredImageVisibility = .visible
        }
    }

    private func makeMenuItem(
        title: String,
        selector: Selector?,
        target: AnyObject? = nil,
        symbolName: String? = nil,
        isOn: Bool? = nil,
        keyEquivalent: String = ""
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: keyEquivalent)
        item.target = target
        if let symbolName {
            item.image = NSImage.menuIcon(symbolName)
            showImage(of: item)
        }
        if let isOn {
            item.state = isOn ? .on : .off
        }
        return item
    }

    private func setupDevice(_ directions: [AudioDirection] = AudioDirection.allCases) {
        for direction in directions {
            guard let anchoredDeviceName = Settings.anchoredDeviceName(for: direction) else { continue }
            if let anchoredDevice = currentDevices[direction]?.first(where: { $0.name == anchoredDeviceName }) {
                anchoredDevice.setAsDefault(direction)
            } else {
                connectBluetoothDevice(named: anchoredDeviceName)
            }
        }
    }

    /**
     ケースから出した AirPods が iPhone 側につながっていると、Mac のデバイス一覧に現れず固定できない。
     ペアリング済みなら Mac から接続を要求し、一覧に現れた時点でデバイス一覧の変化を受けて固定する
     */
    private func connectBluetoothDevice(named name: String) {
        guard
            connectingDevice == nil,
            let device = IOBluetoothDevice.paired(named: name).first,
            !device.isConnected()
        else {
            return
        }
        // target を渡すと非同期になり、メインスレッドを止めない。結果は connectionComplete(_:status:) に届く
        guard device.openConnection(self) == kIOReturnSuccess else { return }
        connectingDevice = device
    }

    @objc private func connectionComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        connectingDevice = nil
    }

    /**
     切断通知は機器ごとにしか登録できないため、接続を受けたときに登録する。
     同じ機器の接続通知が続けて届くことがあるため、重ならないよう前の登録を外してから登録し直す。
     登録時点で接続済みの機器の通知はメインスレッドに届くが、その後の接続は IOBluetooth 内部のキューから届き、
     そのままメニューを更新するとクラッシュするため、メインスレッドに移してから処理する
     */
    @objc private func bluetoothDeviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let address = device.addressString {
                bluetoothDisconnectNotifications[address]?.unregister()
                bluetoothDisconnectNotifications[address] = device.register(forDisconnectNotification: self, selector: #selector(bluetoothDeviceDisconnected(_:device:)))
            }
            update()
        }
    }

    // 接続通知と同じく、IOBluetooth 内部のキューから届くことがあるため、メインスレッドに移す
    @objc private func bluetoothDeviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            notification.unregister()
            if let address = device.addressString {
                bluetoothDisconnectNotifications[address] = nil
            }
            update()
        }
    }

    private func setupDeviceNotifications() {
        let anchoredDeviceName = Settings.anchoredDeviceName(for: .output)
        deviceObservations = (currentDevices[.output] ?? [])
            .filter { $0.name != anchoredDeviceName }
            .map {
                $0.observeIsRunningSomewhere { [weak self] in
                    guard let self else { return }
                    // 再生の開始・停止で警告の表示も変わるため、メニューとアイコンも作り直す
                    update()
                }
            }
    }

    @objc private func toggleDisable(_ sender: NSMenuItem) {
        Settings.isDisabled.toggle()
        // Disable 中の start() は監視を止めてメニューを作り直すだけなので、チェック表示とアイコンのバッジも揃う
        start()
    }

    @objc private func anchor(_ sender: NSMenuItem) {
        guard let direction = sender.representedObject as? AudioDirection else { return }
        let isAnchored = Settings.anchoredDeviceName(for: direction) == sender.title
        Settings.setAnchoredDeviceName(isAnchored ? nil : sender.title, for: direction)
        // メニューのチェック表示と、固定先以外を監視する deviceObservations を新しい固定先で作り直す
        start()
        guard Settings.isDisabled else { return }
        /**
         Disable 中の start() はデバイスを切り替えないが、メニューで選んだデバイスにはその場で切り替える。
         選んでいない向きまで固定先に戻さないよう、選んだ向きだけにする
         */
        setupDevice([direction])
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        Settings.isLaunchAtLoginEnabled.toggle()
        sender.state = Settings.isLaunchAtLoginEnabled ? .on : .off
    }

    @objc private func openGitHub(_ sender: NSMenuItem) {
        NSWorkspace.shared.open(URL(string: "https://github.com/wata/AudioAnchor")!)
    }

    @objc private func quit(_ sender: NSMenuItem) {
        NSApplication.shared.terminate(self)
    }
}

extension AppDelegate: NSMenuDelegate {
    /// 出力デバイスを使うアプリが入れ替わっても使用中のままなら setupMenu() は呼ばれないため、開くたびに警告のアプリ名を取り直す
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard
            let warningItem,
            let anchoredDeviceName = Settings.anchoredDeviceName(for: .output)
        else {
            return
        }
        updateWarning(warningItem, anchoredDeviceName: anchoredDeviceName)
    }
}

private extension AudioDevice {
    /**
     コントロールセンターのサウンドと同じく、行の頭で機器の種類が分かるようにする。
     AirPods は型ごとに記号があるが Core Audio からは見分けられないため、名前で判断する。名前を変えていれば headphones になる
     */
    func symbolName(_ direction: AudioDirection) -> String {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            // "AirPods Pro" は "AirPods" にも当てはまるため、順番を保つ KeyValuePairs で長い名前から照らす
            let airPodsSymbolNames: KeyValuePairs = [
                "AirPods Max": "airpodsmax",
                "AirPods Pro": "airpodspro",
                "AirPods": "airpods",
            ]
            return airPodsSymbolNames.first { name.contains($0.key) }?.value ?? "headphones"

        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "display"

        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"

        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "iphone"

        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate:
            return "waveform"

        default:
            return direction == .output ? "speaker.wave.2" : "mic"
        }
    }
}

private enum StatusIcon {
    static let size = NSSize(width: 17, height: 17)
    static let badgePointSize: CGFloat = 8
    static let badgeCutoutWidth: CGFloat = 1.5
}

private enum MenuIcon {
    static let size = NSSize(width: 20, height: 20)
    static let pointSize: CGFloat = 15
}

private extension NSImage {
    /**
     macOS 27 は記号の画像をメニューの決まった大きさに縮めて描き、pointSize を指定しても変わらない。
     項目の文字と釣り合う大きさで見せるため、記号を決まった大きさの画像に描き直す。
     色付きの警告以外は、明暗やハイライトに合わせて色が変わるよう template にする
     */
    static func menuIcon(_ symbolName: String, isMulticolor: Bool = false) -> NSImage? {
        var configuration = SymbolConfiguration(pointSize: MenuIcon.pointSize, weight: .regular)
        if isMulticolor {
            configuration = configuration.applying(.preferringMulticolor())
        }
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else {
            return nil
        }
        let image = NSImage(size: MenuIcon.size, flipped: false) { rect in
            symbol.draw(in: NSRect(
                x: rect.midX - symbol.size.width / 2,
                y: rect.midY - symbol.size.height / 2,
                width: symbol.size.width,
                height: symbol.size.height
            ))
            return true
        }
        image.isTemplate = !isMulticolor
        return image
    }

    /**
     メニューバーの明暗に合わせて色が変わるよう、バッジ付きでも template のまま保つ。
     バッジの周りを切り抜くのは、錨の線と重なってもバッジの形が読めるようにするため
     */
    func badged() -> NSImage {
        let badge = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: StatusIcon.badgePointSize, weight: .bold))!
        let image = NSImage(size: size, flipped: false) { [self] rect in
            draw(in: rect)
            let badgeRect = NSRect(
                x: rect.maxX - badge.size.width,
                y: rect.minY,
                width: badge.size.width,
                height: badge.size.height
            )
            let cutoutRect = badgeRect.insetBy(dx: -StatusIcon.badgeCutoutWidth, dy: -StatusIcon.badgeCutoutWidth)
            badge.draw(in: cutoutRect, from: .zero, operation: .destinationOut, fraction: 1)
            badge.draw(in: badgeRect)
            return true
        }
        image.isTemplate = true
        return image
    }
}

private extension IOBluetoothDevice {
    /**
     name は工場出荷時の名前 ("AirPods Pro" など) を返し、Core Audio が使うユーザー設定の名前と一致しない。
     ユーザー設定の名前を返す getDisplayName は非公開 API のため、使えないときは name に戻す
     */
    var displayName: String? {
        let selector = NSSelectorFromString("getDisplayName")
        if responds(to: selector) {
            return perform(selector)?.takeUnretainedValue() as? String ?? name
        } else {
            return name
        }
    }

    static func paired(named name: String) -> [IOBluetoothDevice] {
        (pairedDevices() as? [IOBluetoothDevice] ?? []).filter { $0.displayName == name }
    }
}
