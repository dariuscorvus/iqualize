// iQualize Capture Helper
//
// Tiny child process spawned by the main iQualize app to host the CATap +
// aggregate IOProc. The main app does NO audio capture itself — it only
// reads captured audio from a shared-memory ring buffer this helper fills.
//
// Why separate processes:
// Empirically (see docs/CONTINUITY.md, 2026-05-28 experiments), a process that
// both (a) owns an active CATap and (b) has a render IOProc on the same
// output device is treated by coreaudiod as non-preemptible by Continuity.
// Killing the iQualize process instantly frees the AirPods for handoff;
// stopping just the render but keeping the tap also frees them. So the
// blocker is the *combination* in one process. Split them and the render
// process becomes a normal media app that Continuity can preempt.

import CoreAudio
import AudioToolbox
import Darwin
import Foundation
import IQCaptureProtocol
import IQRingAtomics
import os.log

private let capLog = OSLog(subsystem: "com.iqualize", category: "capture-helper")

// MARK: - Shared layout
//
// SharedHeader and the layout version live in IQCaptureProtocol — one
// definition shared with the app's CaptureClient (#175).

// MARK: - State (all nonisolated for the IOProc + signal handlers)

// File-backed shared memory in /tmp. Cross-process access works via standard
// POSIX file permissions — no POSIX-shm namespace quirks (which empirically
// reject O_RDWR between two binaries with different code-signing identifiers
// on macOS, even with 0o666 + fchmod).
nonisolated(unsafe) var shmPath: String = "/tmp/iqualize-cap-\(getpid()).bin"
nonisolated(unsafe) var shmFD: Int32 = -1
nonisolated(unsafe) var shmTotalSize: size_t = 0
nonisolated(unsafe) var headerPtr: UnsafeMutablePointer<SharedHeader>? = nil
/// Points at headerPtr.pointee.writeHead — the one field published across
/// processes with release semantics (see iq_ring_atomics.h).
nonisolated(unsafe) var writeHeadFieldPtr: UnsafeMutablePointer<UInt64>? = nil
nonisolated(unsafe) var dataPtr: UnsafeMutablePointer<Float>? = nil
nonisolated(unsafe) var dataMask: UInt64 = 0
nonisolated(unsafe) var tapID = AudioObjectID(kAudioObjectUnknown)
nonisolated(unsafe) var aggID = AudioObjectID(kAudioObjectUnknown)
nonisolated(unsafe) var procID: AudioDeviceIOProcID?
nonisolated(unsafe) var tapDescription: AnyObject?
nonisolated(unsafe) var baseExcludedObjects: [AudioObjectID] = []
nonisolated(unsafe) var excludedMicUsers: Set<AudioObjectID> = []
nonisolated(unsafe) var micPollTimer: DispatchSourceTimer?
/// Process objects seen at the last poll, for spotting newly-launched apps (#140).
nonisolated(unsafe) var knownProcessObjects: Set<AudioObjectID> = []
/// Newly-appeared processes still being watched for output, and the polls each has
/// left. A process registers with the HAL before it starts playing, so checking
/// once at appearance would miss nearly everyone.
nonisolated(unsafe) var pendingNewProcesses: [AudioObjectID: Int] = [:]

// App Mixer state (see "App Mixer" below). Main-queue only: the poll timer and
// the stdin control reader both hop onto the main queue before touching it.
/// Desired PID sets, as last received from the app.
nonisolated(unsafe) var processRouting = CaptureProcessRouting.empty
/// The mute tap: a muted mixdown tap of every silenced process, never read.
nonisolated(unsafe) var muteTapID = AudioObjectID(kAudioObjectUnknown)
nonisolated(unsafe) var muteTapDescription: AnyObject?
/// Private aggregate that anchors the mute tap. Never started, no IOProc.
nonisolated(unsafe) var muteAggID = AudioObjectID(kAudioObjectUnknown)
/// Process objects currently held in the mute tap.
nonisolated(unsafe) var appliedMutedObjects: [AudioObjectID] = []
/// Process objects excluded from the EQ tap on the App Mixer's behalf.
nonisolated(unsafe) var routedExclusions: [AudioObjectID] = []
nonisolated(unsafe) var lastMuteTapError: OSStatus = noErr

