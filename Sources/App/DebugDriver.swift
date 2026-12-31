import AppKit
import FloatPanel
import TerminalSurface

/// Developer aids, only active with explicit command line flags:
///   --scale-test        break the focused pane's layer scale, then post a screen-parameters change
///   --paste-test        ⌘V/⌘A/⌘X into a text field and ⌘V into the focused pane (clipboard restored)
///   --paste-files-test F ⌘V with file F on the clipboard, then with a picture (clipboard restored)
///   --activity-bench    time three loads of the activity list (counts and times only)
///   --drop-test A:B     drop files A and B on the focused pane (a remote pane uploads them)
///   --update-button V   show the update button for version V
///   --screenshot PATH   after the panel was shown, save a PNG of the panel window and quit
///   --type TEXT         type TEXT (ASCII; `\r` is Return) through synthesized key events
/// Neither flag is used in normal operation. Terminal content is never logged.
@MainActor
enum DebugDriver {
    private static let keyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "\r": 36, "l": 37,
        "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49,
    ]

    static func value(after flag: String) -> String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    static func type(_ text: String, into view: TerminalView, window: NSWindow) {
        for character in text {
            let lower = Character(character.lowercased())
            let string = String(character)
            guard let code = keyCodes[lower] else {
                // Non-ASCII (e.g. Polish letters): what right Option + a letter produces.
                if let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .option,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: string, charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0) {
                    view.keyDown(with: event)
                }
                continue
            }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: character.isUppercase ? .shift : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: string, charactersIgnoringModifiers: string.lowercased(), isARepeat: false, keyCode: code) {
                    if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
                }
            }
        }
    }

    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    static func residentMegabytes() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }

    /// N6/N8/N9 numbers: CPU while hidden, time to show, resident memory.
    static func measure(panel: FloatPanel, done: @escaping @MainActor () -> Void) {
        let hiddenStart = (cpuSeconds(), Date())
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            MainActor.assumeIsolated {
                let cpu = cpuSeconds() - hiddenStart.0
                let wall = Date().timeIntervalSince(hiddenStart.1)
                print(String(format: "N8 hidden: cpu %.3f s over %.1f s = %.2f%%, rss %.0f MB", cpu, wall, 100 * cpu / wall, residentMegabytes()))
                var samples: [Double] = []
                @MainActor func round(_ left: Int) {
                    if left == 0 {
                        samples.sort()
                        print(String(format: "N6 show (toggle to first display pass): n=%d median %.1f ms, max %.1f ms",
                                     samples.count, samples[samples.count / 2], samples.last!))
                        print(String(format: "N9 visible: rss %.0f MB", residentMegabytes()))
                        done()
                        return
                    }
                    let start = DispatchTime.now().uptimeNanoseconds
                    panel.show()
                    panel.displayIfNeeded()
                    CATransaction.flush()
                    samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        MainActor.assumeIsolated {
                            panel.hide()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MainActor.assumeIsolated { round(left - 1) } }
                        }
                    }
                }
                round(10)
            }
        }
    }

    static func screenshot(of window: NSWindow, to path: String) -> Bool {
        // CGWindowListCreateImage is marked unavailable for compilation but still works for a
        // process's own windows (no Screen Recording permission needed); resolve it at runtime.
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return false }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        // optionIncludingWindow = 1 << 3, boundsIgnoreFraming | bestResolution = (1 << 0) | (1 << 3)
        let rep: NSBitmapImageRep
        if let image = capture(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue() {
            rep = NSBitmapImageRep(cgImage: image)
        } else {
            // No window server image (e.g. a locked screen): draw the views instead (no Metal terminal content).
            guard let view = window.contentView, let cached = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
            view.cacheDisplay(in: view.bounds, to: cached)
            rep = cached
        }
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }
}
