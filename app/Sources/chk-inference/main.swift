import ChkCore
import ChkGrammar
import ChkInferenceXPC
import Foundation

// chk-inference: the bundled XPC service that hosts stage A (docs/PLAN.md §2.3). It loads the model lazily from
// its own Resources/diacritics and exits after the idle timeout the app configured. Stage B (MLX) loads the model
// from ~/Library/Application Support/chk/models/grammar on the first grammar request.

let bundled = Bundle.main.resourceURL?.appendingPathComponent("diacritics")
let hasBundled = bundled.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("diacritics.json").path) } ?? false
// The grammar model is not loaded before the first grammar request (⌃⌥D never loads it).
let engine = InProcessEngine(modelDirectory: hasBundled ? bundled : nil, grammar: MLXGrammarEngine.standard())  // else the development lookup
let idle = IdleMonitor(idleSeconds: InferenceService.defaultIdleSeconds) { exit(0) }
idle.startTimer()
let delegate = InferenceListenerDelegate(service: InferenceService(engine: engine, idle: idle))
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
