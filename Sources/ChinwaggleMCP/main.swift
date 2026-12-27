import Domain
import Foundation
import PendantKit

// The stdio server that the app connects to Claude and ChatGPT.
let args = Array(CommandLine.arguments.dropFirst())
let root: URL
if args == ["--app"] {
    root = AppIdentity.libraryRoot(environment: [:])
} else if args.count == 2, args[0] == "--library", !args[1].isEmpty {
    root = URL(fileURLWithPath: args[1], isDirectory: true)
} else {
    FileHandle.standardError.write(Data("Usage: chinwaggle-mcp --app | --library DIRECTORY\n".utf8))
    exit(args == ["--help"] ? 0 : 64)
}

var server = MCPServer(tools: TranscriptTools(root: root.standardizedFileURL.resolvingSymlinksInPath(), access: .settings))
while let line = readLine() {
    guard let reply = server.respond(Data(line.utf8)) else { continue }
    var data = try JSONSerialization.data(withJSONObject: reply, options: .withoutEscapingSlashes)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}
