import Foundation
import PlainsayCore
import Testing
@testable import PlainsayApp

@MainActor
struct ModelCacheListingTests {
    @Test("A slow scan cannot restore a deleted model after a newer scan")
    func staleScan() async {
        let listing = ModelCacheListing()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (finish, release) = AsyncStream<Void>.makeStream()
        let old = Task {
            await listing.refresh {
                signal.finish()
                for await _ in finish {}
                return [CachedOnDeviceModel(model: .baseEN, directory: URL(fileURLWithPath: "/tmp"), sizeBytes: 1)]
            }
        }
        for await _ in started {}
        await listing.refresh { [] }
        release.finish()
        await old.value
        #expect(listing.models.isEmpty)
    }

    @Test("Changing selection dismisses an error even if the operation fails later")
    func staleError() async {
        let listing = ModelCacheListing()
        await listing.remove { throw CocoaError(.fileWriteUnknown) }
        #expect(listing.removalError != nil)
        await listing.remove {
            listing.clearRemovalError()
            throw CocoaError(.fileWriteUnknown)
        }
        #expect(listing.removalError == nil)
    }
}
