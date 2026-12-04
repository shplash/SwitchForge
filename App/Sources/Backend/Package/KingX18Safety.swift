import Foundation

enum KingX18Safety {
    static let refusal = "King initialization is refused: ordinary x18/w18 instructions are not virtualized for Apple ARM64. Only the explicitly checked leaf and isolated CTR probe may execute."

    static let moduleBuildIDs: Set<String> = [
        "387e9a52a10ac682bd84858284d2eff7",
        "ee65f65be0d5598bbaaf526bb3b73d37",
        "2f5694318530ec9fd5cd249c555061d6",
        "ab62fe8edd07a6a293f885d54359e559",
        "0023a1b06130cd795f7bc4613772af0a"
    ]

    static func requiresQuarantine(buildID: String) -> Bool {
        moduleBuildIDs.contains(buildID.lowercased())
    }
}
