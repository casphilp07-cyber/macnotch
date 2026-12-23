import AppKit
import SwiftUI
import IOKit.ps
import CoreAudio
import AudioToolbox
import EventKit

// MARK: - Battery

@MainActor
final class BatteryMonitor: ObservableObject {
    @Published var level = 100
    @Published var isCharging = false
    @Published var onAC = false
    @Published var hasBattery = false
    @Published var minutesToFull: Int?

    var onEvent: ((CompactItem) -> Void)?
    private var warnedLow = false
    private var source: CFRunLoopSource?

    func start() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<BatteryMonitor>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { me.update(notify: true) }
        }, ctx)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        update(notify: false)
    }

    func update(notify: Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            hasBattery = true
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
            let max = d[kIOPSMaxCapacityKey] as? Int ?? 100
            let newLevel = max > 0 ? Int((Double(cur) / Double(max) * 100).rounded()) : cur
            let newAC = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let charging = d[kIOPSIsChargingKey] as? Bool ?? false
            let ttf = d[kIOPSTimeToFullChargeKey] as? Int
            let wasAC = onAC
            level = newLevel; onAC = newAC; isCharging = charging
            minutesToFull = (ttf ?? -1) > 0 ? ttf : nil

            guard notify else { return }
            if newAC && !wasAC {
                onEvent?(CompactItem(id: "ac-on", left: .symbol("bolt.fill", .green), rightText: "\(newLevel)%",
                                     label: "Lädt", accent: .green))
                warnedLow = false
            } else if !newAC && wasAC {
                onEvent?(CompactItem(id: "ac-off", left: .symbol(batterySymbol(newLevel), .white), rightText: "\(newLevel)%",
                                     label: "Akku"))
            } else if !newAC, newLevel <= 15, !warnedLow {
                warnedLow = true
                onEvent?(CompactItem(id: "low", left: .symbol("battery.25percent", .red), rightText: "\(newLevel)%",
                                     title: "Akku schwach", subtitle: "Noch \(newLevel)% – Ladegerät anschließen",
                                     isDetail: true))
            }
            return
        }
    }

    func preview() {
        onEvent?(CompactItem(id: "ac-on-preview", left: .symbol("bolt.fill", .green), rightText: "\(level)%",
                             label: "Lädt", accent: .green))
    }

    func batterySymbol(_ l: Int) -> String {
        switch l {
        case ..<13: "battery.0percent"
        case ..<38: "battery.25percent"
        case ..<63: "battery.50percent"
        case ..<88: "battery.75percent"
        default: "battery.100percent"
        }
    }
}

// MARK: - Volume (CoreAudio listener; the system HUD still appears in addition)

@MainActor
final class VolumeMonitor {
    var onChange: ((Float, Bool) -> Void)?
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var lastVolume: Float = -1
    private var lastMuted = false

    private var volumeAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    private var muteAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        MainActor.assumeIsolated { self?.read(notify: true) }
    }

    func start() {
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.attach() }
        }
        attach()
    }

    private func attach() {
        if device != kAudioObjectUnknown {
            AudioObjectRemovePropertyListenerBlock(device, &volumeAddr, .main, listener)
            AudioObjectRemovePropertyListenerBlock(device, &muteAddr, .main, listener)
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        device = id
        AudioObjectAddPropertyListenerBlock(device, &volumeAddr, .main, listener)
        AudioObjectAddPropertyListenerBlock(device, &muteAddr, .main, listener)
        read(notify: false)
    }

    private func read(notify: Bool) {
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        AudioObjectGetPropertyData(device, &volumeAddr, 0, nil, &size, &vol)
        var mute: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(device, &muteAddr, 0, nil, &size, &mute)
        let muted = mute != 0
        defer { lastVolume = vol; lastMuted = muted }
        guard notify, abs(vol - lastVolume) > 0.001 || muted != lastMuted else { return }
        onChange?(vol, muted)
    }
}

// MARK: - System stats (only sampled while the page is visible)

@MainActor
final class SystemStats: ObservableObject {
    @Published var cpu: Double = 0
    @Published var memUsed: Double = 0
    @Published var cpuHistory: [Double] = Array(repeating: 0, count: 40)
    @Published var memHistory: [Double] = Array(repeating: 0, count: 40)
    let memTotal = Double(ProcessInfo.processInfo.physicalMemory)

    private var timer: Timer?
    private var prevTicks: [UInt32]?

    func start() {
        guard timer == nil else { return }
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    private func sample() {
        // CPU
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        if host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
           let info {
            let ticks = (0..<Int(infoCount)).map { UInt32(bitPattern: info[$0]) }
            if let prev = prevTicks, prev.count == ticks.count {
                var busy: UInt64 = 0, all: UInt64 = 0
                for c in 0..<Int(count) {
                    let base = c * Int(CPU_STATE_MAX)
                    let user = UInt64(ticks[base + Int(CPU_STATE_USER)] &- prev[base + Int(CPU_STATE_USER)])
                    let sys = UInt64(ticks[base + Int(CPU_STATE_SYSTEM)] &- prev[base + Int(CPU_STATE_SYSTEM)])
                    let nice = UInt64(ticks[base + Int(CPU_STATE_NICE)] &- prev[base + Int(CPU_STATE_NICE)])
                    let idle = UInt64(ticks[base + Int(CPU_STATE_IDLE)] &- prev[base + Int(CPU_STATE_IDLE)])
                    busy += user + sys + nice
                    all += user + sys + nice + idle
                }
                cpu = all > 0 ? Double(busy) / Double(all) : 0
            }
            prevTicks = ticks
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        // Memory
        var vm = vm_statistics64()
        var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size)
            }
        }
        if kr == KERN_SUCCESS {
            let page = Double(vm_kernel_page_size)
            memUsed = (Double(vm.active_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)) * page
        }
        cpuHistory = Array((cpuHistory + [cpu]).suffix(40))
        memHistory = Array((memHistory + [memUsed / memTotal]).suffix(40))
    }
}

