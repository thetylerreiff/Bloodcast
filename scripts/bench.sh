#!/usr/bin/env bash
# Reproducible macOS resource & launch benchmark: Bloodcast vs Raycast.
# Measures on-disk bundle/binary footprint, cold launch to first visible window (median of 5 runs),
# settled RSS, macOS physical footprint (`footprint`), process/thread counts, and idle CPU%.
#
#   scripts/bench.sh [path/to/Bloodcast.app] [path/to/Raycast.app]
set -euo pipefail

cd "$(dirname "$0")/.."
BLOODCAST_APP="${1:-$PWD/build/release/Bloodcast.app}"
RAYCAST_APP="${2:-/Applications/Raycast.app}"

if [[ ! -d "$BLOODCAST_APP" ]]; then
  echo "error: $BLOODCAST_APP not found; run scripts/bundle.sh release first" >&2
  exit 1
fi

echo "=== Host ==="
echo "Chip: $(sysctl -n machdep.cpu.brand_string)"
echo "OS:   macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "RAM:  $(sysctl -n hw.memsize | awk '{printf "%.0f GB", $1/1024/1024/1024}')"
echo ""

BLOODCAST_APP="$BLOODCAST_APP" RAYCAST_APP="$RAYCAST_APP" swift - <<'SWIFT'
import Foundation
import CoreGraphics

let bloodcastApp = ProcessInfo.processInfo.environment["BLOODCAST_APP"]!
let raycastApp = ProcessInfo.processInfo.environment["RAYCAST_APP"]!

func shell(_ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: args[0])
    p.arguments = Array(args.dropFirst())
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return String(data: data, encoding: .utf8) ?? ""
}

func killApp(_ procName: String) {
    _ = shell(["/usr/bin/pkill", "-x", procName])
    for _ in 0..<40 {
        let out = shell(["/usr/bin/pgrep", "-x", procName]).trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty { break }
        usleep(50_000)
    }
    usleep(350_000)
}

func hasVisibleWindow(pid: Int32, minWidth: Double = 200.0) -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return false
    }
    for w in list {
        if let ownerPid = w[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid {
            if let bounds = w[kCGWindowBounds as String] as? [String: Any],
               let width = bounds["Width"] as? Double,
               let height = bounds["Height"] as? Double {
                if width >= minWidth && height >= 40.0 { return true }
            }
        }
    }
    return false
}

func bundleStats(appPath: String, exeName: String) {
    let duOut = shell(["/usr/bin/du", "-sk", appPath])
    let duKB = Double(duOut.split(separator: "\t").first?.trimmingCharacters(in: .whitespaces) ?? "0") ?? 0
    let exePath = "\(appPath)/Contents/MacOS/\(exeName)"
    let attrs = (try? FileManager.default.attributesOfItem(atPath: exePath)) ?? [:]
    let exeBytes = (attrs[.size] as? NSNumber)?.doubleValue ?? 0
    let dylibs = max(0, shell(["/usr/bin/otool", "-L", exePath]).split(separator: "\n").count - 1)
    let fwDir = "\(appPath)/Contents/Frameworks"
    let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: fwDir).count) ?? 0
    let ver = shell(["/usr/bin/plutil", "-extract", "CFBundleShortVersionString", "raw", "\(appPath)/Contents/Info.plist"])
        .trimmingCharacters(in: .whitespacesAndNewlines)
    var files = 0
    if let enumerator = FileManager.default.enumerator(atPath: appPath) {
        for case let item as String in enumerator {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: "\(appPath)/\(item)", isDirectory: &isDir), !isDir.boolValue {
                files += 1
            }
        }
    }
    print(String(format: "  Bundle (%@ v%@): %.2f MB on disk | %.2f MB binary | %d files | %d dylibs | %d frameworks",
                 exeName, ver, duKB / 1024.0, exeBytes / (1024.0 * 1024.0), files, dylibs, frameworks))
}

func allPids(matching pattern: String) -> [Int32] {
    let out = shell(["/usr/bin/pgrep", "-f", pattern])
    var pids: [Int32] = []
    for line in out.split(separator: "\n") {
        if let p = Int32(line.trimmingCharacters(in: .whitespaces)), p != getpid() {
            pids.append(p)
        }
    }
    return pids
}

