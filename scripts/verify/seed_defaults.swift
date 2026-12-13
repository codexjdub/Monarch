// Gives the Monarch test copy a fresh settings domain whose only shortcuts
// are the fixture folders. Usage: seed_defaults.swift <domain> <folder>...
import Foundation
let args = CommandLine.arguments
let domain = args[1]
let blobs = args.dropFirst(2).map {
    try! URL(fileURLWithPath: $0).bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
}
UserDefaults.standard.removePersistentDomain(forName: domain)
UserDefaults.standard.setPersistentDomain(["savedFolderBookmarks": blobs], forName: domain)
print("seeded \(domain) with \(blobs.count) shortcuts")
