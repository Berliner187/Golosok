import Foundation
import CoreAudio

/// Заглушает системный вывод на время записи, чтобы музыка и видео не попадали в микрофон
/// и не мешали распознаванию. Включается настройкой `muteSystemAudioWhileRecording`.
///
/// Как работает:
/// - сначала пробуем системный mute устройства вывода; если его нет — опускаем громкость в ноль;
/// - уже заглушённый звук не трогаем и потом не включаем;
/// - состояние пишется в UserDefaults: если приложение закрыли посреди записи,
///   звук вернётся при следующем запуске (`restoreIfNeeded`);
/// - воспроизведение не ставится на паузу: музыка играет дальше, просто без звука.
final class SystemAudioMuter {
    static let shared = SystemAudioMuter()

    /// Пауза перед заглушением: сигнал старта записи должен успеть прозвучать.
    private static let startCueDelay: TimeInterval = 0.45
    private static let defaultsKey = "systemAudioMuter.saved"

    private struct Saved: Codable {
        var device: UInt32
        var mute: Bool
        var elements: [UInt32]
        var volumes: [Float]
    }

    private var saved: Saved?
    private var pending: DispatchWorkItem?

    private init() {
        saved = Self.loadPersisted()
    }

    // MARK: API (любой поток)

    /// Заглушить после сигнала старта. Ничего не делает, если настройка выключена.
    func duck() {
        onMain {
            guard AudioCapture.shared.muteSystemAudioWhileRecording else { return }
            self.pending?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.applyMute() }
            self.pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.startCueDelay, execute: work)
        }
    }

    /// Вернуть звук. Безопасно вызывать сколько угодно раз.
    func restore() {
        onMain {
            self.pending?.cancel()
            self.pending = nil
            self.applyRestore()
        }
    }

    /// На запуске: если прошлый сеанс закрылся с заглушённым звуком — возвращаем.
    func restoreIfNeeded() {
        onMain { self.applyRestore() }
    }

    // MARK: Внутреннее (только main)

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func applyMute() {
        pending = nil
        guard saved == nil else { return }   // уже заглушили
        let device = Self.defaultOutputDevice()
        guard device != 0 else { return }

        // 1. Системный mute
        var muteAddr = Self.address(kAudioDevicePropertyMute, element: 0)
        if Self.isSettable(device, &muteAddr), let current = Self.getUInt32(device, &muteAddr) {
            if current != 0 { return }       // уже заглушено пользователем
            if Self.setUInt32(device, &muteAddr, 1) {
                remember(Saved(device: device, mute: true, elements: [], volumes: []))
                AppLogger.shared.info("Audio", "Системный звук заглушён на время записи", details: "mute")
                return
            }
        }

        // 2. Громкость: общий регулятор, иначе левый и правый каналы
        var elements: [UInt32] = []
        var volumes: [Float] = []
        var master = Self.address(kAudioDevicePropertyVolumeScalar, element: 0)
        if Self.isSettable(device, &master), let v = Self.getFloat(device, &master) {
            elements = [0]; volumes = [v]
        } else {
            for channel in [UInt32(1), 2] {
                var a = Self.address(kAudioDevicePropertyVolumeScalar, element: channel)
                if Self.isSettable(device, &a), let v = Self.getFloat(device, &a) {
                    elements.append(channel); volumes.append(v)
                }
            }
        }
        guard !elements.isEmpty else {
            AppLogger.shared.warn("Audio", "Устройство вывода не позволяет заглушить звук")
            return
        }
        if volumes.allSatisfy({ $0 == 0 }) { return }   // уже тихо

        let state = Saved(device: device, mute: false, elements: elements, volumes: volumes)
        remember(state)   // сначала запоминаем, потом меняем: так звук не потеряется при сбое
        for element in elements {
            var a = Self.address(kAudioDevicePropertyVolumeScalar, element: element)
            _ = Self.setFloat(device, &a, 0)
        }
        AppLogger.shared.info("Audio", "Системный звук заглушён на время записи", details: "громкость")
    }

    private func applyRestore() {
        guard let state = saved else { return }
        saved = nil
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)

        if state.mute {
            var a = Self.address(kAudioDevicePropertyMute, element: 0)
            _ = Self.setUInt32(state.device, &a, 0)
        } else {
            for (element, volume) in zip(state.elements, state.volumes) {
                var a = Self.address(kAudioDevicePropertyVolumeScalar, element: element)
                _ = Self.setFloat(state.device, &a, volume)
            }
        }
        AppLogger.shared.info("Audio", "Системный звук возвращён")
    }

    private func remember(_ state: Saved) {
        saved = state
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private static func loadPersisted() -> Saved? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    // MARK: CoreAudio

    private static func defaultOutputDevice() -> UInt32 {
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private static func address(_ selector: AudioObjectPropertySelector, element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
    }

    private static func isSettable(_ device: UInt32, _ addr: inout AudioObjectPropertyAddress) -> Bool {
        guard AudioObjectHasProperty(device, &addr) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &addr, &settable) == noErr && settable.boolValue
    }

    private static func getUInt32(_ device: UInt32, _ addr: inout AudioObjectPropertyAddress) -> UInt32? {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func setUInt32(_ device: UInt32, _ addr: inout AudioObjectPropertyAddress, _ value: UInt32) -> Bool {
        var v = value
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v) == noErr
    }

    private static func getFloat(_ device: UInt32, _ addr: inout AudioObjectPropertyAddress) -> Float? {
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func setFloat(_ device: UInt32, _ addr: inout AudioObjectPropertyAddress, _ value: Float) -> Bool {
        var v = value
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }
}
