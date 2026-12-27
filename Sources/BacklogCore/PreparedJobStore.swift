import Foundation
import Darwin
import DiscCore

// The macOS 27 SDK also imports a struct named flock; bind the POSIX function
// explicitly instead of relying on overloaded C-name lookup.
@_silgen_name("flock") private func preparedJobFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// A single-job durable record. Corrupt/future current data never falls back to
/// an older ready state: previous records are diagnostic evidence only.
public final class PreparedJobStore: @unchecked Sendable {
    public let jobURL: URL
    public let maximumRecordBytes: Int
    public init(jobURL: URL, maximumRecordBytes: Int = 16 * 1024 * 1024) {
        self.jobURL = jobURL.standardizedFileURL; self.maximumRecordBytes = maximumRecordBytes
    }
    var previousURL: URL { URL(fileURLWithPath: jobURL.path + ".previous") }
    var attemptsURL: URL { URL(fileURLWithPath: jobURL.path + ".attempts", isDirectory: true) }
    var lockURL: URL { URL(fileURLWithPath: jobURL.path + ".lock") }

    public func create(_ job: PreparedDiscJob) throws {
        let lease = try acquireLease(); defer { lease.release() }
        guard !FileManager.default.fileExists(atPath: jobURL.path),
              !FileManager.default.fileExists(atPath: previousURL.path),
              !FileManager.default.fileExists(atPath: attemptsURL.path) else { throw PreparedJobError.alreadyExists }
        try job.validate()
        guard job.status == .ready, job.revision == 0, job.attempts.isEmpty else {
            throw PreparedJobError.invalid("A newly sealed job must be ready and unattempted.")
        }
        try durableWrite(try encoded(job), to: jobURL, replacing: false)
    }
    public func load() throws -> PreparedDiscJob {
        let data = try boundedRead(jobURL)
        let job: PreparedDiscJob
        do { job = try JSONDecoder().decode(PreparedDiscJob.self, from: data); try job.validate() }
        catch { throw PreparedJobError.invalid("Prepared job is damaged, unsupported, or changed. Existing and previous records were preserved. \(error.localizedDescription)") }
        // An event is committed before the current snapshot. If process death
        // interrupted publication, never expose an older ready state for reuse.
        if FileManager.default.fileExists(atPath: attemptsURL.path) {
            let entries = try FileManager.default.contentsOfDirectory(at: attemptsURL, includingPropertiesForKeys: [.isRegularFileKey])
            guard entries.count <= 16 else { throw PreparedJobError.invalid("Too many write-attempt records.") }
            var events = [PreparedDiscJob]()
            for entry in entries where entry.lastPathComponent.hasSuffix(".json") {
                let event = try JSONDecoder().decode(PreparedDiscJob.self, from: boundedRead(entry))
                try event.validate()
                guard event.id == job.id, event.sealSHA256 == job.sealSHA256,
                      event.revision <= job.revision else {
                    throw PreparedJobError.invalid("Unreconciled write-attempt evidence exists. Do not start another physical write.")
                }
                events.append(event)
            }
            events.sort { $0.revision < $1.revision }
            guard events.count == Int(job.revision),
                  events.enumerated().allSatisfy({ $0.element.revision == UInt64($0.offset + 1) }),
                  (events.last.map { $0 == job } ?? (job.revision == 0)) else {
                throw PreparedJobError.invalid("Write-attempt journal and current job disagree. Reconcile before proceeding.")
            }
        } else if job.revision != 0 {
            throw PreparedJobError.invalid("The write-attempt journal is missing. The job was preserved.")
        }
        return job
    }
    /// Full ISO validation is intentionally independent of the NAS originals.
    /// Call off the main actor; a sealed local image can be written offline.
    public func verifyISO() throws -> PreparedDiscJob {
        let job = try load()
        let url = URL(fileURLWithPath: job.isoPath)
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw PreparedJobError.invalid("The sealed ISO must be a regular file, not a symbolic link.")
        }
        let fingerprint = try SourceFingerprint.capture(url)
        guard fingerprint.size == job.isoBytes, fingerprint.sha256 == job.isoSHA256 else {
            throw PreparedJobError.invalid("The ISO no longer matches this prepared job. Prepare a new job before writing.")
        }
        let current = try load()
        guard current.id == job.id, current.sealSHA256 == job.sealSHA256 else {
            throw PreparedJobError.invalid("The prepared job changed during ISO verification.")
        }
        return current
    }
    public func acquireLease() throws -> PreparedJobLease {
        try FileManager.default.createDirectory(at: jobURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw posixError("open job lock") }
        guard preparedJobFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let lockError = errno
            Darwin.close(fd)
            if lockError == EWOULDBLOCK || lockError == EAGAIN { throw PreparedJobError.busy }
            errno = lockError
            throw posixError("lock job")
        }
        return PreparedJobLease(store: self, descriptor: fd)
    }
    fileprivate func publish(_ job: PreparedDiscJob) throws {
        try job.validate()
        let data = try encoded(job)
        try FileManager.default.createDirectory(at: attemptsURL, withIntermediateDirectories: true)
        try syncDirectory(jobURL.deletingLastPathComponent())
        let event = attemptsURL.appendingPathComponent(String(format: "%020llu", job.revision) + "-" + job.status.rawValue + ".json")
        try durableWrite(data, to: event, replacing: false)
        try durableWrite(try boundedRead(jobURL), to: previousURL, replacing: true)
        try durableWrite(data, to: jobURL, replacing: true)
    }
    private func encoded(_ job: PreparedDiscJob) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(job)
        guard data.count <= maximumRecordBytes else { throw PreparedJobError.tooLarge }
        return data
    }
    private func boundedRead(_ url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { throw PreparedJobError.missing }
            throw posixError("open record")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw PreparedJobError.invalid("Prepared job records must be regular files.")
        }
        guard info.st_size >= 0, info.st_size <= maximumRecordBytes else { throw PreparedJobError.tooLarge }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw posixError("read record") }
            guard data.count + count <= maximumRecordBytes else { throw PreparedJobError.tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count == Int(info.st_size) else { throw PreparedJobError.invalid("Prepared job changed while being read.") }
        return data
    }
    private func durableWrite(_ data: Data, to url: URL, replacing: Bool) throws {
        guard data.count <= maximumRecordBytes else { throw PreparedJobError.tooLarge }
        let fm = FileManager.default, directory = url.deletingLastPathComponent()
        if !replacing && fm.fileExists(atPath: url.path) { throw PreparedJobError.alreadyExists }
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw posixError("create temporary record") }
        var descriptorOpen = true
        defer { if descriptorOpen { Darwin.close(fd) }; try? fm.removeItem(at: temp) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 { if errno == EINTR { continue }; throw posixError("write record") }
                guard count > 0 else { throw PreparedJobError.io("Incomplete record write.") }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw posixError("sync record") }
        guard Darwin.close(fd) == 0 else { descriptorOpen = false; throw posixError("close record") }
        descriptorOpen = false
        if !replacing && fm.fileExists(atPath: url.path) { throw PreparedJobError.alreadyExists }
        guard Darwin.rename(temp.path, url.path) == 0 else { throw posixError("publish record") }
        try syncDirectory(directory)
    }
    private func syncDirectory(_ directory: URL) throws {
        let dirFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { throw posixError("open record directory") }
        defer { Darwin.close(dirFD) }
        guard fsync(dirFD) == 0 else { throw posixError("sync record directory") }
    }
    private func posixError(_ operation: String) -> PreparedJobError {
        let code = errno
        return .io("\(operation): \(String(cString: strerror(code)))")
    }
}

