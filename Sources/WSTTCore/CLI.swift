import Foundation

public enum ComputePolicy: String, Sendable {
    case ane
    case gpu
    case cpu
    case all

    public var explanation: String {
        switch self {
        case .ane: "CPU and Neural Engine are eligible; GPU is excluded"
        case .gpu: "CPU and GPU are eligible; Neural Engine is excluded"
        case .cpu: "only CPU is eligible"
        case .all: "Core ML may choose CPU, GPU, or Neural Engine"
        }
    }
}

public struct OutputOptions: Equatable, Sendable {
    // 🧑 “Results should be placed into the clipboard by default”
    public var copyToClipboard = true
    public var outputPath: String?

    public init(copyToClipboard: Bool = true, outputPath: String? = nil) {
        self.copyToClipboard = copyToClipboard
        self.outputPath = outputPath
    }
}

public struct ModelOptions: Equatable, Sendable {
    public var variant = Qwen3Variant.large
    public var language: String?
    public var compute = ComputePolicy.ane
    // 🧑 "dilation should only be. Turned on when. Explicitly said so."
    public var diarize = false
}

public struct TranscribeOptions: Equatable, Sendable {
    public let paths: [String]
    /// Other work on the server goes first at every step; stopping this command stops the decode.
    public let background: Bool
    public let model: ModelOptions
    public let output: OutputOptions
    public var diarize: Bool { model.diarize }
    public var compute: ComputePolicy { model.compute }
}

public struct RecordOptions: Equatable, Sendable {
    public let inputPath: String?
    public let inputSpeed: Double
    public let model: ModelOptions
    public let output: OutputOptions
    public let keywords: KeywordOptions
    /// Neighbouring segments are heard again as one recording and printed as `join:` lines.
    public let join: Bool
    /// The spotted words that wake the model, which rests until then; nil: it never rests.
    public let standby: [String]?
    /// The microphone's name, "" for the default input; nil: the default input, and the device in use is not printed.
    public let device: String?
    /// A named pipe that gets the take's sound.
    public let audioTo: String?
    /// The large model is neither loaded nor used: only spotted words, speech lines and the pipe.
    public let noModel: Bool
    public var diarize: Bool { model.diarize }
    public var compute: ComputePolicy { model.compute }
}

public struct ServeOptions: Equatable, Sendable {
    public let model: ModelOptions
    public let output: OutputOptions
    /// Loads the large model when something first needs it, not at the start.
    public let loadsModelLater: Bool

    public init(model: ModelOptions, output: OutputOptions, loadsModelLater: Bool = false) {
        self.loadsModelLater = loadsModelLater
        self.model = model
        self.output = output
    }
}

public enum ControlVerb: String, Sendable {
    case toggle, start, stop, status, quit

}

public enum Command: Equatable, Sendable {
    case help
    case doctor
    case setup(ModelOptions)
    case serve(ServeOptions)
    case control(ControlVerb)
    case transcribe(TranscribeOptions)
    case record(RecordOptions)
    case live(ModelOptions)
    case profileModels(paths: [String], compute: ComputePolicy)
}

public enum CLIError: Error, LocalizedError, Equatable {
    case missingCommand
    case missingValue(String)
    case missingInput(String)
    case unknownCommand(String)
    case unknownOption(String)
    case invalidCompute(String)
    case invalidValue(String, String)

    public var errorDescription: String? {
        switch self {
        case .missingCommand: "missing command"
        case .missingValue(let option): "missing value for \(option)"
        case .missingInput(let command): "\(command) needs at least one input path"
        case .unknownCommand(let command): "unknown command: \(command)"
        case .unknownOption(let option): "unknown option: \(option)"
        case .invalidCompute(let value): "invalid compute policy \(value); use ane, gpu, cpu, or all"
        case .invalidValue(let option, let value): "invalid value \(value) for \(option)"
        }
    }
}

