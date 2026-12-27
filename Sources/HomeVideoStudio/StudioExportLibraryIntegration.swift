import Foundation
import DiscCore
import StudioSession

extension StudioStore {
    func registerPreparedExport(_ receipt: ExportReceipt) {
        let folder = receipt.isoURL.deletingLastPathComponent()
        let editable = folder.appendingPathComponent("editable-project.homedisc")
        do {
            if !FileManager.default.fileExists(atPath: editable.path) {
                try ProjectStore.save(receipt.projectSnapshot, to: editable)
            }
            try PreparedExportLibrary().register(receiptURL: folder.appendingPathComponent("export-receipt.json"))
        } catch { status = "Disc prepared. Could not update Yearly Discs: \(error.localizedDescription)" }
    }

    func reviewPreparedExport(_ url: URL) {
        guard !working else { return }
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= 16_000_000 else {
                throw StudioError.invalidProject("The prepared disc record is unavailable or too large.")
            }
            let receipt = try JSONDecoder().decode(ExportReceipt.self, from: Data(contentsOf: url))
            try ProjectStructure.validate(receipt.projectSnapshot)
            guard mayReplace() else { return }
            installTemplateProject(receipt.projectSnapshot)
            saved = project
            let editable = url.deletingLastPathComponent().appendingPathComponent("editable-project.homedisc")
            if (try? ProjectStore.load(from: editable)) == project { projectURL = editable }
            exportReceipt = receipt; canBurn = false; burnPreflight = nil
            section = 2
            status = PreparedExportLibrary().completionMatches(receiptURL: url, isoSHA256: receipt.isoSHA256)
                ? "This disc has a verified burn record. Prepare again for a new image, or check media for another copy."
                : "Prepared disc opened. Check your writer and blank disc before burning."
            rememberSession()
            showYearlyBacklog = false
        } catch { self.error = "Could not review that disc: \(error.localizedDescription)" }
    }
}