// MARK: - Helpers

func stderrLog(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

func writeStartupFailure(_ failure: CaptureStartupFailure) {
    guard let lineData = try? failure.encodedLine() else { return }
    lineData.withUnsafeBytes { buf in
        var remaining = buf.count
        var p = buf.baseAddress!
        while remaining > 0 {
            let n = write(STDOUT_FILENO, p, remaining)
            if n <= 0 { break }
            remaining -= n
            p = p.advanced(by: n)
        }
    }
    fsync(STDOUT_FILENO)
}

func failStartup(_ failure: CaptureStartupFailure) -> Never {
    writeStartupFailure(failure)
    cleanupOnce()
    exit(failure.exitCode)
}

func caCheckExit(_ status: OSStatus, stage: CaptureStartupFailure.Stage,
                 _ msg: String, exitCode: Int32) {
    if status != noErr {
        stderrLog("[capture] \(msg): OSStatus \(status)")
        failStartup(CaptureStartupFailure(stage: stage, exitCode: exitCode,
                                          osStatus: Int32(status)))
    }
}

@Sendable func cleanup() {
    micPollTimer?.cancel()
    micPollTimer = nil
    if muteAggID != kAudioObjectUnknown {
        AudioHardwareDestroyAggregateDevice(muteAggID)
    }
    if muteTapID != kAudioObjectUnknown {
        if #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(muteTapID)
        }
    }
    if aggID != kAudioObjectUnknown {
        if let p = procID {
            AudioDeviceStop(aggID, p)
            if #available(macOS 14.2, *) {
                AudioDeviceDestroyIOProcID(aggID, p)
            }
        }
        AudioHardwareDestroyAggregateDevice(aggID)
    }
    if tapID != kAudioObjectUnknown {
        if #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(tapID)
        }
    }
    if shmFD >= 0 {
        if let h = headerPtr {
            munmap(UnsafeMutableRawPointer(h), shmTotalSize)
        }
        close(shmFD)
        unlink(shmPath)
    }
}

// The stdin-EOF watcher thread and the SIGTERM dispatch handler both race to
// call cleanup() on shutdown (CaptureClient.stop() closes stdin and sends
// SIGTERM with no gap between them, as a belt-and-suspenders pair). Guard so
// cleanup only actually runs once — otherwise both paths can fire concurrently
// and double-tear-down the same CoreAudio objects and mapped memory.
private let cleanupLock = NSLock()
nonisolated(unsafe) private var didCleanup = false

@Sendable func cleanupOnce() {
    cleanupLock.lock()
    defer { cleanupLock.unlock() }
    guard !didCleanup else { return }
    didCleanup = true
    cleanup()
}

// MARK: - Call exclusion (#131)
//
// While a process runs a voice session (WhatsApp/FaceTime/the phone-relay
// daemon hold the microphone), macOS ducks all "other audio" on the output
// device but exempts the session owner's own stream. Tapping + muting a call
// app and re-rendering its voice through the main app's engine turns that
// voice into "other audio" — the OS ducks it (~18 dB measured, #131) and
// calls sound far too quiet. Excluding mic-holding processes from the tap
// lets their audio play natively at session-owner volume. Their audio skips
// the EQ while they hold the mic and returns to the tap when they release it.
//
// Polled, not listened: the process-list property listener goes silent for a
// process that itself holds an active CATap (#87) — assume per-process
// properties behave the same and poll.

func processObjectList() -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let systemObject = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr else { return [] }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    guard count > 0 else { return [] }
    var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
    guard AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

private func processFlag(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(obj, &address, 0, nil, &size, &running) == noErr else { return false }
    return running != 0
}

/// A call runs BOTH directions: mic capture and voice playback. Requiring
/// both keeps mic-only processes (dictation, screen recording, audio
/// measurement tools) in the tap — excluding them buys nothing and every
/// description update churns the live tap.
func processInCall(_ obj: AudioObjectID) -> Bool {
    processFlag(obj, kAudioProcessPropertyIsRunningInput)
        && processFlag(obj, kAudioProcessPropertyIsRunningOutput)
}