public enum CLIParser {
    public static func parse(_ arguments: [String]) throws -> Command {
        guard let name = arguments.first else { throw CLIError.missingCommand }
        let rest = Array(arguments.dropFirst())
        switch name {
        case "help", "--help", "-h": return .help
        case "doctor":
            guard rest.isEmpty else { throw CLIError.unknownOption(rest[0]) }
            return .doctor
        case "setup":
            let parsed = try parseShared(rest, allowsDiarization: true, allowsInput: false)
            guard parsed.paths.isEmpty else { throw CLIError.unknownOption(parsed.paths[0]) }
            return .setup(parsed.model)
        case "serve":
            let parsed = try parseShared(rest.filter { $0 != "--no-model" }, allowsDiarization: true, allowsInput: false)
            guard parsed.paths.isEmpty else { throw CLIError.unknownOption(parsed.paths[0]) }
            return .serve(ServeOptions(model: parsed.model, output: parsed.output, loadsModelLater: rest.contains("--no-model")))
        case "toggle", "start", "stop", "status", "quit":
            guard rest.isEmpty else { throw CLIError.unknownOption(rest[0]) }
            return .control(ControlVerb(rawValue: name)!)
        case "transcribe":
            let parsed = try parseShared(rest, allowsDiarization: true, allowsInput: false)
            // No files: live transcript of the microphone in this terminal.
            if parsed.paths.isEmpty {
                guard !parsed.background else { throw CLIError.missingInput("transcribe --background") }
                return .live(parsed.model)
            }
            return .transcribe(
                TranscribeOptions(
                    paths: parsed.paths,
                    background: parsed.background,
                    model: parsed.model,
                    output: parsed.output
                ))
        case "record":
            let parsed = try parseShared(rest.filter { $0 != "--no-model" }, allowsDiarization: true, allowsInput: true)
            guard parsed.paths.isEmpty else { throw CLIError.unknownOption(parsed.paths[0]) }
            let noModel = rest.contains("--no-model")
            if noModel, parsed.standby != nil || parsed.join || parsed.model.diarize {
                throw CLIError.invalidValue("--no-model", "with --standby, --join or --diarize")
            }
            return .record(
                RecordOptions(
                    inputPath: parsed.inputPath,
                    inputSpeed: parsed.speed,
                    model: parsed.model,
                    output: parsed.output,
                    keywords: parsed.keywords,
                    join: parsed.join,
                    standby: parsed.standby,
                    device: parsed.device,
                    audioTo: parsed.audioTo,
                    noModel: noModel
                ))
        case "profile-model":
            let parsed = try parseShared(rest, allowsDiarization: false, allowsInput: false)
            guard !parsed.paths.isEmpty else { throw CLIError.missingInput(name) }
            guard parsed.output == OutputOptions() else {
                throw CLIError.unknownOption("output option")
            }
            return .profileModels(paths: parsed.paths, compute: parsed.model.compute)
        default: throw CLIError.unknownCommand(name)
        }
    }

    private static func parseShared(
        _ arguments: [String],
        allowsDiarization: Bool,
        allowsInput: Bool
    ) throws -> (
        paths: [String], inputPath: String?, speed: Double,
        model: ModelOptions, output: OutputOptions, keywords: KeywordOptions, join: Bool, background: Bool, standby: [String]?, device: String?, audioTo: String?
    ) {
        var paths: [String] = []
        var inputPath: String?
        var speed = 1.0
        var model = ModelOptions()
        var output = OutputOptions()
        var keywords = KeywordOptions()
        var join = false
        var background = false
        var standby: [String]?
        var device: String?
        var audioTo: String?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--diarize" where allowsDiarization:
                model.diarize = true
            case "--model":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = Qwen3Variant(rawValue: arguments[index]) else {
                    throw CLIError.invalidValue(argument, arguments[index])
                }
                model.variant = value
            case "--language":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                model.language = arguments[index]
            case "--input-speed" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = Double(arguments[index]), value > 0 else {
                    throw CLIError.invalidValue(argument, arguments[index])
                }
                speed = value
            case "--input" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                inputPath = arguments[index]
            case "--background" where !allowsInput && allowsDiarization:
                background = true
            case "--join" where allowsInput:
                join = true
            case "--standby" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                let words = arguments[index].split(separator: ",").map(String.init)
                guard !words.isEmpty else { throw CLIError.invalidValue(argument, arguments[index]) }
                standby = words
            case "--device" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                device = arguments[index] == "default" ? "" : arguments[index]
            case "--audio-to" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                audioTo = arguments[index]
            case "--no-kws" where allowsInput:
                keywords.enabled = false
            case "--keywords" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                keywords.keywordsPath = arguments[index]
            case "--kws-threshold" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = Float(arguments[index]), value > 0, value < 1 else {
                    throw CLIError.invalidValue(argument, arguments[index])
                }
                keywords.threshold = value
            case "--no-clipboard":
                output.copyToClipboard = false
            case "--output", "-o":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                output.outputPath = arguments[index]
            case "--compute":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = ComputePolicy(rawValue: arguments[index]) else {
                    throw CLIError.invalidCompute(arguments[index])
                }
                model.compute = value
            case let value where value.hasPrefix("-"):
                throw CLIError.unknownOption(value)
            default:
                paths.append(argument)
            }
            index += 1
        }
        if let standby, !keywords.enabled { throw CLIError.invalidValue("--standby", "\(standby.joined(separator: ",")) with --no-kws") }
        return (paths, inputPath, speed, model, output, keywords, join, background, standby, device, audioTo)
    }
}

