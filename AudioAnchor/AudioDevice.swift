//
//  AudioDevice.swift
//  AudioAnchor
//

import AppKit
import CoreAudio
import os

enum AudioDirection: CaseIterable {
    case output
    case input

    var title: String {
        switch self {
        case .output: "Output"
        case .input: "Input"
        }
    }

    fileprivate var scope: AudioObjectPropertyScope {
        switch self {
        case .output: kAudioObjectPropertyScopeOutput
        case .input: kAudioObjectPropertyScopeInput
        }
    }

    /// 通知音などのシステム出力も同じデバイスに揃えるため、出力では両方を切り替える
    fileprivate var defaultDeviceSelectors: [AudioObjectPropertySelector] {
        switch self {
        case .output: [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice]
        case .input: [kAudioHardwarePropertyDefaultInputDevice]
        }
    }
}

struct AudioDevice {
    let id: AudioObjectID

    /// 入力専用のマイクを出力の一覧に出さないよう (逆も同じ)、その向きのチャンネルを持つものだけに絞る
    static func all(_ direction: AudioDirection) -> [AudioDevice] {
        AudioObjectID.system.objectIDs(for: kAudioHardwarePropertyDevices)
            .map(AudioDevice.init)
            .filter { $0.channelCount(direction) > 0 }
    }

    var name: String {
        var address = AudioObjectPropertyAddress(selector: kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr,
            let name
        else {
            return ""
        }
        return name.takeRetainedValue() as String
    }

    var isRunningSomewhere: Bool {
        id.flag(for: kAudioDevicePropertyDeviceIsRunningSomewhere)
    }

    var transportType: UInt32 {
        id.value(for: kAudioDevicePropertyTransportType)
    }

    var isMuted: Bool {
        id.flag(for: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
    }

    /// 既定のデバイスが無いときは kAudioObjectUnknown になり、名前もミュートも取れない
    static func defaultDevice(_ direction: AudioDirection) -> AudioDevice {
        AudioDevice(id: AudioObjectID.system.value(for: direction.defaultDeviceSelectors[0]))
    }

    private func channelCount(_ direction: AudioDirection) -> Int {
        var address = AudioObjectPropertyAddress(selector: kAudioDevicePropertyStreamConfiguration, scope: direction.scope)
        var size: UInt32 = 0
        guard
            AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
            size > 0
        else {
            return 0
        }
        let bufferList = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { bufferList.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, bufferList) == noErr else {
            return 0
        }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    func setAsDefault(_ direction: AudioDirection) {
        for selector in direction.defaultDeviceSelectors {
            var address = AudioObjectPropertyAddress(selector: selector)
            var id = id
            let status = AudioObjectSetPropertyData(.system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &id)
            if status != noErr {
                Logger.app.error("Failed to set default \(direction.title, privacy: .public) device: \(status, privacy: .public)")
            }
        }
    }

    /// 音量を変えずに音だけ止め、戻したときに元の音量で鳴るようにする。ミュートできないデバイス (HDMI など) では失敗する
    @discardableResult
    func setMuted(_ isMuted: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        var value = UInt32(isMuted ? 1 : 0)
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        if status != noErr {
            Logger.app.error("Failed to set mute of \(name, privacy: .public): \(status, privacy: .public)")
        }
        return status == noErr
    }

    static func observeDefaultDevice(_ direction: AudioDirection, _ handler: @escaping () -> Void) -> AudioPropertyObservation {
        AudioPropertyObservation(objectID: .system, selector: direction.defaultDeviceSelectors[0], handler: handler)
    }

    static func observeDeviceList(_ handler: @escaping () -> Void) -> AudioPropertyObservation {
        AudioPropertyObservation(objectID: .system, selector: kAudioHardwarePropertyDevices, handler: handler)
    }

    func observeIsRunningSomewhere(_ handler: @escaping () -> Void) -> AudioPropertyObservation {
        AudioPropertyObservation(objectID: id, selector: kAudioDevicePropertyDeviceIsRunningSomewhere, handler: handler)
    }
}

/**
 macOS は Mac で音声を使っているアプリがあると、他の機器に取られた AirPods を Mac で再生を始めても取り戻さない。
 音を出さずに出力を開いたままのアプリ (Android エミュレータなど) も含まれるため、警告でそのアプリを知らせるのに使う
 */
struct AudioProcess {
    let id: AudioObjectID

    /// Core Audio のプロセスオブジェクトは macOS 14 からのため、macOS 13 では取得に失敗して空になる
    static var runningOutput: [AudioProcess] {
        AudioObjectID.system.objectIDs(for: kAudioHardwarePropertyProcessObjectList)
            .map(AudioProcess.init)
            .filter { $0.id.flag(for: kAudioProcessPropertyIsRunningOutput) }
    }

    /// qemu などアプリとして起動していないプロセスもあるため、実行ファイル名に戻す
    var name: String {
        var address = AudioObjectPropertyAddress(selector: kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &pid) == noErr else {
            return ""
        }
        if let name = NSRunningApplication(processIdentifier: pid)?.localizedName {
            return name
        } else {
            var buffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) + 1)
            proc_name(pid, &buffer, UInt32(buffer.count))
            return String(cString: buffer)
        }
    }
}

/**
 ブロックで登録する AudioObjectAddPropertyListenerBlock は、Swift から解除すると noErr を返すのに解除されず、
 作り直すたびに古い監視が溜まって1回の変化で何十回も呼ばれる (2026-12-31 に確認)。そのため C の関数で登録する。
 通知は Core Audio のスレッドから届き、解放と行き違うことがあるため、ポインタではなく番号を渡してメインスレッドで引き当てる。
 生成と解放はメインスレッドで行う
 */
final class AudioPropertyObservation {
    private static var handlers = [Int: () -> Void]()
    private static var lastID = 0
    private static let listener: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        let id = Int(bitPattern: clientData)
        DispatchQueue.main.async {
            AudioPropertyObservation.handlers[id]?()
        }
        return noErr
    }

    private let id: Int
    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress

    fileprivate init(objectID: AudioObjectID, selector: AudioObjectPropertySelector, handler: @escaping () -> Void) {
        Self.lastID += 1
        id = Self.lastID
        self.objectID = objectID
        address = AudioObjectPropertyAddress(selector: selector)
        Self.handlers[id] = handler
        let status = AudioObjectAddPropertyListener(objectID, &address, Self.listener, UnsafeMutableRawPointer(bitPattern: id))
        if status != noErr {
            Logger.app.error("Failed to observe audio property \(selector, privacy: .public): \(status, privacy: .public)")
        }
    }

    deinit {
        AudioObjectRemovePropertyListener(objectID, &address, Self.listener, UnsafeMutableRawPointer(bitPattern: id))
        Self.handlers[id] = nil
    }
}

private extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    /// 一覧を取れないときは、その種類のオブジェクトが無いものとして扱う
    func objectIDs(for selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(selector: selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr else {
            return []
        }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    /// 読めないときは 0 (真偽値なら使用中ではない、種類なら不明) として扱う
    func value(for selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
        var address = AudioObjectPropertyAddress(selector: selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &value) == noErr else {
            return 0
        }
        return value
    }

    /// Core Audio の真偽値は UInt32 で返る
    func flag(for selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        value(for: selector, scope: scope) != 0
    }
}

private extension AudioObjectPropertyAddress {
    init(selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        self.init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}

extension Logger {
    static let app = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.wata.AudioAnchor", category: "app")
}