func processLogName(_ obj: AudioObjectID) -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyBundleID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var bundleID: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    let err = withUnsafeMutablePointer(to: &bundleID) { ptr in
        AudioObjectGetPropertyData(obj, &address, 0, nil, &size, ptr)
    }
    let bid = err == noErr ? (bundleID as String) : ""
    return bid.isEmpty ? "audio object \(obj)" : bid
}

func micUsingProcesses() -> Set<AudioObjectID> {
    Set(processObjectList().filter(processInCall))
}

/// Push the current exclusion list (base + mic users + App Mixer) into the
/// live tap. kAudioTapPropertyDescription is documented settable on an
/// existing tap.
@available(macOS 14.2, *)
func applyTapExclusions() {
    guard let desc = tapDescription as? CATapDescription,
          tapID != kAudioObjectUnknown else { return }
    var processes = baseExcludedObjects
    for obj in excludedMicUsers where !processes.contains(obj) { processes.append(obj) }
    for obj in routedExclusions where !processes.contains(obj) { processes.append(obj) }
    desc.processes = processes
    let err = setTapDescription(tapID, desc)
    if err != noErr {
        os_log(.error, log: capLog, "tap description update failed: OSStatus %{public}d", err)
    }
}

@available(macOS 14.2, *)
func setTapDescription(_ tap: AudioObjectID, _ desc: CATapDescription) -> OSStatus {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioTapPropertyDescription,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var descRef: CATapDescription? = desc
    return withUnsafeMutablePointer(to: &descRef) { ptr in
        AudioObjectSetPropertyData(tap, &address, 0, nil,
                                   UInt32(MemoryLayout<CATapDescription?>.stride), ptr)
    }
}

func pidToObject(_ pid: pid_t) -> AudioObjectID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var p = pid
    var obj = AudioObjectID(kAudioObjectUnknown)
    var sz = UInt32(MemoryLayout<AudioObjectID>.size)
    let err = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address,
        UInt32(MemoryLayout<pid_t>.size), &p,
        &sz, &obj
    )
    return err == noErr ? obj : AudioObjectID(kAudioObjectUnknown)
}

// MARK: - App Mixer
//
// Silenced processes are excluded from the EQ tap (otherwise the app's render
// would play them again) and held in a second, private mute tap that nobody
// reads. Bypassed processes are only excluded from the EQ tap, so they play
// natively without EQ (#212).
//
// Measured on macOS 26.6.2 (Spikes/MuteTapSpike, 2026-12-07): a .muted tap
// with no reader does NOT silence a process that is in its description from
// creation, but does once the tap belongs to a private aggregate (even one
// never started), and live description updates take effect in ~15-20 ms.
// So the mute tap is created empty, anchored in its own never-started
// aggregate, and only ever changed live. It stays out of the capture
// aggregate on purpose: that IOProc copies every input buffer into the ring,
// and silenced audio would reach the EQ.
//
// Muting wins over the call exclusion (#131): a silenced process that takes
// the microphone stays silenced, because its mute-tap membership does not
// depend on the EQ tap's exclusion list.

/// Resolves PIDs to process objects. A PID without an object yet (the
/// process has not touched Core Audio) is skipped and retried on later polls.
func resolveProcessObjects(_ pids: Set<Int32>) -> [AudioObjectID] {
    pids.sorted().map { pidToObject($0) }.filter { $0 != kAudioObjectUnknown }
}

