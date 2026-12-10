import Cocoa

extension SimTile {
    func refreshWorkflowSnapshot() {
        guard workflowCapture.active, !foldable else { return }
        let revision = workflowCapture.revision
        let device = udid
        pendingWorkflowSnapshot?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let data = try? DeviceTools.run("sim-use", ["ui", "--device", device, "--json", "--no-raw"]) else { return }
            DispatchQueue.main.async { [weak self] in
                self?.workflowCapture.acceptSnapshot(data, revision: revision)
            }
        }
        pendingWorkflowSnapshot = work
        workflowCaptureQueue.asyncAfter(deadline: .now() + .milliseconds(300), execute: work)
    }
}
