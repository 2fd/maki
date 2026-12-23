import DBApp

/// The app is in `DBApp`, where tests can reach it.
@main
enum EntryPoint {
    @MainActor
    static func main() { AppProcess.run() }
}
