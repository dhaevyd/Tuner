import Foundation

if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--export-mp4" {
    let status = MainActor.assumeIsolated {
        CommandLineExport.run(Array(CommandLine.arguments.dropFirst(2)))
    }
    exit(status)
} else {
    TunerApp.main()
}
