import Foundation
import AppKit
import Darwin
import QuollCore

ScanHelper.runIfRequested()

private let stderr = FileHandle.standardError

private func fail(_ message: String) -> Never {
    stderr.write(Data("quoll: \(message)\n".utf8))
    exit(1)
}

private func printError(_ message: String) {
    stderr.write(Data("quoll: \(message)\n".utf8))
}

private func value(for option: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else {
        return nil
    }
    return arguments[index + 1]
}

private func has(_ flag: String, in arguments: [String]) -> Bool {
    arguments.contains(flag)
}

private func positionals(_ arguments: [String], optionsWithValues: Set<String>) -> [String] {
    var result: [String] = []
    var index = 0
    var afterSeparator = false
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--" {
            afterSeparator = true
            index += 1
            continue
        }
        if !afterSeparator, argument.hasPrefix("-") {
            if optionsWithValues.contains(argument) {
                index += 2
            } else {
                index += 1
            }
            continue
        }
        result.append(argument)
        index += 1
    }
    return result
}

private func openSettings(dataDirectory: String?) -> Preferences {
    do {
        return try Preferences.load(dataDirectory: dataDirectory)
    } catch {
        fail("unable to load settings: \(error.localizedDescription)")
    }
}

private func client(for settings: Preferences) -> ControlClient? {
    let client = ControlClient(controlPath: settings.controlPath)
    return client.isAvailable() ? client : nil
}

