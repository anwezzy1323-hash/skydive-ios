#if os(macOS)
import AssistantCore
import Foundation

@main struct Entry {
    @MainActor static func main() async {
        var host = "127.0.0.1"
        var profile: Int?
        var add = false
        var renew = false
        var args = CommandLine.arguments.dropFirst().makeIterator()
        while let flag = args.next() {
            switch flag {
            case "--host": host = args.next() ?? ""
            case "--account":
                guard let value = args.next(), let index = Int(value), index > 0 else { return usage() }
                profile = index - 1
            case "--add-account": add = true
            case "--reauthorize": renew = true
            default: return usage()
            }
        }
        guard !add || profile == nil else { return usage() }
        print("Waiting for one client. Pair only with your own app. Stop with Control-C.")
        do {
            try await Companion().serve(host: host, profile: profile, add: add, renew: renew)
        } catch {
            print("Companion closed. Start again to establish a new pairing.")
        }
    }

    static func usage() {
        print("SkydiveCompanion [--host PRIVATE_IPV4] [--account N | --add-account] [--reauthorize]")
    }
}
#endif