@available(macOS 14.2, *)
func createMuteTap() {
    let desc = CATapDescription(stereoMixdownOfProcesses: [])
    desc.uuid = UUID()
    desc.muteBehavior = .muted
    desc.isPrivate = true
    desc.name = "iQualize-App-Mixer-Mute"
    var tap = AudioObjectID(kAudioObjectUnknown)
    let tapErr = AudioHardwareCreateProcessTap(desc, &tap)
    guard tapErr == noErr else {
        os_log(.error, log: capLog,
               "mute tap creation failed: OSStatus %{public}d — muting unavailable", tapErr)
        return
    }
    let aggDesc: [String: Any] = [
        kAudioAggregateDeviceNameKey: "iQualize-App-Mixer-Mute",
        kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [
            [kAudioSubTapUIDKey: desc.uuid.uuidString]
        ],
    ]
    var agg = AudioObjectID(kAudioObjectUnknown)
    let aggErr = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg)
    guard aggErr == noErr else {
        os_log(.error, log: capLog,
               "mute aggregate creation failed: OSStatus %{public}d — muting unavailable", aggErr)
        AudioHardwareDestroyProcessTap(tap)
        return
    }
    muteTapID = tap
    muteTapDescription = desc
    muteAggID = agg
    os_log(.default, log: capLog, "mute tap ready id=%{public}d", tap)
}

@available(macOS 14.2, *)
func setMuteTapProcesses(_ objects: [AudioObjectID]) -> Bool {
    guard let desc = muteTapDescription as? CATapDescription,
          muteTapID != kAudioObjectUnknown else { return false }
    desc.processes = objects
    let err = setTapDescription(muteTapID, desc)
    if err != noErr {
        // Retried every poll tick; log each distinct failure once.
        if err != lastMuteTapError {
            os_log(.error, log: capLog, "mute tap update failed: OSStatus %{public}d", err)
        }
        lastMuteTapError = err
        return false
    }
    lastMuteTapError = noErr
    return true
}

/// Brings both taps in line with `processRouting`. Ordered so a process
/// changing state is never briefly audible unprocessed: one being silenced
/// joins the mute tap before it leaves the EQ tap, one being released
/// rejoins the EQ tap before it leaves the mute tap.
@available(macOS 14.2, *)
func applyProcessRouting() {
    let muteAvailable = muteTapID != kAudioObjectUnknown
    let muted = muteAvailable ? resolveProcessObjects(processRouting.muted) : []
    let bypassed = resolveProcessObjects(processRouting.bypassed)
    guard muted != appliedMutedObjects
            || exclusions(muted: muted, bypassed: bypassed) != routedExclusions else { return }

    // 1. Silence newcomers first, keeping the ones on their way out for now.
    let union = appliedMutedObjects + muted.filter { !appliedMutedObjects.contains($0) }
    if union != appliedMutedObjects, setMuteTapProcesses(union) {
        appliedMutedObjects = union
    }
    // 2. Exclude from the EQ tap only what the mute tap actually holds: if
    //    the mute update failed, the process stays audible through the EQ
    //    instead of playing unprocessed.
    let held = muted.filter { appliedMutedObjects.contains($0) }
    let wanted = exclusions(muted: held, bypassed: bypassed)
    if wanted != routedExclusions {
        routedExclusions = wanted
        applyTapExclusions()
    }
    // 3. Release the ones that left, now that they are back in the EQ tap.
    if appliedMutedObjects != held, setMuteTapProcesses(held) {
        appliedMutedObjects = held
    }
    os_log(.default, log: capLog,
           "app mixer: %{public}d muted, %{public}d bypassed (of %{public}d/%{public}d requested)",
           appliedMutedObjects.count, bypassed.count,
           processRouting.muted.count, processRouting.bypassed.count)
}

func exclusions(muted: [AudioObjectID], bypassed: [AudioObjectID]) -> [AudioObjectID] {
    var result = muted
    for obj in bypassed where !result.contains(obj) { result.append(obj) }
    return result
}