private func dateString(_ date: Date) -> String {
    guard date != .distantPast else { return "" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
}

private func pad(_ value: String, _ width: Int) -> String {
    if value.count >= width {
        return String(value.prefix(width))
    }
    return value + String(repeating: " ", count: width - value.count)
}

private func printTable(_ response: QueryResult) {
    print("\(pad("NAME", 38)) \(pad("SIZE", 9)) \(pad("MODIFIED", 16)) PATH")
    for entry in response.results {
        print("\(pad(entry.name, 38)) \(pad(entry.isDirectory ? "<DIR>" : entry.formattedSize, 9)) \(pad(dateString(entry.modified), 16)) \(entry.path)")
    }
    let suffix = response.truncated ? " (showing \(response.count) of \(response.total))" : ""
    print("\n\(response.total) results in \(String(format: "%.1f", response.tookMS)) ms\(suffix)")
    for warning in response.warnings {
        printError("warning: \(warning)")
    }
}

private func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(value) else {
        fail("unable to encode JSON")
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

// MARK: - Commands

private func commandSearch(_ arguments: [String], settings: Preferences) {
    let queryParts = positionals(arguments, optionsWithValues: ["--limit", "--offset", "--sort"])
    var query = queryParts.joined(separator: " ")
    if has("--pattern", in: arguments) { query = "pattern:" + query }
    if has("--exact-case", in: arguments) { query = "matchcase:" + query }

    let limit = Int(value(for: "--limit", in: arguments) ?? "") ?? settings.defaultLimit
    let offset = Int(value(for: "--offset", in: arguments) ?? "") ?? 0
    let sortName = value(for: "--sort", in: arguments) ?? "name"
    let sort = SortKey(rawValue: sortName == "extension" ? "fileExtension" : sortName) ?? .name
    let ascending = !has("--descending", in: arguments)

    let options = QueryOptions(
        query: query,
        limit: limit,
        offset: offset,
        sort: sort,
        ascending: ascending
    )

    if let client = client(for: settings) {
        do {
            let response = try client.send(ControlRequest(
                command: "search",
                query: options.query,
                limit: options.limit,
                offset: options.offset,
                sort: options.sort,
                ascending: options.ascending
            ))
            guard response.ok else {
                fail(response.error?.message ?? "search failed")
            }
            let search = QueryResult(
                query: options.query,
                count: response.count ?? 0,
                total: response.total ?? 0,
                tookMS: response.tookMS ?? 0,
                truncated: (response.total ?? 0) > (response.count ?? 0),
                results: response.results ?? []
            )
            var withWarnings = search
            withWarnings.warnings = response.warnings ?? []
            printSearch(withWarnings, arguments)
            return
        } catch {
            printError("service unavailable, using archive: \(error.localizedDescription)")
        }
    }

    let store = loadStore(settings)
    let response = localEngine(settings).search(options, in: store)
    printSearch(response, arguments)
}

/// --json, --paths (one path per line; count and warnings on stderr, for scripts
/// and pipelines), or the human table.
private func printSearch(_ response: QueryResult, _ arguments: [String]) {
    if has("--json", in: arguments) {
        printJSON(response)
    } else if has("--paths", in: arguments) {
        for entry in response.results { print(entry.path) }
        var note = "\(response.total) results in \(String(format: "%.1f", response.tookMS)) ms"
        if response.total > response.count { note += ", printed \(response.count) (raise --limit)" }
        for warning in response.warnings { note += "; warning: \(warning)" }
        printError(note)
    } else {
        printTable(response)
    }
}

private func commandScan(_ arguments: [String], settings: Preferences) {
    let paths = positionals(arguments, optionsWithValues: ["--exclude"])
    let roots = (paths.isEmpty ? settings.roots : paths).map(Scanner.canonical)
    let excludes = settings.excludes + [value(for: "--exclude", in: arguments)].compactMap { $0 }
    var effective = settings
    effective.excludes = excludes

    if let client = client(for: settings) {
        do {
            let request = paths.isEmpty
                ? ControlRequest(command: "rebuild")
                : ControlRequest(command: "scan", paths: roots)
            let response = try client.send(request)
            guard response.ok else { fail(response.error?.message ?? "index failed") }
            print(response.message ?? "scanned")
            return
        } catch {
            printError("service unavailable, indexing locally: \(error.localizedDescription)")
        }
    }

    var updated = settings
    updated.roots = roots
    if !excludes.isEmpty { updated.excludes = excludes }
    let directory = SnapshotLocation.fresh(in: updated.dataDirectory)
    var meta = SnapshotMeta()
    meta.eventId = ChangeWatcher.currentEventId
    meta.rulesFingerprint = (updated.roots + [updated.excludeRules.fingerprint]).joined(separator: "\u{1d}")
    meta.devices = roots.map(ChangeWatcher.volumeUUID(for:))
    do {
        try updated.ensureDirectories()
        try updated.save()
        let stats = try IndexStore.scan(roots: roots, rules: effective.excludeRules, into: directory, meta: meta)
        try SnapshotLocation.publish(directory, in: updated.dataDirectory)
        print("scanned \(stats.entries) entries in \(String(format: "%.1f", stats.duration))s")
        if stats.unreadable > 0 {
            printError("\(stats.unreadable) folders could not be read")
        }
    } catch {
        fail("unable to save index: \(error)")
    }
}

/// Engine with the user's scopes (no service running).
private func localEngine(_ settings: Preferences) -> QueryEngine {
    let engine = QueryEngine()
    engine.setScopes(Preferences.builtInScopes.merging(settings.scopes) { _, user in user })
    return engine
}

/// Maps the current snapshot read-only (no service running).
private func loadStore(_ settings: Preferences) -> IndexStore {
    let store = IndexStore()
    guard let directory = SnapshotLocation.current(in: settings.dataDirectory) else {
        fail("no index in \(settings.dataDirectory); run `quoll scan <paths>` first")
    }
    do {
        try store.write { try store.adopt(directory: directory) }
    } catch {
        fail("index unreadable (\(error)); run `quoll scan` again")
    }
    return store
}

private func commandStatus(_ arguments: [String], settings: Preferences) {
    if let client = client(for: settings) {
        do {
            let response = try client.send(ControlRequest(command: "status"))
            guard let status = response.status else { fail("no status") }
            if has("--json", in: arguments) {
                printJSON(status)
            } else {
                print("files:        \(status.files)")
                print("directories:  \(status.directories)")
                print("roots:        \(status.roots.joined(separator: ", "))")
                print("last scan: \(status.lastScan.map { dateString($0) } ?? "never")")
                print("archive:     \(ByteCountFormatter.string(fromByteCount: status.catalogBytes, countStyle: .file))")
                print("control:      \(status.controlPath)")
            }
            return
        } catch {
            printError("service unavailable: \(error.localizedDescription)")
        }
    }

    let store = IndexStore()
    let directory = SnapshotLocation.current(in: settings.dataDirectory)
    if let directory { try? store.write { try store.adopt(directory: directory) } }
    let status = CatalogStatus(
        files: store.liveFiles,
        directories: store.liveFolders,
        roots: settings.roots,
        lastScan: directory == nil ? nil : store.meta.written,
        catalogBytes: SnapshotLocation.bytes(of: directory),
        controlPath: settings.controlPath,
        uptime: 0
    )
    if has("--json", in: arguments) {
        printJSON(status)
    } else {
        print("files:        \(status.files)")
        print("directories:  \(status.directories)")
        print("roots:        \(status.roots.joined(separator: ", "))")
        print("last scan: \(status.lastScan.map { dateString($0) } ?? "never")")
        print("archive:     \(ByteCountFormatter.string(fromByteCount: status.catalogBytes, countStyle: .file))")
        print("control:      \(status.controlPath) (service not running)")
    }
}

private func commandOpen(_ arguments: [String], settings: Preferences, reveal: Bool) {
    guard let path = positionals(arguments, optionsWithValues: []).first else {
        fail("\(reveal ? "reveal" : "open") requires a path")
    }
    if let client = client(for: settings) {
        do {
            let response = try client.send(ControlRequest(command: reveal ? "reveal" : "open", path: path))
            guard response.ok else { fail(response.error?.message ?? "operation failed") }
            return
        } catch {
            printError("service unavailable: \(error.localizedDescription)")
        }
    }
    if reveal {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    } else {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}

private func commandExport(_ arguments: [String], settings: Preferences) {
    let format = ReportFormat(rawValue: value(for: "--format", in: arguments) ?? "json") ?? .json
    let query = positionals(arguments, optionsWithValues: ["--format", "--output"]).joined(separator: " ")

    let data: Data
    if let client = client(for: settings) {
        do {
            let response = try client.send(ControlRequest(command: "export", query: query, format: format.rawValue))
            guard response.ok, let text = response.data else {
                fail(response.error?.message ?? "export failed")
            }
            data = Data(text.utf8)
        } catch {
            printError("service unavailable, exporting from archive: \(error.localizedDescription)")
            data = exportLocally(query: query, format: format, settings: settings)
        }
    } else {
        data = exportLocally(query: query, format: format, settings: settings)
    }

    if let output = value(for: "--output", in: arguments) {
        do {
            try data.write(to: URL(fileURLWithPath: output), options: .atomic)
            print("wrote \(data.count) bytes to \(output)")
        } catch {
            fail("unable to write \(output): \(error.localizedDescription)")
        }
    } else {
        FileHandle.standardOutput.write(data)
    }
}

private func exportLocally(query: String, format: ReportFormat, settings: Preferences) -> Data {
    let store = loadStore(settings)
    let response = localEngine(settings).search(
        QueryOptions(query: query, limit: 0, sort: .path, ascending: true),
        in: store
    )
    return ReportWriter.export(response.results, format: format)
}

private func commandServe(_ arguments: [String], settings: Preferences) {
    var updated = settings
    if has("--http", in: arguments) {
        updated.http.enabled = true
        if let port = Int(value(for: "--port", in: arguments) ?? "") {
            updated.http.port = port
        }
        if let username = value(for: "--username", in: arguments) {
            updated.http.username = username
        }
        if let password = value(for: "--password", in: arguments) {
            updated.http.password = password
        }
        if let root = value(for: "--root", in: arguments) {
            updated.http.root = root
        }
    }
    do {
        try updated.save()
    } catch {
        printError("unable to save settings: \(error.localizedDescription)")
    }

    let service = QuollService(settings: updated)
    do {
        try service.start(performInitialScan: !has("--no-scan", in: arguments))
    } catch {
        fail("unable to start service: \(error.localizedDescription)")
    }

    let signalQueue = DispatchQueue(label: "quoll.signals")
    var sources: [DispatchSourceSignal] = []
    for signalNumber in [SIGINT, SIGTERM] {
        signal(signalNumber, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: signalQueue)
        source.setEventHandler {
            service.stop()
            exit(0)
        }
        source.resume()
        sources.append(source)
    }

    print("Quoll service running")
    print("control: \(updated.controlPath)")
    if updated.http.enabled {
        print("web:     http://127.0.0.1:\(updated.http.port)/search?q=")
    }
    fflush(stdout)

    dispatchMain()
}

private func commandSettings(_ arguments: [String], settings: Preferences) {
    var updated = settings
    var changed = false

    if has("--show", in: arguments) || arguments.isEmpty {
        printJSON(updated)
        return
    }
    if let root = value(for: "--add-root", in: arguments) {
        let normalized = Scanner.canonical(root)
        if !updated.roots.contains(normalized) {
            updated.roots.append(normalized)
            changed = true
        }
    }
    if let root = value(for: "--remove-root", in: arguments) {
        let normalized = Scanner.canonical(root)
        updated.roots.removeAll { $0 == normalized }
        changed = true
    }
    if let exclude = value(for: "--exclude", in: arguments) {
        if !updated.excludes.contains(exclude) {
            updated.excludes.append(exclude)
            changed = true
        }
    }
    if let exclude = value(for: "--remove-exclude", in: arguments) {
        updated.excludes.removeAll { $0 == exclude }
        changed = true
    }
    if has("--clear-excludes", in: arguments) {
        updated.excludes.removeAll()
        changed = true
    }
    if let include = value(for: "--include", in: arguments) {
        if !updated.includes.contains(include) {
            updated.includes.append(include)
            changed = true
        }
    }
    if let include = value(for: "--remove-include", in: arguments) {
        updated.includes.removeAll { $0 == include }
        changed = true
    }
    if let hotkey = value(for: "--hotkey", in: arguments) {
        updated.hotkey = hotkey
        changed = true
    }
    if let drives = value(for: "--external-drives", in: arguments) {
        updated.indexExternalVolumes = ["on", "yes", "true", "1"].contains(drives.lowercased())
        changed = true
    }
    if let login = value(for: "--open-at-login", in: arguments) {
        updated.openAtLogin = ["on", "yes", "true", "1"].contains(login.lowercased())
        changed = true
    }
    if has("--no-default-excludes", in: arguments) {
        updated.useDefaultExcludes = false
        changed = true
    }
    if has("--default-excludes", in: arguments) {
        updated.useDefaultExcludes = true
        changed = true
    }

    if changed {
        do {
            try updated.save()
            printJSON(updated)
        } catch {
            fail("unable to save settings: \(error.localizedDescription)")
        }
    } else {
        printJSON(updated)
    }
}

private func usage() {
    print("""
    quoll — macOS filename search

    USAGE
      quoll find <query> [--limit N] [--offset N] [--sort name|path|folder|size|modified|created|extension|level|opened]
                          [--descending] [--json | --paths] [--pattern] [--exact-case]
      quoll scan [paths...] [--exclude PATTERN]
      quoll rebuild
      quoll status [--json]
      quoll serve [--http] [--port N] [--username U] [--password P] [--no-scan]
      quoll open <path>
      quoll reveal <path>
      quoll export [query] [--format json|csv|tsv] [--output FILE]
      quoll settings [--show] [--add-root PATH] [--remove-root PATH]
                     [--exclude PATTERN] [--remove-exclude PATTERN] [--clear-excludes]
                     [--include PATTERN] [--remove-include PATTERN]
                     [--no-default-excludes] [--default-excludes]
                     [--open-at-login on|off] [--external-drives on|off]   applied when the app starts
                     [--hotkey SPEC]   e.g. super+s (⌃⌥⌘S), hyper+s (⌃⌥⇧⌘S); restart the app
      quoll show [query]   bring up the search window (Quoll.app must be running)
      quoll help

    GLOBAL
      --data-dir PATH   override the application-support directory

    QUERY SYNTAX
      foo bar           AND
      foo|bar           OR
      !foo, -foo        NOT
      "foo bar"         phrase
      ending:swift      file extension
      kind:file         files only            kind:folder   folders only
      bytes:>1mb        size comparison
      changed:today     modification date
      made:2024-01..2024-06
      starts:Report     name starts with
      ends:.pdf         name ends with
      under:src         inside a folder
      path:src          path contains
      pattern:^v[0-9]+  regular expression
      level:>2          path depth
      blank:            empty files
    """)
}

// MARK: - Entry point

var arguments = Array(CommandLine.arguments.dropFirst())
var dataDirectory: String?
if let index = arguments.firstIndex(of: "--data-dir"), index + 1 < arguments.count {
    dataDirectory = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
}

guard let command = arguments.first else {
    usage()
    exit(0)
}
let rest = Array(arguments.dropFirst())

switch command {
case "show":
    let client = ControlClient(controlPath: openSettings(dataDirectory: dataDirectory).controlPath)
    let showQuery = rest.isEmpty ? nil : rest.joined(separator: " ")
    guard let reply = try? client.send(ControlRequest(command: "show", query: showQuery)), reply.ok else {
        fail("Quoll.app is not running")
    }
    print(reply.message ?? "shown")
case "search", "find":
    commandSearch(rest, settings: openSettings(dataDirectory: dataDirectory))
case "scan", "add":
    commandScan(rest, settings: openSettings(dataDirectory: dataDirectory))
case "rebuild":
    commandScan(rest, settings: openSettings(dataDirectory: dataDirectory))
case "status", "info":
    commandStatus(rest, settings: openSettings(dataDirectory: dataDirectory))
case "serve":
    commandServe(rest, settings: openSettings(dataDirectory: dataDirectory))
case "open":
    commandOpen(rest, settings: openSettings(dataDirectory: dataDirectory), reveal: false)
case "reveal":
    commandOpen(rest, settings: openSettings(dataDirectory: dataDirectory), reveal: true)
case "export":
    commandExport(rest, settings: openSettings(dataDirectory: dataDirectory))
case "settings":
    commandSettings(rest, settings: openSettings(dataDirectory: dataDirectory))
case "help", "--help", "-h":
    usage()
default:
    fail("unknown command '\(command)' (try `quoll help`)")
}
