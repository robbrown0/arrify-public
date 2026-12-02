/// Reserve both paging controls before adding content. A restrictive vehicle
/// must never silently discard an item or the only way to reach the next page.
enum CarPlayListPage {
    static func capacity(limit: Int, actions: Int = 0) -> Int? {
        guard actions>=0, limit>actions, limit-actions>2 else { return nil }
        return min(40,limit-actions-2)
    }
}
