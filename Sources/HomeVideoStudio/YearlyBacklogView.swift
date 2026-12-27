import SwiftUI
import AppKit
import BacklogCore
import DiscCore
import StudioSession

private typealias BacklogState<Value> = SwiftUI.State<Value>

/// Read-only source inventory; prepare and review remain owned by the existing flows.
struct YearlyBacklogView: View {
    let onPrepare: ([URL], String) -> Void
    let onOpenPrepared: (URL) -> Void
    let onClose: () -> Void

    @BacklogState private var folder = URL(fileURLWithPath: UserDefaults.standard.string(forKey: "yearlyBacklogFolder")
        ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?.path
        ?? NSHomeDirectory(), isDirectory: true)
    @BacklogState private var jobFolders = (UserDefaults.standard.stringArray(forKey: "yearlyJobFolders") ?? [])
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    @BacklogState private var years: [Int: [URL]] = [:]
    @BacklogState private var unknownYear: [URL] = []
    @BacklogState private var jobByYear: [Int: (URL, PreparedJobStatus?)] = [:]
    @BacklogState private var scanning = false
    @BacklogState private var checkingJobs = false
    @BacklogState private var scanError: String?
    @BacklogState private var partial = false
    @BacklogState private var scanTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Yearly backlog").font(.title2.bold())
                    Text(folder.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Choose Folder…", action: chooseFolder)
                Button("Rescan", action: scan).disabled(scanning)
            }
            HStack {
                Button("Job Search Folders…", action: chooseJobFolders)
                Text(jobFolders.isEmpty ? "Optional folders containing existing prepared jobs" : "\(jobFolders.count) job search folder(s)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if scanning { ProgressView(checkingJobs ? "Checking prepared discs and exports…" : "Scanning video files…") }
            if let scanError { Text(scanError).foregroundStyle(.orange).font(.callout) }
            List {
                ForEach(years.keys.sorted(), id: \.self) { year in
                    let files = years[year] ?? []
                    HStack {
                        Text(String(year)).font(.headline).frame(width: 66, alignment: .leading)
                        Text("\(files.count) videos").foregroundStyle(.secondary)
                        Spacer()
                        statusLabel(jobByYear[year]?.1, partial: partial)
                        if let prepared = jobByYear[year] { Button("Open job") { onOpenPrepared(prepared.0) } }
                        Button(jobByYear[year] == nil ? "Prepare next year" : "Prepare again") { onPrepare(files, String(year)) }.disabled(files.isEmpty || partial)
                    }.padding(.vertical, 4)
                }
                if !unknownYear.isEmpty {
                    HStack {
                        Text("Unknown year").font(.headline).frame(width: 100, alignment: .leading)
                        Text("\(unknownYear.count) videos need review").foregroundStyle(.secondary)
                        Spacer()
                        Label("Needs review", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }.padding(.vertical, 4)
                }
                if years.isEmpty && unknownYear.isEmpty && !scanning && scanError == nil {
                    ContentUnavailableView("No video files found", systemImage: "film", description: Text("Choose a folder containing your movie archive."))
                }
            }
            HStack { Spacer(); Button("Close", action: onClose).keyboardShortcut(.cancelAction) }
        }
        .padding(20)
        .frame(minWidth: 650, minHeight: 420)
        .onAppear(perform: scan)
        .onDisappear { scanTask?.cancel(); scanTask = nil; scanning = false; checkingJobs = false }
    }

    @ViewBuilder private func statusLabel(_ status: PreparedJobStatus?, partial: Bool) -> some View {
        if partial { Label("Needs review", systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
        else {
            switch status {
            case .some(.complete): Label("Completed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .some(.ready): Label("Ready to burn", systemImage: "opticaldisc").foregroundStyle(.blue)
            default: Label("Needs review", systemImage: "circle.dashed").foregroundStyle(.secondary)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        scanTask?.cancel(); scanning = false; checkingJobs = false
        folder = selected; UserDefaults.standard.set(selected.path, forKey: "yearlyBacklogFolder"); scan()
    }

    private func chooseJobFolders() {
        let panel = NSOpenPanel()
        panel.title = "Choose Folders Containing Prepared Jobs"
        panel.message = "Select folders to search for existing prepared-job files."
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        scanTask?.cancel(); scanning = false; checkingJobs = false
        jobFolders = panel.urls
        UserDefaults.standard.set(jobFolders.map(\.path), forKey: "yearlyJobFolders")
        scan()
    }

    private func scan() {
        guard !scanning else { return }
        scanning = true; checkingJobs = false; scanError = nil; partial = false
        years = [:]; unknownYear = []; jobByYear = [:]
        let root = folder
        let searchRoots = jobFolders
        scanTask?.cancel()
        scanTask = Task.detached(priority: .utility) {
            var found = [Int: [URL]](), unknown = [URL](), truncated = false, failure: String?
            do {
                guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw NSError(domain: "YearlyBacklog", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose a folder."]) }
                guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, error in truncated = true; failure = "Some archive items could not be read: \(error.localizedDescription)"; return true }) else { throw NSError(domain: "YearlyBacklog", code: 2, userInfo: [NSLocalizedDescriptionKey: "The folder could not be read."]) }
                var examined = 0
                for case let url as URL in enumerator {
                    examined += 1
                    if examined > 250_000 { truncated = true; break }
                    if Task.isCancelled { return }
                    let rv: URLResourceValues
                    do { rv = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) }
                    catch { truncated = true; failure = "Some archive entries could not be read. Choose a readable folder and rescan."; continue }
                    guard rv.isRegularFile == true, rv.isSymbolicLink != true,
                          ["mp4","mov","m4v","mkv","avi","mts","m2ts","mpg","mpeg","wmv","3gp"].contains(url.pathExtension.lowercased()) else { continue }
                    if let year = Self.year(for: url, root: root) { found[year, default: []].append(url) } else { unknown.append(url) }
                }
            } catch { failure = error.localizedDescription }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.years = found.mapValues { $0.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending } }
                self.unknownYear = unknown.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                self.jobByYear = [:]; self.partial = truncated || failure != nil; self.checkingJobs = true
                self.scanError = failure ?? (truncated ? "Inventory stopped at 250,000 entries. Rows are partial and cannot be marked ready or completed." : nil)
            }
            if Task.isCancelled { return }
            let jobs = Self.discoverJobs(years: found, root: root, searchRoots: searchRoots, partial: truncated || failure != nil)
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.jobByYear = jobs; self.checkingJobs = false; self.scanning = false; self.scanTask = nil
            }
        }
    }

    nonisolated private static func year(in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: "(?<![0-9])(19[0-9]{2}|20[0-9]{2})(?![0-9])") else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { Range($0.range, in: text).flatMap { Int(text[$0]) } }.first
    }
    nonisolated private static func year(for url: URL, root: URL) -> Int? {
        if let year = year(in: url.deletingPathExtension().lastPathComponent) { return year }
        let base = root.standardizedFileURL.path + "/"
        guard url.standardizedFileURL.path.hasPrefix(base) else { return nil }
        return url.standardizedFileURL.path.dropFirst(base.count).split(separator: "/").reversed().compactMap { year(in: String($0)) }.first
    }

