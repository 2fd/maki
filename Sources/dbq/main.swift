import DBAgent
import Darwin

exit(await CommandLineTool().run(Array(CommandLine.arguments.dropFirst())))