func measureResources(pids: [Int32]) -> (footprintMB: Double, rssMB: Double, threads: Int) {
    var totalFP = 0.0
    var totalRssKB = 0.0
    var totalThreads = 0
    for pid in pids {
        if let kb = Double(shell(["/bin/ps", "-o", "rss=", "-p", "\(pid)"]).trimmingCharacters(in: .whitespacesAndNewlines)) {
            totalRssKB += kb
        }
        let fpOut = shell(["/usr/bin/footprint", "-p", "\(pid)"])
        for line in fpOut.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("phys_footprint:") {
                let parts = s.replacingOccurrences(of: "phys_footprint:", with: "").trimmingCharacters(in: .whitespaces).split(separator: " ")
                if parts.count >= 2, let val = Double(parts[0]) {
                    let u = parts[1].uppercased()
                    if u.hasPrefix("GB") { totalFP += val * 1024.0 }
                    else if u.hasPrefix("MB") { totalFP += val }
                    else if u.hasPrefix("KB") { totalFP += val / 1024.0 }
                    else { totalFP += val / (1024.0 * 1024.0) }
                }
                break
            }
        }
        let thLines = shell(["/bin/ps", "-M", "-p", "\(pid)"]).split(separator: "\n").count
        if thLines > 1 { totalThreads += (thLines - 1) }
    }
    return (totalFP, totalRssKB / 1024.0, totalThreads)
}

func measureCPUSeconds(pids: [Int32]) -> Double {
    var total = 0.0
    for pid in pids {
        let out = shell(["/bin/ps", "-o", "cputime=", "-p", "\(pid)"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = out.split(separator: ":")
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            total += m * 60.0 + s
        } else if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            total += h * 3600.0 + m * 60.0 + s
        }
    }
    return total
}

func benchApp(name: String, appPath: String, procName: String, matchPattern: String, summonWithOpen: Bool) {
    print("=== \(name) ===")
    bundleStats(appPath: appPath, exeName: procName)
    var launchTimes: [Double] = []
    var footprintMB = 0.0
    var rssMB = 0.0
    var threads = 0
    var procs = 0
    var idleCpuPct = 0.0

    // Warm one throwaway launch so macOS Gatekeeper/dyld cache state is fair across apps
    killApp(procName)
    let warm = Process()
    warm.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    warm.arguments = ["-a", appPath]
    try? warm.run()
    warm.waitUntilExit()
    sleep(2)
    killApp(procName)

    for run in 1...5 {
        killApp(procName)
        let t0 = CFAbsoluteTimeGetCurrent()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", appPath]
        try! p.run()
        p.waitUntilExit()

        var pid: Int32 = 0
        var appearedMs = -1.0
        let deadline = t0 + 8.0
        var sentSecond = false
        while CFAbsoluteTimeGetCurrent() < deadline {
            if pid == 0 {
                let ps = shell(["/usr/bin/pgrep", "-x", procName]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let first = ps.split(separator: "\n").first, let parsed = Int32(first) { pid = parsed }
            }
            if pid > 0 {
                if hasVisibleWindow(pid: pid) {
                    appearedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    break
                }
                if summonWithOpen && !sentSecond && (CFAbsoluteTimeGetCurrent() - t0) > 0.15 {
                    sentSecond = true
                    let p2 = Process()
                    p2.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    p2.arguments = ["-a", appPath]
                    try? p2.run()
                }
            }
            usleep(4_000)
        }
        print(String(format: "  Run %d: first_window=%.1f ms", run, appearedMs))
        if appearedMs > 0 { launchTimes.append(appearedMs) }

        if run == 5 && pid > 0 {
            sleep(4)
            let pids = allPids(matching: matchPattern)
            let c0 = measureCPUSeconds(pids: pids)
            let w0 = CFAbsoluteTimeGetCurrent()
            sleep(5)
            let c1 = measureCPUSeconds(pids: pids)
            let dt = CFAbsoluteTimeGetCurrent() - w0
            idleCpuPct = max(0.0, (c1 - c0) / dt * 100.0)
            let r = measureResources(pids: pids)
            footprintMB = r.footprintMB
            rssMB = r.rssMB
            threads = r.threads
            procs = pids.count
        }
    }
    killApp(procName)
    let sorted = launchTimes.sorted()
    let median = sorted.isEmpty ? -1.0 : sorted[sorted.count / 2]
    let best = sorted.first ?? -1.0
    print(String(format: "  RESULT %@: median_launch=%.1f ms (best=%.1f ms) | rss=%.1f MB | footprint=%.1f MB | procs=%d | threads=%d | idle_cpu=%.2f%%\n",
                 name, median, best, rssMB, footprintMB, procs, threads, idleCpuPct))
}

benchApp(name: "Bloodcast", appPath: bloodcastApp, procName: "Bloodcast",
         matchPattern: "Bloodcast.app/Contents/MacOS/Bloodcast", summonWithOpen: false)
if FileManager.default.fileExists(atPath: raycastApp) {
    benchApp(name: "Raycast", appPath: raycastApp, procName: "Raycast",
             matchPattern: "Raycast.app/Contents/", summonWithOpen: true)
}
SWIFT
