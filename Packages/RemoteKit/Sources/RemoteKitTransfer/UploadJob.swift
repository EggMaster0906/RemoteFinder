import Foundation
import RemoteKitCore
import RemoteKitSession
import RemoteKitSSH

struct UploadJob: Sendable {
    struct Result: Sendable {
        let path: RemotePath
        var skipped = false
        var warning: String?
    }

    let local: URL
    let directory: RemotePath
    let target: RemotePath
    let resolveConflict: @Sendable (UploadConflict) async throws -> UploadConflict.Resolution
    let remoteDidChange: @Sendable () async -> Void

    func perform(_ plan: UploadPlan, using transport: any SFTPTransport, counter: ProgressCounter,
                 concurrency: Int) async throws -> Result {
        let canonical = try await transport.realpath(directory)
        try RemoteFileOperations.validateDirectory(canonical)
        guard let name = target.lastComponent else { throw RemoteFileOperationError.invalidLocation(target.displayString) }
        let job = UploadJob(local: local, directory: canonical, target: canonical.appending(name),
                            resolveConflict: resolveConflict, remoteDidChange: remoteDidChange)
        return try await job.stageAndPublish(plan, using: transport, counter: counter, concurrency: concurrency)
    }

    private func stageAndPublish(_ plan: UploadPlan, using transport: any SFTPTransport, counter: ProgressCounter,
                                 concurrency: Int) async throws -> Result {
        let existing = try await RemoteFileOperations.entry(at: target, using: transport)
        let resolution = try await resolve(existing, isDirectory: plan.isDirectory)
        if resolution == .skip { return Result(path: target, skipped: true) }
        try Task.checkCancellation()
        let staging = try await RemoteFileOperations.makeStagingDirectory(in: directory, using: transport)
        let staged = staging.appending(try RemoteFileOperations.name("incoming", on: directory.platform))
        do {
            try await plan.write(to: staged, using: transport, counter: counter, concurrency: concurrency)
            let latest = try await RemoteFileOperations.entry(at: target, using: transport)
            let choice = latest == existing ? resolution : try await resolve(latest, isDirectory: plan.isDirectory)
            try Task.checkCancellation()
            // 發布分成多個 SFTP 請求。開始後要完成發布或回復舊名稱，避免取消打斷回復。
            return try await Task.detached {
                var result = try await publish(staged, in: staging, existing: latest, choice: choice,
                                               isDirectory: plan.isDirectory, using: transport)
                do {
                    try await clean(staging, using: transport)
                } catch {
                    result.warning = recoveryError(staging, error).localizedDescription
                }
                return result
            }.value
        } catch {
            if case RemoteFileOperationError.recoveryNeeded = error { throw error }
            let cleaned = await Task.detached {
                do {
                    try await clean(staging, using: transport)
                    return true
                } catch {
                    return false
                }
            }.value
            guard cleaned else { throw recoveryError(staging, error) }
            throw error
        }
    }

    private func resolve(_ item: RemoteItem?, isDirectory: Bool) async throws -> UploadConflict.Resolution? {
        guard let item else { return nil }
        return try await resolveConflict(UploadConflict(existing: item, incomingIsDirectory: isDirectory))
    }

    private func publish(_ staged: RemotePath, in staging: RemotePath, existing: RemoteItem?,
                         choice: UploadConflict.Resolution?, isDirectory: Bool,
                         using transport: any SFTPTransport) async throws -> Result {
        switch choice {
        case .skip:
            return Result(path: target, skipped: true)
        case .keepBoth:
            let path = try await availableName(isDirectory: isDirectory, using: transport)
            try await transport.rename(staged, to: path)
            return Result(path: path)
        case .replace:
            guard let existing, try await RemoteFileOperations.entry(at: target, using: transport) == existing else {
                throw RemoteFileOperationError.changed(target.displayString)
            }
            _ = try await RemoteFileOperations.deletionPlan(for: existing, using: transport)
            let backup = staging.appending(try RemoteFileOperations.name("original", on: directory.platform))
            do {
                try await transport.rename(existing.path, to: backup)
            } catch {
                // 斷線時無法確定改名是否已生效，保留暫存區供復原。
                throw recoveryError(staging, error)
            }
            do {
                try await transport.rename(staged, to: target)
            } catch let publishError {
                do {
                    try await transport.rename(backup, to: existing.path)
                } catch {
                    throw recoveryError(staging, error)
                }
                throw publishError
            }
            return Result(path: target)
        case nil:
            try await transport.rename(staged, to: target)
            return Result(path: target)
        }
    }

    private func availableName(isDirectory: Bool, using transport: any SFTPTransport) async throws -> RemotePath {
        let entries = try await transport.listDirectory(directory)
        let names = entries.compactMap { entry -> RemoteName? in
            guard case let .item(item) = entry else { return nil }
            return item.name
        }
        let ext = isDirectory ? "" : local.pathExtension
        for n in 2...10_000 {
            let numbered = TransferEngine.numberedName(local.lastPathComponent, extension: ext, number: n) {
                directory.platform == .windows ? $0.utf16.count : $0.utf8.count
            }
            let name = try RemoteFileOperations.name(numbered, on: directory.platform)
            if !names.contains(where: { RemoteFileOperations.namesMatch($0, name, on: directory.platform) }) {
                return directory.appending(name)
            }
        }
        throw RemoteFileOperationError.alreadyExists(target.displayString)
    }

    private func clean(_ staging: RemotePath, using transport: any SFTPTransport) async throws {
        let root = RemoteItem(path: staging, kind: .directory, size: nil, modified: nil, permissions: nil)
        let plan = try await RemoteFileOperations.deletionPlan(for: root, using: transport)
        try await RemoteFileOperations.remove(plan, using: transport)
    }

    private func recoveryError(_ staging: RemotePath, _ error: any Error) -> RemoteFileOperationError {
        .recoveryNeeded(path: staging.displayString, message: error.localizedDescription)
    }
}
