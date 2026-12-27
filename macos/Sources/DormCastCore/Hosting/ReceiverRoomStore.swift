import Foundation

public enum ReceiverRoomStore {
    public static func direct(name: String, host: String, port: Int) -> SavedReceiverRoom {
        SavedReceiverRoom.direct(name: name, host: host, port: port)
    }

    public static func parseJoinUrl(_ raw: String?) -> SavedReceiverRoom? {
        SavedReceiverRoom.parseJoinUrl(raw)
    }
}
