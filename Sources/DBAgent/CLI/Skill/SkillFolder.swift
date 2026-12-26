import Darwin
import Foundation

/// An open folder of skills, and the one entry of it that is ours. Everything goes through descriptors, so nothing that changes meanwhile
/// leads to another place.
struct SkillFolder {
    enum Link {
        case missing, ours
        /// Both folders are the same one, because the user joined them.
        case notNeeded
    }

    static let fileName = "SKILL.md"
    private static let name = AgentSkill.name
    /// Much more than any version of the skill. Whatever is larger is something else.
    private static let maximumSize = 1024 * 1024

    private let path: String
    private let owner: OwnedDescriptor
    private var folder: Int32 { owner.file.rawValue }
    private var entry: String { (path == "/" ? "" : path) + "/" + Self.name }
    private var file: String { entry + "/" + Self.fileName }

    /// `nil` when it does not exist.
    init?(_ url: URL) throws(SkillInstallerError) {
        path = Self.folderPath(url)
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return nil
            // It is a file, or there is one on the way to it.
            case ENOTDIR where access(path, F_OK) == 0: throw .blocked(path: path)
            case ENOTDIR: throw Self.failure(ENOTDIR, path)
            default: throw Self.failure(errno, path)
            }
        }
        owner = OwnedDescriptor(descriptor)
    }

    init(creating url: URL) throws(SkillInstallerError) {
        if let existing = try SkillFolder(url) {
            self = existing
            return
        }
        let path = Self.folderPath(url)
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch {
            let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            throw .failed(path: path, reason: cause?.domain == NSPOSIXErrorDomain ? SystemError(code: Int32(cause?.code ?? 0)).message : "It cannot be created")
        }
        guard let created = try SkillFolder(url) else { throw .failed(path: path, reason: SystemError(code: ENOENT).message) }
        self = created
    }

    static func path(_ url: URL) -> String { url.path(percentEncoded: false) }

    /// Without a slash at the end, which would say that a file is a folder.
    private static func folderPath(_ url: URL) -> String {
        let path = path(url)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: File

    /// `nil` when there is no file. Throws `blocked` when it is not ours.
    func origin() throws(SkillInstallerError) -> SealedSkill.Origin? {
        guard let skill = try openEntry() else { return nil }
        // Opening a pipe would wait for somebody to write to it.
        let descriptor = openat(skill.file.rawValue, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return nil
            case ELOOP: throw .blocked(path: file)
            default: throw Self.failure(errno, file)
            }
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw .blocked(path: file) }
        let data: Data?
        do { data = try Streams.read(descriptor, limit: Self.maximumSize) } catch { throw .failed(path: file, reason: error.message) }
        guard let text = data.flatMap({ String(validating: $0, as: UTF8.self) }), let origin = SealedSkill.origin(of: text) else { throw .blocked(path: file) }
        return origin
    }

    /// Readers find the old file or the new one, never a part.
    func write(_ text: String, replacing: Bool) throws(SkillInstallerError) {
        let isNew = mkdirat(folder, Self.name, 0o755) == 0
        guard isNew || errno == EEXIST else { throw Self.failure(errno, entry) }
        guard let skill = try openEntry() else { throw Self.failure(errno, entry) }
        let partial = ".\(Self.fileName).\(UUID().uuidString)"
        do throws(SkillInstallerError) {
            let descriptor = openat(skill.file.rawValue, partial, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw Self.failure(errno, file) }
            defer { close(descriptor) }
            do { try Streams.write(text, to: descriptor) } catch { throw SkillInstallerError.failed(path: file, reason: error.message) }
            fsync(descriptor)
            try rename(partial, in: skill.file.rawValue, replacing: replacing)
        } catch {
            unlinkat(skill.file.rawValue, partial, 0)
            if isNew { unlinkat(folder, Self.name, AT_REMOVEDIR) }
            throw error
        }
    }

    private func rename(_ partial: String, in skill: Int32, replacing: Bool) throws(SkillInstallerError) {
        if !replacing {
            if renameatx_np(skill, partial, skill, Self.fileName, UInt32(RENAME_EXCL)) == 0 { return }
            if errno == EEXIST { throw .blocked(path: file) }
            // Not every disk can do it in one step.
            guard errno == ENOTSUP || errno == EINVAL else { throw Self.failure(errno, file) }
            guard faccessat(skill, Self.fileName, F_OK, AT_SYMLINK_NOFOLLOW) != 0 else { throw .blocked(path: file) }
        }
        guard renameat(skill, partial, skill, Self.fileName) == 0 else { throw Self.failure(errno, file) }
    }

    /// The folder of the skill stays if it has something else.
    func remove() throws(SkillInstallerError) {
        guard let skill = try openEntry() else { return }
        guard unlinkat(skill.file.rawValue, Self.fileName, 0) == 0 || errno == ENOENT else { throw Self.failure(errno, file) }
        guard unlinkat(folder, Self.name, AT_REMOVEDIR) == 0 || errno == ENOTEMPTY || errno == EEXIST else { throw Self.failure(errno, entry) }
    }

    private func openEntry() throws(SkillInstallerError) -> OwnedDescriptor? {
        let descriptor = openat(folder, Self.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor < 0 else { return OwnedDescriptor(descriptor) }
        switch errno {
        case ENOENT: return nil
        // A link, or a file.
        case ELOOP, ENOTDIR: throw .blocked(path: entry)
        default: throw Self.failure(errno, entry)
        }
    }

    // MARK: Link

    /// What the entry of this folder is, when it should lead to the skill in another folder of skills.
    ///
    /// - Parameter target: `nil` when it does not exist, and then `url` says where it would be.
    func link(to target: SkillFolder?, at url: URL) throws(SkillInstallerError) -> Link {
        var mine = stat(), other = stat()
        if let target, fstat(folder, &mine) == 0, fstat(target.folder, &other) == 0, mine.st_dev == other.st_dev, mine.st_ino == other.st_ino { return .notNeeded }

        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let count = buffer.withUnsafeMutableBytes { readlinkat(folder, Self.name, $0.baseAddress, $0.count) }
        guard count >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case EINVAL: throw .blocked(path: entry)
            default: throw Self.failure(errno, entry)
            }
        }
        // The usual one, or another way to write the same place.
        if String(decoding: buffer[..<count], as: UTF8.self) == destination(target, Self.path(url)) { return .ours }
        if let target, fstatat(folder, Self.name, &mine, 0) == 0, fstatat(target.folder, Self.name, &other, AT_SYMLINK_NOFOLLOW) == 0,
           mine.st_dev == other.st_dev, mine.st_ino == other.st_ino { return .ours }
        throw .blocked(path: entry)
    }

    func createLink(to target: SkillFolder) throws(SkillInstallerError) {
        guard symlinkat(destination(target, target.path), folder, Self.name) != 0 else { return }
        throw errno == EEXIST ? .blocked(path: entry) : Self.failure(errno, entry)
    }

    func removeLink() throws(SkillInstallerError) {
        guard unlinkat(folder, Self.name, 0) == 0 || errno == ENOENT else { throw Self.failure(errno, entry) }
    }

    /// Relative, for example `../../.agents/skills/makisql`, so it still works when the home folder moves. The system follows it from the real
    /// place of this folder, which is another one when a part of the path is a link.
    private func destination(_ target: SkillFolder?, _ usual: String) -> String {
        let start = (target == nil ? path : owner.path ?? path).split(separator: "/"), end = (target?.owner.path ?? usual).split(separator: "/")
        let shared = zip(start, end).prefix { $0 == $1 }.count
        return (Array(repeating: "..", count: start.count - shared) + end.dropFirst(shared).map(String.init) + [Self.name]).joined(separator: "/")
    }

    private static func failure(_ code: Int32, _ path: String) -> SkillInstallerError { .failed(path: path, reason: SystemError(code: code).message) }
}
