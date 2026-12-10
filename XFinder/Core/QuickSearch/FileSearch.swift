import Foundation
import AppKit

/// Tìm file theo tên qua `NSMetadataQuery` — API native chạy thẳng trên index Spotlight.
/// Dùng icon cache lười (`AppLauncher.shared.cachedIcon`) và gắn hành động phụ `⌘↵` Hiện trong Finder + `⌘C` chép đường dẫn.
final class FileSearch: Sendable {
    static let shared = FileSearch()
    private init() {}

    func search(query: String, limit: Int = 10) async -> [QuickSearchResult] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        let predicate = NSPredicate(format: "kMDItemFSName CONTAINS[c] %@", q)
        return await Self.metadataResults(predicate: predicate, limit: limit)
    }

    private static func metadataResults(predicate: NSPredicate, limit: Int) async -> [QuickSearchResult] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let query = NSMetadataQuery()
                query.predicate = predicate
                query.searchScopes = [NSHomeDirectory()]
                var token: NSObjectProtocol?
                var done = false

                let finish = {
                    guard !done else { return }
                    done = true
                    query.stop()
                    if let token { NotificationCenter.default.removeObserver(token) }
                    let items = query.results.prefix(limit).compactMap { item -> QuickSearchResult? in
                        guard let path = (item as? NSMetadataItem)?
                            .value(forAttribute: NSMetadataItemPathKey) as? String
                        else { return nil }
                        let url = URL(fileURLWithPath: path)
                        let icon = AppLauncher.shared.cachedIcon(forPath: path)
                        return QuickSearchResult(
                            type: .file,
                            title: url.lastPathComponent,
                            subtitle: path,
                            icon: icon,
                            matchScore: 620,
                            primaryActionLabelKey: "Mở",
                            secondaryActionLabelKey: "Hiện trong Finder",
                            copyValue: path,
                            action: { NSWorkspace.shared.open(url) },
                            secondaryAction: { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        )
                    }
                    continuation.resume(returning: items)
                }

                token = NotificationCenter.default.addObserver(
                    forName: .NSMetadataQueryDidFinishGathering, object: query, queue: nil
                ) { _ in finish() }

                query.start()
                let deadline = Date(timeIntervalSinceNow: 1.0)
                while !done && Date() < deadline {
                    RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.04))
                }
                finish()
            }
        }
    }
}