/// Refresh the live tap when a newly-launched app starts playing.
///
/// A global tap is supposed to cover processes that start after it was created, but
/// #87 saw a late-launched app end up muted with its audio silently dropped rather
/// than routed. The main app used to fix that by restarting the whole tap, which
/// tore down this helper and spliced ~100 ms of silence into playback (#140). Setting
/// kAudioTapPropertyDescription on the live tap re-resolves it in place instead —
/// verified returning noErr here in the helper, with the IOProc running.
///
/// Only newly-appeared processes that actually start playing trigger a refresh.
/// Most process objects never play — measured 5 of 7 over a 30 s window — and every
/// description update churns the live tap, so refreshing on bare list growth would
/// trade a rare dropout for constant churn.
@available(macOS 14.2, *)
func pollNewOutputProcesses() {
    let current = Set(processObjectList())
    let firstPass = knownProcessObjects.isEmpty
    for appeared in current.subtracting(knownProcessObjects) {
        pendingNewProcesses[appeared] = newProcessWatchPolls
    }
    knownProcessObjects = current
    // run() seeds the tap against the processes alive at creation, so the first
    // poll's "new" processes are just that baseline.
    if firstPass { pendingNewProcesses.removeAll(); return }

    var startedOutput: [AudioObjectID] = []
    for (obj, pollsLeft) in pendingNewProcesses {
        guard current.contains(obj) else { pendingNewProcesses[obj] = nil; continue }
        if processFlag(obj, kAudioProcessPropertyIsRunningOutput) {
            pendingNewProcesses[obj] = nil
            startedOutput.append(obj)
        } else if pollsLeft <= 1 {
            pendingNewProcesses[obj] = nil
        } else {
            pendingNewProcesses[obj] = pollsLeft - 1
        }
    }
    guard !startedOutput.isEmpty else { return }

    applyTapExclusions()
    for obj in startedOutput {
        os_log(.default, log: capLog,
               "new output process %{public}@ — tap refreshed in place", processLogName(obj))
    }
}

/// How long a new process stays under observation, in poll ticks (1 s each).
let newProcessWatchPolls = 8

@available(macOS 14.2, *)
func pollMicUsers() {
    let mic = micUsingProcesses()
    guard mic != excludedMicUsers else { return }
    let added = mic.subtracting(excludedMicUsers)
    let removed = excludedMicUsers.subtracting(mic)
    excludedMicUsers = mic
    applyTapExclusions()
    for obj in added {
        os_log(.default, log: capLog,
               "call exclusion: +%{public}@ (holds mic, plays direct)", processLogName(obj))
    }
    for obj in removed {
        os_log(.default, log: capLog,
               "call exclusion: -%{public}@ (released mic, back through EQ)", processLogName(obj))
    }
}

// MARK: - Tap construction

@available(macOS 14.2, *)
func configureCaptureTap(_ desc: CATapDescription) {
    desc.uuid = UUID()
    desc.muteBehavior = .muted
    desc.name = "iQualize-EQ-Capture"
}

func readTapFormat(_ tap: AudioObjectID, _ format: inout AudioStreamBasicDescription) -> OSStatus {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioTapPropertyFormat,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    return AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format)
}

/// The IOProc copy loop and the app's reader both assume interleaved Float32;
/// the global tap is that by contract, a device tap only if its stream is.
func isInterleavedFloat32(_ format: AudioStreamBasicDescription) -> Bool {
    format.mFormatID == kAudioFormatLinearPCM
        && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        && format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        && format.mBitsPerChannel == 32
}

/// A muted tap on the first output stream of `deviceUID`, reporting that
/// stream's own format, or nil if Core Audio refuses it.
@available(macOS 14.2, *)
func createDeviceTap(deviceUID: String, excluding excluded: [AudioObjectID])
    -> (id: AudioObjectID, description: CATapDescription, format: AudioStreamBasicDescription)? {
    let desc = CATapDescription(excludingProcesses: excluded, deviceUID: deviceUID, stream: 0)
    configureCaptureTap(desc)
    var id = AudioObjectID(kAudioObjectUnknown)
    var status = AudioHardwareCreateProcessTap(desc, &id)
    var format = AudioStreamBasicDescription()
    if status == noErr {
        status = readTapFormat(id, &format)
        if status != noErr { AudioHardwareDestroyProcessTap(id) }
    }
    guard status == noErr else {
        os_log(.error, log: capLog, "device tap on %{public}@ failed: OSStatus %{public}d — keeping global tap",
               deviceUID, status)
        return nil
    }
    return (id, desc, format)
}

// MARK: - Entry point (gated on macOS 14.2 for CATap availability)