/// Keep this lease alive throughout physical process, readback and eject. A
/// separate global writer lock is still required to exclude other job files.
public final class PreparedJobLease {
    private let store: PreparedJobStore
    private var descriptor: Int32
    fileprivate init(store: PreparedJobStore, descriptor: Int32) { self.store = store; self.descriptor = descriptor }
    deinit { release() }
    public func release() {
        if descriptor >= 0 { _ = preparedJobFlock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1 }
    }
    private func requireLease() throws {
        guard descriptor >= 0 else { throw PreparedJobError.invalid("The prepared-job lease was released.") }
    }
    public func load() throws -> PreparedDiscJob { try requireLease(); return try store.load() }
    public func verifyISO() throws -> PreparedDiscJob { try requireLease(); return try store.verifyISO() }
    @discardableResult public func beginAttempt(writerID: String, attemptID: UUID = UUID(),
                                              expectedSealSHA256: String? = nil,
                                              expectedJobID: UUID? = nil) throws -> PreparedDiscJob {
        try requireLease()
        var job = try store.load()
        guard expectedSealSHA256.map({ $0 == job.sealSHA256 }) ?? true,
              expectedJobID.map({ $0 == job.id }) ?? true else {
            throw PreparedJobError.transition("The reviewed job identity changed before writing.")
        }
        guard job.status == .ready, job.attempts.isEmpty else {
            throw PreparedJobError.transition("This job has already been attempted. Reconcile its result before any new physical write.")
        }
        guard !writerID.isEmpty, writerID.utf8.count <= 16_384 else { throw PreparedJobError.invalid("Select a writer explicitly.") }
        let now = Date()
        job.attempts = [WriteAttempt(id: attemptID, writerID: writerID, createdAt: now, updatedAt: now)]
        job.status = .launchIntent; job.revision += 1
        try store.publish(job)
        return job
    }
    @discardableResult public func advance(attemptID: UUID, to stage: WriteStage, note: String? = nil,
                                          verification: DiscVerification? = nil) throws -> PreparedDiscJob {
        try requireLease()
        var job = try store.load()
        guard var attempt = job.attempts.last, attempt.id == attemptID else {
            throw PreparedJobError.transition("The active write attempt does not match.")
        }
        let allowed: [WriteStage: Set<WriteStage>] = [
            .launchIntent: [.writing, .uncertainWrite], .writing: [.verifying, .uncertainWrite],
            .verifying: [.contentVerified, .uncertainWrite], .contentVerified: [.ejectDone]
        ]
        guard allowed[attempt.stage]?.contains(stage) == true else {
            throw PreparedJobError.transition("The requested write transition is not allowed.")
        }
        guard note.map({ $0.utf8.count <= 16_384 }) ?? true else { throw PreparedJobError.invalid("Write diagnostic is too long.") }
        guard verification == nil || stage == .contentVerified else {
            throw PreparedJobError.transition("Readback evidence can only be attached at content verification.")
        }
        attempt.stage = stage; attempt.updatedAt = max(Date(), attempt.updatedAt); attempt.note = note
        if stage == .verifying { attempt.toolVerifiedAt = attempt.updatedAt }
        if let verification { attempt.verification = verification }
        job.attempts[job.attempts.count - 1] = attempt
        job.status = PreparedDiscJob.status(for: stage); job.revision += 1
        try store.publish(job)
        return job
    }
}
