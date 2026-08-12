import Foundation
import Darwin

public enum SocketPath {
    public static var path: String {
        if let env = ProcessInfo.processInfo.environment["CREWDECK_SOCKET_PATH"] {
            return env
        }
        return "/tmp/crewdeck-\(getuid()).sock"
    }
}
