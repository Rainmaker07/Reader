import Foundation

/// A Paperback extension's settings screen, flattened by `paperback-shim.js` into one shape for both API versions.
struct PaperbackForm: Decodable {
    var ref: String?
    var title: String?
    /// Set when the form only applies its edits once the user confirms.
    var submitRef: String?
    var sections: [PaperbackFormSection]

    var isEmpty: Bool { sections.allSatisfy { $0.rows.isEmpty } }
}

struct PaperbackFormSection: Decodable {
    var id: String
    var header: String?
    var footer: String?
    var rows: [PaperbackFormRow]
}

struct PaperbackFormOption: Decodable, Hashable {
    var id: String
    var title: String
}

struct PaperbackFormRow: Decodable {
    var id: String
    /// toggle, text, select, stepper, button, nav, link or label.
    var kind: String
    var title: String
    var subtitle: String?
    var flag: Bool?
    var text: String?
    var number: Double?
    var selected: [String]?
    var options: [PaperbackFormOption]?
    var multi: Bool?
    var secure: Bool?
    var min: Double?
    var max: Double?
    var step: Double?
    var ref: String?
    var url: String?
    /// A nested page, built by the extension when it is opened.
    var formRef: String?
}