    /// Inspect user-selected job folders. A job is associated with a
    /// year only by its exact canonical source set; otherwise it is merely related.
    nonisolated private static func discoverJobs(years: [Int: [URL]], root: URL, searchRoots: [URL], partial: Bool) -> [Int: (URL, PreparedJobStatus?)] {
        var result = [Int: (URL, PreparedJobStatus?)](), latest = [Int: Date](), examined = 0
        var currentSourceFingerprints = [String: SourceFingerprint](), missingSources = Set<String>()
        let byCanonicalSet = Dictionary(uniqueKeysWithValues: years.map { key, files in
            (Set(files.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }), key)
        })
        func record(year: Int, url: URL, createdAt: Date, status: PreparedJobStatus?) {
            guard years[year] != nil, latest[year].map({ $0 > createdAt }) != true else { return }
            latest[year] = createdAt; result[year] = (url, status)
        }
        func fingerprintsMatch(snapshot: StudioProject, fingerprints: [SourceFingerprint]) -> Bool {
            let byPath = Dictionary(fingerprints.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            guard !snapshot.titles.isEmpty else { return false }
            return snapshot.titles.allSatisfy { title in
                if Task.isCancelled { return false }
                let source = URL(fileURLWithPath: title.sourcePath).resolvingSymlinksInPath().standardizedFileURL
                guard source.path.hasPrefix(root.resolvingSymlinksInPath().standardizedFileURL.path + "/"), let expected = byPath[source.path] else { return false }
                if let current = currentSourceFingerprints[source.path] { return current == expected }
                if missingSources.contains(source.path) { return false }
                guard let current = try? SourceFingerprint.capture(source) else { missingSources.insert(source.path); return false }
                currentSourceFingerprints[source.path] = current
                return current == expected
            }
        }
        let canonicalSetForSnapshot: (StudioProject) -> Int? = { snapshot in
            let paths = snapshot.titles.map { URL(fileURLWithPath: $0.sourcePath).resolvingSymlinksInPath().standardizedFileURL.path }
            guard !paths.isEmpty, paths.count == Set(paths).count else { return nil }
            return byCanonicalSet[Set(paths)]
        }
        // Registered UI exports are first class prepared items. Each receipt is
        // bounded before decode; its contents remain untrusted until validated.
        let library = PreparedExportLibrary()
        for receiptURL in library.receiptURLs() {
            if Task.isCancelled { return result }
            guard let values = try? receiptURL.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: receiptURL.path),
                  let size = attrs[.size] as? NSNumber, size.intValue >= 0, size.intValue <= 16 * 1024 * 1024,
                  let data = try? Data(contentsOf: receiptURL, options: [.mappedIfSafe]), data.count <= 16 * 1024 * 1024,
                  let receipt = try? JSONDecoder().decode(ExportReceipt.self, from: data),
                  (try? ProjectStructure.validate(receipt.projectSnapshot)) != nil else { continue }
            guard let year = canonicalSetForSnapshot(receipt.projectSnapshot) ?? year(in: receipt.projectSnapshot.name), years[year] != nil else { continue }
            var accepted: PreparedJobStatus?
            if canonicalSetForSnapshot(receipt.projectSnapshot) == year, !partial,
               fingerprintsMatch(snapshot: receipt.projectSnapshot, fingerprints: receipt.sourceFingerprints) {
                if library.completionMatches(receiptURL: receiptURL, isoSHA256: receipt.isoSHA256) {
                    accepted = .complete
                } else if FileManager.default.isReadableFile(atPath: receipt.isoURL.path),
                          let iso = try? SourceFingerprint.capture(receipt.isoURL), iso.sha256 == receipt.isoSHA256 {
                    accepted = .ready
                }
            }
            record(year: year, url: receiptURL, createdAt: receipt.createdAt, status: accepted)
        }

