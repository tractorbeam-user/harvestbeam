import AppKit
import HarvestUI
import Observation
import Sparkle

/// In-app updates with Sparkle, from the appcast.xml on main (SUFeedURL in
/// the Info.plist written by scripts/build-app.sh). Sparkle checks once a day
/// in the background; the app menu and Preferences can check right away.
/// Harvestbeam draws the update window itself (UpdateDriver).
@MainActor @Observable
final class Updates: NSObject, NSMenuItemValidation, SPUUpdaterDelegate {
    /// False while a check is already running.
    private(set) var canCheck = false
    var checksAutomatically = true {
        didSet { updater?.automaticallyChecksForUpdates = checksAutomatically }
    }
    /// Download updates in the background and install them on quit, without asking.
    var installsAutomatically = false {
        didSet { updater?.automaticallyDownloadsUpdates = installsAutomatically }
    }

    @ObservationIgnored private var updater: SPUUpdater?
    @ObservationIgnored private var driver: UpdateDriver?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    override init() {
        super.init()
        // `swift run` builds have no Info.plist, so no feed: leave Sparkle off
        // rather than have it complain that it can't start.
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        let driver = UpdateDriver(updates: self)
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        do {
            try updater.start()
        } catch {
            NSLog("Harvestbeam: Sparkle didn't start: \(error)")
            return
        }
        self.driver = driver
        self.updater = updater
        checksAutomatically = updater.automaticallyChecksForUpdates
        installsAutomatically = updater.automaticallyDownloadsUpdates
        observation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheck = updater.canCheckForUpdates }
        }
    }

    /// Beta builds also take appcast items marked for the beta channel;
    /// regular builds only ever see regular releases.
    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        // Labs turns features on, not beta updates.
        Beta.isBetaBuild ? [Beta.channel] : []
    }

    /// "Install automatically" downloads in the background and installs on
    /// quit. A menu bar app hardly ever quits, so on its own that can leave
    /// someone on an old version for weeks without a word: say it's ready
    /// and offer to relaunch now. It still installs on quit if they wait.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock: @escaping () -> Void) -> Bool {
        // Sparkle calls this on the main thread.
        nonisolated(unsafe) let install = immediateInstallationBlock
        let version = item.displayVersionString
        MainActor.assumeIsolated {
            driver?.showDownloadedInBackground(version: version) { install() }
        }
        return true
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updater?.checkForUpdates()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(checkForUpdates(_:)) ? canCheck : true
    }
}
