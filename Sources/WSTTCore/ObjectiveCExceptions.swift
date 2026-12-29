import CatchException

/// Runs `body`, an audio engine call, and turns an Objective-C exception into an error, so that the caller can open the microphone again.
/// Keep `body` to the one call: the exception skips the clean-up of Swift code between.
func catchingExceptions<T>(_ body: () throws -> T) throws -> T {
    var result: Result<T, Error>?
    if let reason = WSTTCatchException({ result = Result(catching: body) }) {
        throw RecorderError.noInput("macOS refused an audio call (\(reason))")
    }
    return try result!.get()
}
