import ChkCore
import ChkInferenceXPC
import Foundation

// chk-inference: the bundled XPC service that hosts stage A (docs/PLAN.md §2.3). It loads the model lazily from
// its own Resources/diacritics and exits after the idle timeout the app configured.

let bundled = Bundle.main.resourceURL?.appendingPathComponent("diacritics")
let hasBundled = bundled.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("diacritics.json").path) } ?? false
let engine = InProcessEngine(modelDirectory: hasBundled ? bundled : nil)  // else the development lookup
let idle = IdleMonitor(idleSeconds: InferenceService.defaultIdleSeconds) { exit(0) }
idle.startTimer()
let delegate = InferenceListenerDelegate(service: InferenceService(engine: engine, idle: idle))
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
