import Foundation
import DiscCore

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}

let root = FileManager.default.temporaryDirectory.appendingPathComponent("iso-cleanup-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let locks = root.appendingPathComponent("locks", isDirectory: true)
let image = root.appendingPathComponent("sample.iso")
let bytes = Data("verified image".utf8)
try bytes.write(to: image)
let hash = try SourceFingerprint.capture(image).sha256

// Hash mismatch and wrong extension never remove the target.
do {
    try ISOImageCleanup.removeVerifiedImage(at: image, expectedSHA256: String(repeating: "0", count: 64), leaseDirectory: locks)
    fatalError("Expected a hash mismatch")
} catch ISOImageCleanup.Error.hashMismatch {}
require(FileManager.default.fileExists(atPath: image.path), "Hash mismatch removed image")
do {
    try ISOImageCleanup.removeVerifiedImage(at: root.appendingPathComponent("other.mov"), expectedSHA256: hash, leaseDirectory: locks)
    fatalError("Expected non-ISO rejection")
} catch ISOImageCleanup.Error.notISO {}

let link = root.appendingPathComponent("linked.iso")
try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image)
do {
    try ISOImageCleanup.removeVerifiedImage(at: link, expectedSHA256: hash, leaseDirectory: locks)
    fatalError("Expected symlink rejection")
} catch ISOImageCleanup.Error.unsafeFile {}
require(FileManager.default.fileExists(atPath: image.path), "Symlink cleanup removed source")

require(!ISOImageCleanup.cleanupEnabledByDefault, "Cleanup preference should default to off")
let audit = try ISOImageCleanup.removeVerifiedImage(at: image, expectedSHA256: hash, leaseDirectory: locks)
require(audit.outcome == .removed, "Cleanup did not report removal")
require(!FileManager.default.fileExists(atPath: image.path), "Image remains after cleanup")
require(ISOImageCleanup.validRemovalAudit(for: image, expectedSHA256: hash) != nil, "Valid audit was not accepted")
require(ISOImageCleanup.validRemovalAudit(for: image, expectedSHA256: String(repeating: "f", count: 64)) == nil,
        "Audit accepted a different expected hash")
print("ISO cleanup checks passed")
