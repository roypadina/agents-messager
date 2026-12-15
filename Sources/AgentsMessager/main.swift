import AgentsMessagerCore
import AppKit

// One executable: with arguments it is the CLI (daemon, mcp, hook, doctor...), without it is the menu-bar app.
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty {
    AgentsMessagerApp.run()
} else {
    exit(await CLI.run(arguments))
}