public let usage = """
wstt — on-device Qwen3-ASR speech-to-text for Apple Silicon

usage:
  wstt setup [--model 1.7b|0.6b]      download and verify models, warm the Neural Engine cache
  wstt serve [--diarize] [--no-clipboard]   keep models warm and wait for toggle commands; --no-model: load them at first use
  wstt toggle                        start recording; run again to stop, transcribe, and copy
  wstt start | stop                  start or stop recording explicitly
  wstt status                        report whether `serve` is idle or recording
  wstt quit                          exit the background `serve` (it also exits after 10 min idle)
  wstt transcribe                    live transcript in this terminal (--diarize: per speaker):
                                        space pauses, c copies text since the last copy, a copies all, q quits
  wstt record [--input FILE] [--diarize]    one take in this terminal; Control-C finishes
              [--join]                      also print `join: FIRST LAST TEXT`: segments heard again as one
         while recording, an on-device spotter prints `kws: WORD t=SECONDS` lines on stderr for the words
         ATTENTION, POTATO, TOMATO, TORNADO: --no-kws, --keywords FILE (default ~/.config/wstt/keywords.txt),
         --kws-threshold 0.25. FILE lines are `▁AT T ENT ION [:boost] [#threshold] @TAG` (BPE pieces)
              [--standby WORD,...]          only the spotter runs until it hears a WORD: `mode: live SECONDS`; the lines
                                        `live` and `standby SECONDS` on stdin switch too; `done: SECONDS`: all speech before it
                                        is in the text printed so far (see README)
              [--no-model]                  never load or use the large model: no text, only `kws:` and `speech:` lines, --audio-to and --device
              [--device NAME|default]       record from this microphone while it is connected, else the default input;
                                        prints `mic: NAME SECONDS` at the start and at each change
              [--audio-to PIPE]             also write the sound to this named pipe: 16 kHz mono s16le; the take never waits for it
  wstt transcribe FILE... [--diarize]
  wstt transcribe FILE --background         up to 30 s of audio nobody waits for: other work goes first (MLX only)
  wstt profile-model MODEL.mlmodelc... [--compute ane|gpu|cpu|all]
  wstt doctor

options: --model 1.7b|0.6b  --language CODE (default: detect)  --compute ane|gpu|cpu|all
         --no-clipboard  -o PATH  --input-speed N (record --input pacing, default 1)

Bind `wstt toggle` to a key with any hotkey tool (Shortcuts, skhd, Raycast, Hammerspoon,
BetterTouchTool). The first `toggle` starts `serve` in the background if it is not running.
Compute `ane` means the audio encoder may use CPU and Neural Engine and the decoder CPU and GPU.
That is a configuration, not proof of placement: use `profile-model` and `powermetrics`.

Cost: heavy on memory and, while somebody speaks, on the GPU. One `serve` does the work of all commands and frees it all when it exits.
  memory   about 2.5 GB, up to 4.1 GB at times (--diarize: 3.9 GB in use); --model 0.6b: 1.1 GB, up to 2.4 GB [virtual Mac]
  GPU      13% of the time while nobody speaks, roughly a third while somebody speaks [M3]
  CPU      about a third of one core while listening [M3]; 0% with no take running
  standby  record --standby runs only small CPU models, about 6% of one core without a microphone; the large model stays in memory [virtual Mac]
  no model record --no-model: under 100 MB, no GPU, about 13% of one core with the microphone and echo cancellation [virtual Mac, v0.12.18];
           a large model that another command loaded leaves memory 10 min after its last use
  disk     about 3 GB for models, downloaded once
[M3]: v0.12.14, real use, a short sample for speech. [virtual Mac]: v0.12.17 on GitHub's Mac, sound from a file.
`status`, `stop` and `quit` take very little.
"""