        for searchRoot in searchRoots {
            guard let e = FileManager.default.enumerator(at: searchRoot, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in e {
                if Task.isCancelled { return result }
                examined += 1; if examined > 10_000 { return result }
                guard url.lastPathComponent.localizedCaseInsensitiveContains("prepared-job"), url.pathExtension.lowercased() == "json",
                      let job = try? PreparedJobStore(jobURL: url).load() else { continue }
                let canonicalSources = job.projectSnapshot.titles.map { URL(fileURLWithPath: $0.sourcePath).resolvingSymlinksInPath().standardizedFileURL.path }
                let exactYear = canonicalSources.count == Set(canonicalSources).count ? byCanonicalSet[Set(canonicalSources)] : nil
                let inferredYear = exactYear ?? year(in: job.name + " " + job.projectPath)
                guard let year = inferredYear, years[year] != nil else { continue }
                var accepted: PreparedJobStatus?
                if exactYear != nil && !partial && fingerprintsMatch(snapshot: job.projectSnapshot, fingerprints: job.sourceFingerprints) {
                        if job.status == .complete, job.attempts.last?.verification != nil { accepted = .complete }
                        else if job.status == .ready, (try? PreparedJobStore(jobURL: url).verifyISO()) != nil { accepted = .ready }
                }
                record(year: year, url: url, createdAt: job.createdAt, status: accepted)
            }
        }
        return result
    }
}
