package agent_host_runtime

import agent_domain.*
import std.collection.*
import std.env.*
import std.fs.*

// Fixed HTTP worker runs with a short, sandbox-owned HOME. Neither this
// literal env assignment nor the executable is package-controlled. The
// original sandbox, network policy, CA bundle, limits and secrets stay intact.
public func hostDefaultHttpWorkerExecutable(): String {
    match (getVariable("AXYNDRA_HTTP_WORKER")) {
        case Some(value) => value.trimAscii()
        case None =>
            let candidates = ArrayList<String>()
            match (getVariable("AXYNDRA_NETWORK_BRIDGE")) {
                case Some(value) =>
                    let trimmed = value.trimAscii()
                    if (trimmed != "") {
                        candidates.add(Path(trimmed).parent.join("http-worker").join("axyndra-http-worker").toString())
                    }
                case None => ()
            }
            candidates.add("/usr/libexec/axyndra/http-worker/axyndra-http-worker")
            candidates.add("/usr/local/libexec/axyndra/http-worker/axyndra-http-worker")
            try {
                let executable = canonicalize("/proc/self/exe").toString()
                let parent = Path(executable).parent
                candidates.add(parent.join("http-worker").join("axyndra-http-worker").toString())
            } catch (_: Exception) {}
            for (candidate in candidates where exists(Path(candidate))) {
                return candidate
            }
            "/usr/libexec/axyndra/http-worker/axyndra-http-worker"
    }
}

func hostResolveHttpWorker(): Result<(String, String)> {
    let raw = hostDefaultHttpWorkerExecutable()
    if (raw == "" || !Path(raw).isAbsolute() || !exists(Path(raw))) {
        return Result.Err(AgentError(AgentErrorKind.Configuration, "http.worker_unavailable",
            "the trusted HTTP worker executable is unavailable",
            retryable: false, fallbackAllowed: false))
    }
    let resolved = try {
        canonicalize(Path(raw)).toString()
    } catch (_: Exception) {
        return Result.Err(AgentError(AgentErrorKind.Configuration, "http.worker_unavailable",
            "the trusted HTTP worker executable could not be resolved",
            retryable: false, fallbackAllowed: false))
    }
    let dir = Path(resolved).parent.toString()
    if (!dir.endsWith("/http-worker") || resolved != dir + "/axyndra-http-worker" ||
        !FileInfo(resolved).isRegular()) {
        return Result.Err(AgentError(AgentErrorKind.Configuration, "http.worker_unavailable",
            "the trusted HTTP worker must reside in an isolated directory",
            retryable: false, fallbackAllowed: false))
    }
    Result.Ok((resolved, dir))
}

func hostPluginHttpSandboxArguments(workerExecutable: String, arguments: Array<String>): Array<String> {
    let values = ArrayList<String>(["HOME=/tmp", workerExecutable])
    values.add(all: arguments)
    values.toArray()
}
