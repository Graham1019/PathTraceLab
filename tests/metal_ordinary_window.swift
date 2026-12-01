import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO

struct QAError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct OwnWindow {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let bounds: [String: Double]
    var spp: Int? {
        let parts = title.components(separatedBy: " · ")
        guard let token = parts.first(where: { $0.hasSuffix(" spp") }) else { return nil }
        return Int(token.dropLast(4))
    }
}

func windows(for child: Process) -> [OwnWindow] {
    guard child.isRunning else { return [] }
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    return rows.compactMap { row in
        guard let pid = row[kCGWindowOwnerPID as String] as? NSNumber, pid.int32Value == child.processIdentifier,
              let id = row[kCGWindowNumber as String] as? NSNumber, id.uint32Value != 0,
              let title = row[kCGWindowName as String] as? String,
              let bounds = row[kCGWindowBounds as String] as? [String: Double],
              (bounds["Width"] ?? 0) > 0, (bounds["Height"] ?? 0) > 0 else { return nil }
        return OwnWindow(id: id.uint32Value, pid: pid.int32Value, title: title, bounds: bounds)
    }
}

func isMain(_ w: OwnWindow) -> Bool { w.title.hasPrefix("PathTraceLab · Metal · ") }
func isPanel(_ w: OwnWindow) -> Bool { w.title == "Render Controls" }
func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

@discardableResult func waitForExit(_ process: Process, _ seconds: TimeInterval) -> Bool {
    let deadline = now() + seconds
    while process.isRunning && now() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    return !process.isRunning
}

// Every Process passed here was started by the helper. This last-resort signal path marks QA failed.
func boundedCleanup(_ child: Process) {
    guard child.isRunning else { return }
    child.terminate()
    if !waitForExit(child, 1.5) && child.isRunning {
        _ = Darwin.kill(child.processIdentifier, SIGKILL)
        _ = waitForExit(child, 1.5)
    }
}

func capture(_ child: Process, _ candidate: OwnWindow, _ file: URL) throws -> [String: Any] {
    guard let w = windows(for: child).first(where: { $0.id == candidate.id && (isMain($0) || isPanel($0)) }) else {
        throw QAError("Window is no longer onscreen or owned by the launched viewer")
    }
    let command = Process()
    command.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    command.arguments = ["-x", "-o", "-a", "-l" + String(w.id), file.path]
    command.standardOutput = FileHandle.standardError
    try command.run()
    guard waitForExit(command, 5) else {
        boundedCleanup(command)
        throw QAError("Own-window screencapture timed out")
    }
    guard command.terminationStatus == 0,
          let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(source, 0, nil),
          img.width > 0 && img.height > 0 else { throw QAError("Could not read the captured PNG") }
    var row: [String: Any] = ["window_id": w.id, "owner_pid": w.pid, "title_before_capture": w.title,
                              "bounds_points": w.bounds, "png": file.path, "png_width": img.width, "png_height": img.height,
                              "capture_exit": command.terminationStatus]
    if let n = w.spp { row["spp_before_capture"] = n }
    if let after = windows(for: child).first(where: { $0.id == w.id }) { row["title_after_capture"] = after.title }
    return row
}

func axValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func pressMainClose(for child: Process) -> Bool {
    guard child.isRunning, AXIsProcessTrusted() else { return false }
    let app = AXUIElementCreateApplication(child.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    guard let owned = axValue(app, kAXWindowsAttribute as String) as? [AXUIElement] else { return false }
    for window in owned {
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(window, &ownerPID) == .success, ownerPID == child.processIdentifier,
              let title = axValue(window, kAXTitleAttribute as String) as? String,
              title.hasPrefix("PathTraceLab · Metal · "),
              let button = axValue(window, kAXCloseButtonAttribute as String),
              CFGetTypeID(button) == AXUIElementGetTypeID(),
              child.isRunning else { continue }
        return AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
    }
    return false
}

func run(_ executable: URL, _ destination: URL) -> ([String: Any], Bool) {
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let mainPNG = destination.appendingPathComponent("ordinary-main.png")
    let panelPNG = destination.appendingPathComponent("ordinary-controls.png")
    var report: [String: Any] = ["viewer": executable.path, "viewer_arguments": [String](), "cwd": cwd.path,
                                 "scope": "Own-PID one-window captures; child windows and shadows excluded",
                                 "capture_command_flags": ["-x", "-o", "-a", "-l<owned-window-id>"]]
    let child = Process()
    var started = false
    var problems = [String]()
    var acquired = false
    do {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: mainPNG.path),
              !FileManager.default.fileExists(atPath: panelPNG.path) else { throw QAError("PNG output already exists") }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw QAError("Invalid viewer executable") }
        guard CGPreflightScreenCaptureAccess() else { throw QAError("Screen Recording preflight denied; permission was not requested") }
        child.executableURL = executable
        child.currentDirectoryURL = cwd
        child.arguments = []
        child.standardOutput = FileHandle.standardError
        try child.run()
        started = true
        report["viewer_pid"] = child.processIdentifier
        let begin = now()
        let end = begin + 20
        var main: OwnWindow?, panel: OwnWindow?
        repeat {
            let owned = windows(for: child)
            main = owned.first(where: isMain)
            panel = owned.first(where: isPanel)
            if let m = main, panel != nil, (m.spp ?? 0) >= 96 { break }
            if !child.isRunning { break }
            Thread.sleep(forTimeInterval: 0.15)
        } while now() < end
        report["wait_for_samples_seconds"] = now() - begin
        guard let m = main, let p = panel, let samples = m.spp, samples > 0 else {
            throw QAError("Expected an onscreen progressive main window with samples and its own Render Controls")
        }
        report["spp_goal_reached"] = samples >= 96
        report["main"] = try capture(child, m, mainPNG)
        report["controls"] = try capture(child, p, panelPNG)
        acquired = true
    } catch { problems.append(String(describing: error)) }
    if started {
        let trusted = AXIsProcessTrusted()
        report["accessibility_trusted"] = trusted
        var close = [String]()
        if child.isRunning && trusted && pressMainClose(for: child) {
            close.append("AXPress own main window close button")
            _ = waitForExit(child, 4)
        }
        if child.isRunning {
            let app = NSRunningApplication(processIdentifier: child.processIdentifier)
            let sent = app?.terminate() ?? false
            close.append("NSRunningApplication.terminate sent=" + String(sent))
            if sent { _ = waitForExit(child, 4) }
        }
        if child.isRunning {
            problems.append("Viewer did not quit normally; bounded cleanup targeted its Process")
            close.append("own Process cleanup")
            boundedCleanup(child)
        }
        report["quit_actions"] = close
        report["viewer_exited"] = !child.isRunning
        if child.isRunning { problems.append("Owned viewer still running after cleanup deadline") }
        else {
            report["viewer_exit_status"] = child.terminationStatus
            let normal = child.terminationReason == .exit
            report["viewer_exit_reason"] = normal ? "exit" : "signal"
            if !normal || child.terminationStatus != 0 { problems.append("Viewer exit was abnormal") }
        }
    }
    let passed = acquired && problems.isEmpty
    report["passed"] = passed
    report["errors"] = problems
    return (report, passed)
}

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: ptlab-ordinary-window VIEWER_EXECUTABLE EVIDENCE_DIR\n".utf8))
    exit(2)
}
let exe = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).standardizedFileURL
let jsonPath = out.appendingPathComponent("ordinary-window.json")
guard !FileManager.default.fileExists(atPath: jsonPath.path) else {
    FileHandle.standardError.write(Data("ordinary-window.json already exists\n".utf8))
    exit(2)
}
let (report, passed) = run(exe, out)
do {
    var data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    data.append(0x0a)
    FileHandle.standardOutput.write(data)
    try data.write(to: jsonPath, options: [.withoutOverwriting])
    exit(passed ? 0 : 1)
} catch {
    FileHandle.standardError.write(Data((String(describing: error) + "\n").utf8))
    exit(1)
}
