/// Reserve both paging controls before adding content. A restrictive vehicle
/// must never silently discard an item or the only way to reach the next page.
enum CarPlayListPage {
    static func capacity(limit: Int, actions: Int = 0) -> Int? {
        guard actions>=0, limit>actions, limit-actions>2 else { return nil }
        return min(40,limit-actions-2)
    }
    static func tileCapacity(limit: Int, imagesPerRow: Int) -> Int? {
        guard imagesPerRow>0, let rows=capacity(limit:limit) else { return nil }
        // Clamp before multiplying so unusual vehicle limits cannot overflow.
        return min(24,min(rows,24)*min(imagesPerRow,4))
    }
}
