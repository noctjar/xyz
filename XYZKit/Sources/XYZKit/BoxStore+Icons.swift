import os

extension BoxStore {
    /// The New Box form's Local icon becomes the created Box's. A failure here never undoes the create.
    func adoptNewBoxIcon(for id: String) {
        do {
            try icons.adopt(draftFor: id)
        } catch {
            Logger(subsystem: bundleIdentifier, category: "BoxStore").error("Attaching the New Box icon failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// A Box deleted from XYZ loses its Local icon and stored image once Zipbox no longer lists it.
    func dropIconsOfDeletedBoxes() {
        let listed = Set(boxes.map(\.id))
        for id in deletedFromXYZ where !listed.contains(id) {
            deletedFromXYZ.remove(id)
            do {
                try icons.remove(id)
            } catch {
                Logger(subsystem: bundleIdentifier, category: "BoxStore").error("Removing the Local icon of a deleted Box failed: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
