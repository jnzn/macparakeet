import Foundation
import Sparkle

@MainActor
final class PDXUpdateController: NSObject, SPUUpdaterDelegate {
    private let isBusy: () -> Bool
    private var controller: SPUStandardUpdaterController?

    init(isBusy: @escaping () -> Bool) {
        self.isBusy = isBusy
        super.init()
    }

    static func isConfigured(bundle: Bundle = .main) -> Bool {
        guard bundle.bundleIdentifier == "com.macparakeet.pdx",
              let feedURL = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              URL(string: feedURL)?.scheme == "https",
              let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        else { return false }
        return Data(base64Encoded: key)?.count == 32
    }

    func start() {
        guard Self.isConfigured(), controller == nil else { return }
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil
        )
        controller = updaterController
        updaterController.startUpdater()
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if isBusy() {
            throw NSError(
                domain: "com.macparakeet.pdx.updates", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Finish recording or transcribing before checking for updates."]
            )
        }
    }

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        guard isBusy() else { return false }
        Task { @MainActor in
            while isBusy() {
                try? await Task.sleep(for: .milliseconds(500))
            }
            installHandler()
        }
        return true
    }
}
