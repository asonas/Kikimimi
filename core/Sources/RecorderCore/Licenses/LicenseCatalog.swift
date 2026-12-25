import Foundation

public struct LicenseCatalog: Sendable {
    public struct Inventory: Decodable, Sendable {
        public struct Package: Decodable, Sendable {
            public let identity: String
            public let name: String
            public let version: String
            public let revision: String
            public let url: URL
            public let texts: [Text]
        }
        public struct Text: Decodable, Sendable {
            public let name: String
            public let license: String
            public let source: String
            public let from: String?
            public let through: String?
            public let matching: String?
            public var isExcerpt: Bool { from != nil || through != nil || matching != nil }
        }
        public struct Exclusion: Decodable, Sendable {
            public let identity: String
            public let module: String
            public let reason: String
        }
        public let packages: [Package]
        public let notInApp: [Exclusion]
    }

    public struct Document: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let license: String?
        public let version: String?
        public let packageURL: URL?
        public let packageName: String?
        public let source: String
        public let isExcerpt: Bool
        public let subtitle: String?
        private let file: URL

        fileprivate init(id: String, title: String, license: String?, version: String? = nil,
                         packageURL: URL? = nil, packageName: String? = nil, source: String, isExcerpt: Bool = false,
                         subtitle: String? = nil, file: URL) {
            self.id = id
            self.title = title
            self.license = license
            self.version = version
            self.packageURL = packageURL
            self.packageName = packageName
            self.source = source
            self.isExcerpt = isExcerpt
            self.subtitle = subtitle
            self.file = file
        }

        public func readText() throws -> String { try String(contentsOf: file, encoding: .utf8) }
    }

    public struct Section: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let documents: [Document]
    }
    public let inventory: Inventory
    public let sections: [Section]
    public var documents: [Document] { sections.flatMap(\.documents) }

    public init(resources: URL, licenses: URL? = nil) throws {
        let licenses = licenses ?? resources.appendingPathComponent("Licenses")
        inventory = try JSONDecoder().decode(Inventory.self, from: Data(contentsOf: licenses.appendingPathComponent("licenses.json")))
        var sections = [Section(id: "kikimimi", title: "Kikimimi", documents: [
            Document(id: "LICENSE", title: "Kikimimi", license: "Apache-2.0", source: "LICENSE",
                     file: resources.appendingPathComponent("LICENSE")),
            Document(id: "NOTICE", title: "NOTICE", license: nil, source: "NOTICE",
                     subtitle: "同梱ソフトウェアとモデルの一覧", file: resources.appendingPathComponent("NOTICE")),
        ])]
        for package in inventory.packages {
            let documents = package.texts.map { text in
                let path = package.identity + "/" + text.source + (text.isExcerpt ? ".txt" : "")
                return Document(id: "Licenses/" + path, title: text.name, license: text.license,
                                version: package.version, packageURL: package.url, packageName: package.name, source: text.source,
                                isExcerpt: text.isExcerpt, file: licenses.appendingPathComponent(path))
            }
            sections.append(Section(id: package.identity, title: package.name + " " + package.version, documents: documents))
        }
        self.sections = sections
    }
}
