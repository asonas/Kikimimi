import Foundation
import Testing
@testable import RecorderCore

private func repositoryCatalog() throws -> (URL, LicenseCatalog) {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let catalog = try LicenseCatalog(resources: root, licenses: root.appendingPathComponent("App/Licenses"))
    return (root, catalog)
}

@Test func everyLicenseDocumentCanBeRead() throws {
    let (_, catalog) = try repositoryCatalog()
    for document in catalog.documents {
        #expect(try !document.readText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(document.id)")
    }
}

@Test func licenseDocumentIDsAreUnique() throws {
    let (_, catalog) = try repositoryCatalog()
    #expect(Set(catalog.documents.map(\.id)).count == catalog.documents.count)
}

@Test func everyCorePinHasItsLicenseTexts() throws {
    let (root, catalog) = try repositoryCatalog()
    struct Resolved: Decodable {
        struct Pin: Decodable {
            struct State: Decodable { let version: String; let revision: String }
            let identity: String
            let state: State
        }
        let pins: [Pin]
    }
    let resolved = try JSONDecoder().decode(Resolved.self, from: Data(contentsOf: root.appendingPathComponent("core/Package.resolved")))
    for pin in resolved.pins {
        let package = catalog.inventory.packages.first { $0.identity == pin.identity }
        let exclusion = catalog.inventory.notInApp.first { $0.identity == pin.identity }
        if exclusion != nil { continue }
        let version = package?.version
        let revision = package?.revision
        #expect(version == pin.state.version && revision == pin.state.revision,
                "\(pin.identity): App/Licenses has the texts of \(version ?? "no version"), core/Package.resolved has \(pin.state.version). Build the app and run the scripts/licenses.py command that its \"Check license texts\" step prints")
    }
}
