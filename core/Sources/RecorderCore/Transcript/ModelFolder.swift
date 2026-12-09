import Foundation

/// A model's own folder under the app's `Models` folder, which every engine shares.
public enum ModelFolder {
    /// `base` joined with `path`, when that folder exists. Throws when a folder on the way down from `base` is a symbolic
    /// link or not a folder: deleting through it could reach another model's files or files outside `base`.
    public static func existing(_ path: [String], in base: URL) throws -> URL? {
        let refusal = TranscriberError.engine("\(path.joined(separator: "/")) is a link or not a folder, so nothing was deleted")
        var url = base
        for name in path {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw refusal }
            url.appendPathComponent(name)
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            guard values.isSymbolicLink == false, values.isDirectory == true else { throw refusal }
        }
        return url
    }

    /// Whether the folder at `path` under `base` holds anything.
    public static func holdsFiles(_ path: [String], in base: URL) -> Bool {
        let folder = path.reduce(base) { $0.appendingPathComponent($1) }
        return !((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty
    }
}
