import Foundation
import DiscCore
import StudioSession

extension StudioStore {
    func rememberSession() {
        guard recoveryOffer == nil else { return }
        let receiptURL = exportReceipt?.isoURL.deletingLastPathComponent().appendingPathComponent("export-receipt.json")
        do {
            try ResumeStore().save(ResumeCheckpoint(projectURL: projectURL?.path, projectSnapshot: project,
                section: section, automaticPreparation: automaticPreparation, automaticCapacity: automaticCapacity,
                exportReceiptURL: receiptURL?.path, preparedJobURL: preparedDisc.jobURL?.path))
        } catch { recoveryStatus = "Session resume could not be saved: \(error.localizedDescription)" }
    }
    func restoreLastSessionIfAvailable() {
        guard recoveryOffer == nil, let checkpoint = ResumeStore().load() else { return }
        do {
            if let path = checkpoint.projectURL {
                let url = URL(fileURLWithPath: path)
                let loaded = try ProjectStore.load(from: url)
                project = loaded; saved = loaded; projectURL = url
            } else {
                // Unsaved edits belong to Recovery, which honors Discard.
                if let path = checkpoint.preparedJobURL { preparedDisc.load(URL(fileURLWithPath: path)) }
                return
            }
            section = min(max(checkpoint.section, 0), 2)
            automaticPreparation = checkpoint.automaticPreparation; automaticCapacity = checkpoint.automaticCapacity
            select(project.titles.first?.id); resetMenu(); seedMotionTimingDraftsIfNeeded()
            status = "Resumed your last project."
            if let path = checkpoint.preparedJobURL { preparedDisc.load(URL(fileURLWithPath: path)) }
            if let url = checkpoint.receiptURL(matching: project) {
                let snapshot = project
                Task {
                    do {
                        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                        guard ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= 16_000_000 else { return }
                        let receipt = try JSONDecoder().decode(ExportReceipt.self, from: Data(contentsOf: url))
                        guard receipt.matches(project: snapshot) else { return }
                        try await receipt.validateImage()
                        guard project == snapshot, !working else { return }
                        exportReceipt = receipt; canBurn = false
                        status = "Prepared disc restored. Check your writer and blank disc before burning."
                    } catch {
                        guard project == snapshot else { return }
                        status = "Project resumed. Prepare the disc again; its previous image is unavailable or changed."
                    }
                }
            }
        } catch { status = "Your last project could not be reopened: \(error.localizedDescription). Use Open to locate it." }
    }
}
