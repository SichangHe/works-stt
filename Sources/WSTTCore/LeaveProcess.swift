import Foundation

/// Ends the process without C++ static destructors: MLX's Metal state is torn down in them while its worker thread may still run, which
/// crashed at exit. Use it instead of `exit` wherever a model may be loaded or loading.
public func leaveProcess(_ code: Int32) -> Never {
    fflush(stdout)
    _exit(code)
}
