import Foundation

// Both the workbench and shared preview read this snapshot from the guest.
struct SimulatorPanel: Decodable {
    let nativeSize: [Int32]
    let displayId: Int?
    let primary: Bool?
    let currentOrientation, backlightState, uniqueId: String?
    private struct PanelTable: Decodable { let displays: [SimulatorPanel] }

    static func active(in data: Data, foldable: Bool, pose: String? = nil) throws -> SimulatorPanel? {
        let records = try JSONDecoder().decode(PanelTable.self, from: data).displays
        let active = records.filter { $0.backlightState == "activeOn" || $0.backlightState == "activeDimmed" }
        // Screen Inspector may capture while the previous panel is still fading out.
        // Background discovery without a confirmed posture still requires a single lit display.
        if foldable, let pose {
            return active.first { $0.primary == (pose == "closed") }
        }
        if active.count == 1 { return active.first }
        return !foldable && records.count == 1 ? records.first : nil
    }

    struct Screen {
        let nativeSize: [Int32]
        let uniqueId: String?
        let turns: Int

        func native(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            switch turns {
            case 1: return CGPoint(x: y, y: 1 - x)
            case 2: return CGPoint(x: 1 - x, y: 1 - y)
            case 3: return CGPoint(x: 1 - y, y: x)
            default: return CGPoint(x: x, y: y)
            }
        }
    }

    func screen(foldable: Bool) -> Screen? {
        // Older single-display runtimes (including iOS 17.2 and 26.5) omit
        // uniqueId. Only Duo needs a valid UUID to route touches to a panel.
        let uuid = uniqueId.flatMap(UUID.init(uuidString:))?.uuidString
        guard !foldable || uuid != nil,
              nativeSize.count == 2, nativeSize.allSatisfy({ $0 > 0 }),
              let currentOrientation,
              let turns = ["rot0", "rot90", "rot180", "rot270"].firstIndex(of: currentOrientation) else { return nil }
        return Screen(nativeSize: nativeSize, uniqueId: uuid, turns: turns)
    }
}
