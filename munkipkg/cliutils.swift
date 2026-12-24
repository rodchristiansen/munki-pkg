//
//  cliutils.swift
//
//  Created by Greg Neagle on 6/26/24.
//
//  Copyright 2024-2025 Greg Neagle.
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//       https://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.

import Darwin
import Foundation

/// Removes a final newline character from a string if present
func trimTrailingNewline(_ s: String) -> String {
    var trimmedString = s
    if trimmedString.last == "\n" {
        trimmedString = String(trimmedString.dropLast())
    }
    return trimmedString
}

struct CLIResults: Sendable {
    var exitCode: Int = 0
    var stdout: String = "" // process stdout
    var stderr: String = "" // process stderr
    var timedOut: Bool = false
    var failureDetail: String = "" // error text from this code
}

enum ProcessError: Error, Sendable {
    case error(description: String)
    case timeout
}

/// like Python's subprocess.check_output
func checkOutput(_ tool: String,
                 arguments: [String] = [],
                 environment: [String: String] = [:],
                 stdIn: String = "") throws(ProcessError) -> String
{
    let result = runCLI(
        tool,
        arguments: arguments,
        environment: environment,
        stdIn: stdIn
    )
    if result.exitCode != 0 {
        throw .error(description: result.stderr)
    }
    return result.stdout
}

/// Runs a command-line tool to completion, capturing stdout and stderr.
///
/// stdout and stderr are drained at the same time, so a child that writes more
/// than the ~64 KB pipe buffer to either stream can't deadlock against us.
/// The helpers run on dedicated threads, never on a dispatch queue: this
/// function blocks its caller, and if callers block pool threads while the
/// readers wait for one of those same threads, nothing ever finishes.
private func runCLICore(_ tool: String,
                        arguments: [String],
                        environment: [String: String],
                        stdIn: String) -> CLIResults
{
    let task = Process()
    task.executableURL = URL(fileURLWithPath: tool)
    task.arguments = arguments
    if !environment.isEmpty {
        task.environment = environment
    }

    let outputPipe = Pipe()
    let errorPipe = Pipe()
    let inputPipe = Pipe()
    task.standardOutput = outputPipe
    task.standardError = errorPipe
    task.standardInput = inputPipe

    do {
        try task.run()
    } catch {
        // task didn't launch — surface why instead of a bare -1
        return CLIResults(exitCode: -1, failureDetail: "Failed to launch \(tool): \(error)")
    }

    // Hold stderr in a Sendable box for its reader thread. It is written once,
    // and read only after `group.wait()`.
    final class DataBox: @unchecked Sendable {
        var stderr = Data()
    }
    let box = DataBox()
    let group = DispatchGroup()

    group.enter()
    Thread.detachNewThread {
        box.stderr = errorPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }

    // Write stdin (if any) concurrently, then close so the child sees EOF.
    let inputHandle = inputPipe.fileHandleForWriting
    if !stdIn.isEmpty, let data = stdIn.data(using: .utf8) {
        // A child that exits without reading its input must give us a write
        // error, not a SIGPIPE that kills munkipkg.
        _ = fcntl(inputHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        group.enter()
        Thread.detachNewThread {
            try? inputHandle.write(contentsOf: data)
            try? inputHandle.close()
            group.leave()
        }
    } else {
        try? inputHandle.close()
    }

    let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    task.waitUntilExit()

    return CLIResults(
        exitCode: Int(task.terminationStatus),
        stdout: trimTrailingNewline(String(data: outputData, encoding: .utf8) ?? ""),
        stderr: trimTrailingNewline(String(data: box.stderr, encoding: .utf8) ?? "")
    )
}

/// a basic wrapper intended to be used just as you would runCLI, but async
func runCliAsync(_ tool: String,
                 arguments: [String] = [],
                 environment: [String: String] = [:],
                 stdIn: String = "") async -> CLIResults
{
    // Run the blocking core on its own thread and resume the continuation when
    // it finishes — no busy-wait, so a long child (e.g. `notarytool --wait`)
    // suspends the task instead of pinning a CPU core.
    await withCheckedContinuation { continuation in
        Thread.detachNewThread {
            let result = runCLICore(tool, arguments: arguments, environment: environment, stdIn: stdIn)
            continuation.resume(returning: result)
        }
    }
}

/// Runs a command line tool synchronously, returns CLIResults
func runCLI(_ tool: String,
            arguments: [String] = [],
            environment: [String: String] = [:],
            stdIn: String = "") -> CLIResults
{
    return runCLICore(tool, arguments: arguments, environment: environment, stdIn: stdIn)
}
