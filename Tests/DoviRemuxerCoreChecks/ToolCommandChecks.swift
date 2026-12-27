import Foundation
import Synchronization
import DoviRemuxerCore

func checkToolCommands() throws {
    let shellArguments = ["", "path with spaces", "O'Brien", "$HOME", "$(echo expanded)", "`echo expanded`", "a;b|c&<>", "line\nnext", "Zażółć"]
    let shellCommand = ToolCommand(URL(fileURLWithPath: "/usr/bin/printf"), ["%s\\0"] + shellArguments)
    let shell = Process(), shellOutput = Pipe(), shellInput = Pipe()
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    shell.arguments = ["-s"]
    shell.standardInput = shellInput
    shell.standardOutput = shellOutput
    try shell.run()
    // Process normalizes Unicode arguments on macOS; stdin preserves the copied command's bytes.
    shellInput.fileHandleForWriting.write(Data((shellCommand.shellDescription + "\n").utf8))
    shellInput.fileHandleForWriting.closeFile()
    let printedArguments = shellOutput.fileHandleForReading.readDataToEndOfFile()
    shell.waitUntilExit()
    try expect(shell.terminationStatus == 0 && printedArguments == Data((shellArguments.joined(separator: "\0") + "\0").utf8), "copied command preserves literal arguments without shell expansion")
    let spacedTool = ToolCommand(URL(fileURLWithPath: "/Tools Dir/my tool"), ["/Volumes/Media Drive/Film.mkv", "/Tools Dir/my tool"])
    try expect(spacedTool.shellDescription == "'/Tools Dir/my tool' '/Volumes/Media Drive/Film.mkv' '/Tools Dir/my tool'", "full command quotes executable and file paths")
    try expect(spacedTool.shortShellDescription == "'my tool' '/Volumes/Media Drive/Film.mkv' '/Tools Dir/my tool'", "short command changes only the executable, preserving identical paths in arguments")
    let commandLogs = Mutex<[LogEvent]>([])
    let pipelineOutput = try ToolRunner().pipeline([
        ToolCommand(URL(fileURLWithPath: "/usr/bin/printf"), ["%s", "/Volumes/Media Drive/Film.mkv"]),
        ToolCommand(URL(fileURLWithPath: "/bin/cat"), [])
    ], job: "test", stage: "pipeline", capture: true) { event in
        commandLogs.withLock { $0.append(event) }
    }
    let commands = commandLogs.withLock { $0.filter { $0.level == .command } }
    try expect(commands.count == 1, "pipeline emits one command event")
    try expect(commands[0].displayMessage == "$ printf %s '/Volumes/Media Drive/Film.mkv' | cat", "GUI command shortens both executables in a pipeline")
    try expect(commands[0].message == "$ /usr/bin/printf %s '/Volumes/Media Drive/Film.mkv' | /bin/cat", "command log retains full executable paths")
    try expect(commands[0].text.hasSuffix(commands[0].message), "CLI and file log retain the full command")
    try expect(pipelineOutput == Data("/Volumes/Media Drive/Film.mkv".utf8), "command formatting does not change executed arguments")
    try expect(LogEvent(job: "test", stage: "test", level: .tool, message: "/Tools Dir/my tool").displayMessage == "/Tools Dir/my tool", "ordinary tool output remains unchanged")
}