@available(macOS 14.2, *)
func run() {
    os_log(.default, log: capLog, "run() start  pid=%{public}d ppid=%{public}d", getpid(), getppid())
    // 1. Resolve PIDs to exclude (parent + self) so we don't tap audio
    //    iQualize main or this helper produce.
    let parentPID = getppid()

    var excluded: [AudioObjectID] = []
    let parentObj = pidToObject(parentPID)
    if parentObj != kAudioObjectUnknown { excluded.append(parentObj) }
    let ourObj = pidToObject(getpid())
    if ourObj != kAudioObjectUnknown { excluded.append(ourObj) }
    baseExcludedObjects = excluded

    // Also exclude anything already holding the mic — a call may be in
    // progress when the tap is created, including on tap restarts (#131).
    excludedMicUsers = micUsingProcesses()
    for obj in excludedMicUsers where !baseExcludedObjects.contains(obj) {
        excluded.append(obj)
        os_log(.default, log: capLog,
               "call exclusion at start: %{public}@", processLogName(obj))
    }

    // App Mixer startup sets (CaptureProcessRouting). Bypassed processes are
    // excluded from the first tap already. Silenced ones are only excluded
    // once the mute tap exists (after the handshake, step 9): until then
    // they stay in the EQ tap rather than playing unprocessed.
    processRouting = CaptureProcessRouting.fromArguments(CommandLine.arguments)
    routedExclusions = resolveProcessObjects(processRouting.bypassed)
    for obj in routedExclusions where !excluded.contains(obj) {
        excluded.append(obj)
    }

    // 2. Create CATap
    var tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
    configureCaptureTap(tapDesc)

    os_log(.default, log: capLog, "about to create process tap")
    caCheckExit(
        AudioHardwareCreateProcessTap(tapDesc, &tapID),
        stage: .processTap, "Failed to create process tap", exitCode: 10
    )
    tapDescription = tapDesc
    os_log(.default, log: capLog, "tap created id=%{public}d", tapID)

    // 3. Read tap format
    var tapFormat = AudioStreamBasicDescription()
    caCheckExit(
        readTapFormat(tapID, &tapFormat),
        stage: .tapFormat, "Failed to read tap format", exitCode: 11
    )

    // 3b. The global tap reports one fixed rate (48 kHz as measured). When the app offers its output
    //     device and that device runs stereo at another rate, tap the device
    //     directly so its audio arrives unconverted (CaptureTapChoice). Any
    //     failure keeps the global tap.
    if let deviceUID = CaptureTapChoice.deviceUID(fromArguments: CommandLine.arguments),
       let device = createDeviceTap(deviceUID: deviceUID, excluding: excluded) {
        if isInterleavedFloat32(device.format),
           CaptureTapChoice.prefersDeviceTap(globalSampleRate: tapFormat.mSampleRate,
                                             deviceSampleRate: device.format.mSampleRate,
                                             deviceChannels: device.format.mChannelsPerFrame) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = device.id
            tapDesc = device.description
            tapDescription = tapDesc
            tapFormat = device.format
            os_log(.default, log: capLog, "device tap adopted: %{public}@ at %{public}.0f Hz",
                   deviceUID, tapFormat.mSampleRate)
        } else {
            AudioHardwareDestroyProcessTap(device.id)
            os_log(.default, log: capLog,
                   "device tap not needed: %{public}@ is %{public}u ch at %{public}.0f Hz",
                   deviceUID, device.format.mChannelsPerFrame, device.format.mSampleRate)
        }
    }
    let sampleRate = tapFormat.mSampleRate
    let channels = tapFormat.mChannelsPerFrame
    let ringFrames = 16384
    let dataFloatsRaw = ringFrames * Int(channels)
    var pow2 = 1
    while pow2 < dataFloatsRaw { pow2 *= 2 }
    let dataFloatsPow2 = pow2
    dataMask = UInt64(dataFloatsPow2 - 1)

    // 4. Allocate shared memory
    let headerSize = CaptureLayout.alignedHeaderSize
    let dataBytes = dataFloatsPow2 * MemoryLayout<Float>.size
    shmTotalSize = size_t(headerSize + dataBytes)

    unlink(shmPath)
    shmFD = shmPath.withCString { open($0, O_CREAT | O_RDWR, 0o666) }
    if shmFD < 0 {
        stderrLog("[capture] open(\(shmPath)) failed: errno=\(errno)")
        failStartup(CaptureStartupFailure(stage: .sharedMemory, exitCode: 20))
    }
    // Belt-and-suspenders for cross-process access between differently
    // signed binaries: explicit fchmod after creation.
    _ = fchmod(shmFD, 0o666)
    if ftruncate(shmFD, off_t(shmTotalSize)) != 0 {
        stderrLog("[capture] ftruncate failed: errno=\(errno)")
        failStartup(CaptureStartupFailure(stage: .sharedMemory, exitCode: 21))
    }
    guard let mapped = mmap(nil, shmTotalSize, PROT_READ | PROT_WRITE, MAP_SHARED, shmFD, 0),
          mapped != MAP_FAILED else {
        stderrLog("[capture] mmap failed: errno=\(errno)")
        failStartup(CaptureStartupFailure(stage: .sharedMemory, exitCode: 22))
    }

    headerPtr = mapped.bindMemory(to: SharedHeader.self, capacity: 1)
    headerPtr!.pointee = SharedHeader(
        writeHead: 0, readHead: 0,
        sampleRate: sampleRate,
        channels: channels,
        capacityFloats: UInt32(dataFloatsPow2),
        layoutVersion: CaptureLayout.version
    )
    writeHeadFieldPtr = mapped
        .advanced(by: MemoryLayout<SharedHeader>.offset(of: \.writeHead)!)
        .assumingMemoryBound(to: UInt64.self)
    dataPtr = mapped.advanced(by: headerSize).bindMemory(to: Float.self, capacity: dataFloatsPow2)
    memset(dataPtr, 0, dataBytes)

    // 5. Create aggregate (tap-only) and IOProc
    let aggUID = UUID().uuidString
    let aggDesc: [String: Any] = [
        kAudioAggregateDeviceNameKey: "iQualize-Capture-Aggregate",
        kAudioAggregateDeviceUIDKey: aggUID,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [
            [
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
            ]
        ],
    ]
    caCheckExit(
        AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID),
        stage: .aggregateDevice, "Failed to create aggregate", exitCode: 30
    )

    // Wait for device alive
    var aliveAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    for _ in 1...30 {
        var alive: UInt32 = 0
        var sz = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(aggID, &aliveAddr, 0, nil, &sz, &alive)
        if alive != 0 { break }
        Thread.sleep(forTimeInterval: 0.1)
    }

    let ioBlock: AudioDeviceIOBlock = { _, inInputData, _, outOutputData, _ in
        guard let header = headerPtr, let data = dataPtr,
              let writeHeadField = writeHeadFieldPtr else { return }
        let mask = dataMask

        let inBufList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        // Plain load: this IOProc thread is the only writer of writeHead.
        var writeHead = header.pointee.writeHead

        for i in 0..<inBufList.count {
            guard let buf = inBufList[i].mData else { continue }
            let count = Int(inBufList[i].mDataByteSize) / MemoryLayout<Float>.size
            let src = buf.assumingMemoryBound(to: Float.self)
            for j in 0..<count {
                data[Int(writeHead & mask)] = src[j]
                writeHead &+= 1
            }
        }
        // Release-store pairs with the reader's acquire-load: the sample
        // stores above must be visible before the advanced head is.
        iq_store_release_u64(writeHeadField, writeHead)

        let outBufList = UnsafeMutableAudioBufferListPointer(outOutputData)
        for i in 0..<outBufList.count {
            if let d = outBufList[i].mData {
                memset(d, 0, Int(outBufList[i].mDataByteSize))
            }
        }
    }

    caCheckExit(
        AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil, ioBlock),
        stage: .ioProc, "Failed to create IOProc", exitCode: 31
    )
    caCheckExit(
        AudioDeviceStart(aggID, procID),
        stage: .ioProc, "Failed to start aggregate", exitCode: 32
    )
    os_log(.default, log: capLog, "aggregate started, about to handshake")

    // 6. Handshake to parent — use raw write(2) to avoid any Foundation
    //    FileHandle buffering quirks that may arise when our stdout is a pipe.
    let handshake: [String: Any] = [
        "shmPath": shmPath,
        "totalSize": shmTotalSize,
        "headerSize": headerSize,
        "sampleRate": sampleRate,
        "channels": Int(channels),
        "ringCapacityFloats": dataFloatsPow2,
        "layoutVersion": Int(CaptureLayout.version),
    ]
    let jsonData = try! JSONSerialization.data(withJSONObject: handshake, options: [])
    var lineData = jsonData
    lineData.append(0x0a)  // \n terminator
    let lineCount = lineData.count
    var bytesWritten = 0
    lineData.withUnsafeBytes { buf in
        var remaining = buf.count
        var p = buf.baseAddress!
        while remaining > 0 {
            let n = write(STDOUT_FILENO, p, remaining)
            if n <= 0 {
                os_log(.error, log: capLog,
                       "handshake write returned %{public}d errno=%{public}d",
                       n, errno)
                break
            }
            bytesWritten += n
            remaining -= n
            p = p.advanced(by: n)
        }
    }
    fsync(STDOUT_FILENO)
    os_log(.default, log: capLog,
           "handshake sent: %{public}d/%{public}d bytes  sr=%{public}.0f ch=%{public}u",
           bytesWritten, lineCount, sampleRate, channels)

    // 7. Read App Mixer routing lines from stdin on a background thread;
    //    EOF means the parent died or stopped us.
    let stdinThread = Thread {
        var splitter = CaptureLineSplitter()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(STDIN_FILENO, &buf, buf.count)
            if n <= 0 {
                cleanupOnce()
                exit(0)
            }
            for line in splitter.append(Data(buf[0..<n])) {
                guard let routing = CaptureProcessRouting.decodeLine(line) else {
                    os_log(.error, log: capLog, "ignoring unrecognized control line (%{public}d bytes)",
                           line.count)
                    continue
                }
                DispatchQueue.main.async {
                    processRouting = routing
                    applyProcessRouting()
                }
            }
        }
    }
    stdinThread.start()

    // 8. Watch for processes starting/stopping mic use (calls) and update the tap's
    //    exclusion list live (#131), and for newly-launched apps starting playback,
    //    refreshing the tap in place rather than restarting it (#140).
    //    dispatchMain() below services the main queue.
    knownProcessObjects = Set(processObjectList())
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
    timer.setEventHandler {
        pollMicUsers()
        pollNewOutputProcesses()
        // A routed PID can gain its process object after the app sent it
        // (the process had not touched Core Audio yet); re-resolve each tick.
        applyProcessRouting()
    }
    timer.resume()
    micPollTimer = timer

    // 9. App Mixer mute tap. Built only after the handshake: the capture tap
    //    above proved the audio-capture permission is granted, and a tap
    //    description update made while that permission was still pending hung
    //    coreaudiod in the spike. Routing lines queued on stdin are applied
    //    after this, since both run on the main queue.
    createMuteTap()
    applyProcessRouting()
}

// Dispatch-based signal handling. C signal handlers run in a context where
// only async-signal-safe functions are allowed; AudioDeviceStop and friends
// are not, so calling cleanup() directly from signal(2) trips Swift's
// dispatch isolation check (EXC_BREAKPOINT). Mask the signals via signal(SIG_IGN)
// so the default action doesn't terminate us, then handle them on a dispatch
// queue where we can call CoreAudio APIs safely.
signal(SIGTERM, SIG_IGN)
signal(SIGINT,  SIG_IGN)
signal(SIGHUP,  SIG_IGN)

let signalQueue = DispatchQueue(label: "codes.darius.iqualize.capture.signals")
let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
let sigInt  = DispatchSource.makeSignalSource(signal: SIGINT,  queue: signalQueue)
let sigHup  = DispatchSource.makeSignalSource(signal: SIGHUP,  queue: signalQueue)
for src in [sigTerm, sigInt, sigHup] {
    src.setEventHandler { cleanupOnce(); exit(0) }
    src.resume()
}

if #available(macOS 14.2, *) {
    run()
    dispatchMain()
} else {
    stderrLog("[capture] requires macOS 14.2+")
    failStartup(CaptureStartupFailure(stage: .environment, exitCode: 99))
}
