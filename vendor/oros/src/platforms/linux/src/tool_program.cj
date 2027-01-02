package oros_linux

@When[orosProcess == "enabled"]
import oros.env.{Args, Environment}
@When[orosProcess == "enabled"]
import oros.io.{IOException, IOErrorKind, IOOptions}
@When[orosProcess == "enabled"]
import oros.process.{ProcessCommand, ProcessLaunchError, ToolProgram, ToolResult}
@When[orosProcess == "enabled"]
import oros.path.Path
@When[orosProcess == "enabled"]
import oros.time.Clock

// Validate the complete argument and environment snapshot even when PATH is absent.
@When[orosProcess == "enabled"]
class ToolCommands {
    private let args: Args
    private let base: ?Path
    private let environment: Environment

    init(program: ToolProgram, environment: Environment) {
        this.environment = environment
        match (program) {
            case ToolProgram.Absolute(values) =>
                args = Args(values.program, values.toArray())
                base = None
            case ToolProgram.SearchPath(values, directory) =>
                if (values.program.contains("/") || !directory.startsWith("/")) {
                    throw IllegalArgumentException("Search requires a bare name and an absolute base")
                }
                args = Args(values.program, values.toArray())
                base = Some(Path(directory))
        }
        _ = ProcessCommand(base ?? Path(args.program), args, environment: environment)
    }

    func launch(capacity: Int64, clock: Clock, options: IOOptions,
        attempt: (ProcessCommand, ToolControl) -> ToolResult): ToolResult {
        let root = match (base) {
            case None => return attempt(ProcessCommand(Path(args.program), args, environment: environment),
                ToolControl(options, clock))
            case Some(directory) => directory
        }
        let path = environment.get("PATH") ?? throw ProcessLaunchError(0, 2)
        var start: Int64 = 0
        var failure: Int32 = 2
        for (end in 0..=path.size) {
            if (end < path.size && path[end] != b':') { continue }
            options.checkActive(clock)
            let prefix = if (end > start && path[start] == b'/') { 0 } else { root.toString().size }
            if (prefix + (end - start) + args.program.size > capacity) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
            let executable = root.join(Path(path[start..end])).join(Path(args.program))
            let command = ProcessCommand(executable, args, environment: environment)
            let control = ToolControl(options, clock)
            try { return attempt(command, control) } catch (error: ProcessLaunchError) {
                if (!control.failedLaunch(error)) { throw error }
                match (error.nativeStatus) {
                    case 13 => failure = 13
                    case 2 | 20 => ()
                    case _ => throw error
                }
            }
            start = end + 1
        }
        throw ProcessLaunchError(0, failure)
    }
}
