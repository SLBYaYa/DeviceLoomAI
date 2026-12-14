import Foundation

@main struct WorkflowCaptureSmoke {
    static func main() throws {
        try capture(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }

    static func capture(to destination: URL) throws {
        let recording = WorkflowCapture()
        let start = CGPoint(x: 0.2, y: 0.25)
        let end = CGPoint(x: 0.8, y: 0.65)
        recording.start()
        let revision = recording.revision
        recording.acceptSnapshot(Data("""
        {"data":{"screen":{"width":200,"height":400},"entries":[
          {"uniqueId":"continue-button","role":"Button","frame":{"x":20,"y":60,"width":60,"height":80}}
        ]}}
        """.utf8), revision: revision)
        recording.touch(from: start, to: start, duration: 0.08, dragged: false)
        recording.acceptSnapshot(Data("""
        {"data":{"screen":{"width":200,"height":400},"entries":[
          {"uniqueId":"stale","role":"Button","frame":{"x":20,"y":60,"width":60,"height":80}}
        ]}}
        """.utf8), revision: revision)
        recording.touch(from: start, to: start, duration: 0.7, dragged: false)
        recording.touch(from: start, to: end, duration: 0.4, dragged: true)
        recording.pasteParameter()
        recording.assertText("Finished")
        try recording.save(to: destination)
        precondition(!recording.active)
        let result = try JSONSerialization.jsonObject(with: Data(contentsOf: destination)) as! [String: Any]
        let steps = result["steps"] as! [[String: Any]]
        precondition(steps.count == 5)
        precondition((steps[0]["predicate"] as? [String: String])?["id"] == "continue-button")
        precondition((steps[1]["coords"] as? [String: Double])?["y_percent"] == 25)
        precondition(steps[2]["action"] as? String == "swipe")
        precondition(steps[3]["text"] as? String == "${recorded_input_1}")
        precondition(steps[4]["action"] as? String == "assert_exists")
        print("Manual capture generated selector, normalized touch, swipe, input parameter and assertion")

        recording.start()
        recording.button("home")
        recording.button("recents", replacesHome: true)
        let navigation = destination.deletingLastPathComponent().appendingPathComponent("navigation.mob")
        try recording.save(to: navigation)
        let navigationDocument = try JSONSerialization.jsonObject(with: Data(contentsOf: navigation)) as! [String: Any]
        let navigationSteps = navigationDocument["steps"] as! [[String: String]]
        precondition(navigationSteps == [["action": "button", "button": "recents"]])
        print("A double Home gesture records a single App Switcher step")
    }
}
