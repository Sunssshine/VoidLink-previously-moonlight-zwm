//
//  DataManager.m -> DataManager.swift
//  Moonlight
//
//  Created by Diego Waxemberg on 10/28/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//
//  Modified by True砖家 since 2024.6.1
//  Copyright © 2024 True砖家 @ Bilibili. All rights reserved.
//

import Foundation
import CoreData
import UIKit

enum HostTargetDisplay: Int, CaseIterable {
    case automatic = 0
    case physical = 1
    case virtual = 2

    var title: String {
        switch self {
        case .automatic: return "Auto".localized
        case .physical: return "Physical Display".localized
        case .virtual: return "Virtual Display".localized
        }
    }
}

enum HostDisplayStrategy: Int, CaseIterable {
    case automatic = -1
    case primary = 2
    case only = 3
    case secondary = 4

    var title: String {
        switch self {
        case .automatic: return "Auto".localized
        case .primary: return "Primary Display".localized
        case .only: return "Only Display".localized
        case .secondary: return "Secondary Display".localized
        }
    }

    var detail: String {
        switch self {
        case .automatic: return "The host will assign the display.".localized
        case .primary: return "This display will be the primary streaming display. Desktop shortcut icons will appear here by default.".localized
        case .only: return "This display will be the host's only display. You may need to “End Streaming” first to ensure this display strategy takes effect.".localized
        case .secondary: return "This display will extend the host's desktop. You may need to “End Streaming” first to ensure this display strategy takes effect.".localized
        }
    }
}

struct HostDisplayPreferences {
    var target = HostTargetDisplay.automatic
    var strategy = HostDisplayStrategy.automatic
    var customResolutions: [HostCustomResolution] = []
    var selectedResolutionIndex = -1
    var physicalDisplayID = ""
    var physicalDisplayName = ""
}

// Keep raw values stable for persisted settings and profiles.

@objc enum ControllerGyroSwitchMode: Int {
    case disabled
    case pressToToggle
    case holdDown
}

@objc enum TouchMode: Int {
    case relative = 0
    case native = 1
    case absolute = 2
    case disabled = 3
    case nativeOnly = 4
}

@objc enum TrackpadGestureMode: Int {
    case pinchDisabled
    case zoomViewport
    case nativeTrackpad
    case ctrlAndScroll
}

@objc enum TouchEventPriorityEnum: Int {
    case AsyncNativeTouchOff
    case EqualPriority
    case TouchDownPriority
    case TouchMovePriority
}

@objc enum GyroMode: Int {
    case off
    case auto
    case alwaysDevice
    case alwaysController
}

@objc enum HapticEnginePreference: Int {
    case auto
    case rumbleDevice
    case leftRightSwapped
    case rumbleOff
}

@objc enum FramePacingMode: Int {
    case off
    case legacy
    case queue
    case interpolation
}

@objc enum SettingsMenuMode: Int {
    case all
    case favorite
    case removeSettingItem
}

@objc enum WidgetSizeTransition: Int {
    case keepWidgetSize
    case transitionWithOrientation
}

@objc enum PencilTickMode: Int {
    case disabled
    case manualTick
}

@objc enum ExternalDisplayMode: Int {
    case duplicated
    case extended
}

@objc enum MousePointerMode: Int {
    case captured
    case hidden
    case visible
}

@objc enum AudioConfig: Int {
    case stereo = 2
    case stereoSDL = 3
    case SDL51 = 6
    case SDL71 = 8
}

@objc enum StatsOverlayLevel: Int {
    case off
    case simplified
    case detailed
}

/// A main-queue child context backed by AppDelegate's persistent context.
/// Public selectors remain compatible with the Objective-C callers.
@objc(DataManager)
@objcMembers
final class DataManager: NSObject {
    private let managedObjectContext: NSManagedObjectContext
    private let appDelegate: AppDelegate

    override init() {
        // UIApplication's delegate must only be read on the main thread.
        let delegate: AppDelegate
        if Thread.isMainThread {
            delegate = UIApplication.shared.delegate as! AppDelegate
        } else {
            delegate = DispatchQueue.main.sync { UIApplication.shared.delegate as! AppDelegate }
        }
        appDelegate = delegate
        managedObjectContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        managedObjectContext.parent = delegate.managedObjectContext
        super.init()
    }

    @objc(updateUniqueId:)
    func updateUniqueId(_ uniqueId: String) {
        managedObjectContext.performAndWait {
            retrieveSettings().uniqueId = uniqueId
            saveData()
        }
    }

    func getUniqueId() -> String! {
        var uniqueId: String?
        managedObjectContext.performAndWait {
            let settings = retrieveSettings()!
            uniqueId = settings.uniqueId
            if settings.isInserted {
                saveData()
            }
        }
        return uniqueId
    }

    @objc(usbPairingCertificateForHostUUID:)
    func usbPairingCertificate(forHostUUID hostUUID: String) -> Data? {
        guard let uuid = UUID(uuidString: hostUUID) else { return nil }
        var certificate: Data?
        managedObjectContext.performAndWait {
            let records: [Host] = fetchRecords("Host")
            certificate = records.first {
                $0.uuid.flatMap(UUID.init(uuidString:)) == uuid && $0.serverCert != nil
            }?.serverCert
        }
        return certificate
    }

    @objc(updateHost:)
    func update(_ host: TemporaryHost) {
        managedObjectContext.performAndWait {
            if host.usesUSBStreamTunnel, let hostID = UUID(uuidString: host.uuid) {
                let records: [Host] = fetchRecords("Host")
                let matches = records.filter { $0.uuid.flatMap(UUID.init(uuidString:)) == hostID }
                if !matches.isEmpty {
                    for record in matches {
                        record.serverCert = host.serverCert
                        record.pairState = NSNumber(value: host.pairState.rawValue)
                        if let virtualIP = host.virtualIP, !virtualIP.isEmpty { record.virtualIP = virtualIP }
                    }
                    saveData()
                    return
                }
            }
            let parent = findHost(host) ?? Host(
                entity: NSEntityDescription.entity(forEntityName: "Host", in: managedObjectContext)!,
                insertInto: managedObjectContext)
            host.propagateChanges(toParent: parent)
            saveData()
        }
    }

    func saveHostAddressPool(for host: TemporaryHost, adding added: Set<String>, removing removed: Set<String>) {
        managedObjectContext.performAndWait {
            guard let record = findHost(host) else { return }
            host.updateAddressPool(adding: added, removing: removed)
            let addresses = host.addressPoolSnapshot()
            guard let data = try? NSKeyedArchiver.archivedData(
                withRootObject: NSMutableSet(set: addresses), requiringSecureCoding: true
            ) else { return }
            record.activeAddressPool = data
            saveDataSynchronously()
        }
    }

#if !os(tvOS)
    func hostClipboardPreferences(forHostUUID hostUUID: String) -> FSClipboardHostPreferences {
        var preferences = FSClipboardHostPreferences()
        guard !hostUUID.isEmpty else { return preferences }
        managedObjectContext.performAndWait {
            let records: [Host] = fetchRecords("Host")
            guard let record = records.first(where: { $0.uuid == hostUUID }) else { return }
            preferences.textImagesEnabled = record.clipboardTextImagesEnabled?.boolValue ?? preferences.textImagesEnabled
            preferences.filesEnabled = record.clipboardHostFileCopyEnabled?.boolValue ?? preferences.filesEnabled
            preferences.largeTransferLimitMBps = FSClipboardHostPreferences.clampedRate(
                record.clipboardTransferLimitMBps?.doubleValue ?? preferences.largeTransferLimitMBps)
        }
        return preferences
    }

    func saveHostClipboardPreferences(_ preferences: FSClipboardHostPreferences, for host: TemporaryHost) {
        guard !host.uuid.isEmpty else { return }
        managedObjectContext.performAndWait {
            let record: Host
            if let existing = findHost(host) {
                record = existing
            } else {
                record = Host(
                    entity: NSEntityDescription.entity(forEntityName: "Host", in: managedObjectContext)!,
                    insertInto: managedObjectContext)
                host.propagateChanges(toParent: record)
            }
            record.clipboardTextImagesEnabled = NSNumber(value: preferences.textImagesEnabled)
            record.clipboardHostFileCopyEnabled = NSNumber(value: preferences.filesEnabled)
            record.clipboardTransferLimitMBps = NSNumber(value: FSClipboardHostPreferences.clampedRate(preferences.largeTransferLimitMBps))
            saveDataSynchronously()
        }
    }
#endif

    func hostDisplayPreferences(for host: TemporaryHost) -> HostDisplayPreferences {
        var preferences = HostDisplayPreferences()
        managedObjectContext.performAndWait {
            guard let record = findHost(host) else { return }
            preferences.target = HostTargetDisplay(rawValue: record.targetDisplay?.intValue ?? 0) ?? .automatic
            preferences.strategy = HostDisplayStrategy(rawValue: record.displayStrategy?.intValue ?? -1) ?? .automatic
            preferences.physicalDisplayID = record.physicalDisplayID ?? ""
            preferences.physicalDisplayName = record.physicalDisplayName ?? ""
            preferences.customResolutions = PublicUtils.customResolutions(from: record.customResolutions)
            let index = record.selectedResolutionIndex?.intValue ?? -1
            preferences.selectedResolutionIndex = preferences.customResolutions.indices.contains(index) ? index : -1
        }
        host.customResolutions = preferences.customResolutions
        host.selectedResolutionIndex = preferences.selectedResolutionIndex
        return preferences
    }

    func saveHostDisplayPreferences(_ preferences: HostDisplayPreferences, for host: TemporaryHost) {
        managedObjectContext.performAndWait {
            let record: Host
            if let existing = findHost(host) {
                record = existing
            } else {
                record = Host(
                    entity: NSEntityDescription.entity(forEntityName: "Host", in: managedObjectContext)!,
                    insertInto: managedObjectContext
                )
                host.propagateChanges(toParent: record)
            }
            record.targetDisplay = NSNumber(value: preferences.target.rawValue)
            record.displayStrategy = NSNumber(value: preferences.strategy.rawValue)
            record.physicalDisplayID = preferences.physicalDisplayID
            record.physicalDisplayName = preferences.physicalDisplayName
            record.customResolutions = try? JSONEncoder().encode(preferences.customResolutions)
            let index = preferences.selectedResolutionIndex
            record.selectedResolutionIndex = NSNumber(value: preferences.customResolutions.indices.contains(index) ? index : -1)
            host.customResolutions = preferences.customResolutions
            host.selectedResolutionIndex = preferences.customResolutions.indices.contains(index) ? index : -1
            saveDataSynchronously()
        }
    }

    @objc(applyHostDisplaySettingsToStream:host:)
    func applyHostDisplaySettings(to config: StreamConfiguration, host: TemporaryHost) {
        let preferences = hostDisplayPreferences(for: host)
        config.targetDisplay = preferences.target.rawValue
        config.displayStrategy = preferences.strategy.rawValue
        config.physicalDisplayID = preferences.physicalDisplayID
    }

    func updateAppsForExistingHost(_ host: TemporaryHost) {
        managedObjectContext.performAndWait {
            guard let parent = findHost(host) else { return }
            let appRecords: [App] = fetchRecords("App")
            var appList = Set<App>()
            for case let app as TemporaryApp in host.appList {
                let parentApp = findApp(app, in: appRecords) ?? App(
                    entity: NSEntityDescription.entity(forEntityName: "App", in: managedObjectContext)!,
                    insertInto: managedObjectContext)
                app.propagateChanges(toParent: parentApp, with: parent)
                appList.insert(parentApp)
            }
            parent.appList = appList
            saveData()
        }
    }

    func getSettings() -> TemporarySettings! {
        var settings: TemporarySettings?
        managedObjectContext.performAndWait {
            let record = retrieveSettings()!
            settings = TemporarySettings(from: record)
        }
        return settings
    }

    // Callers edit this managed object on its main queue, then call saveData().
    func retrieveSettings() -> Settings! {
        let records: [Settings] = fetchRecords("Settings")
        if let settings = records.first { return settings }

        let settings = Settings(
            entity: NSEntityDescription.entity(forEntityName: "Settings", in: managedObjectContext)!,
            insertInto: managedObjectContext)
        settings.uniqueId = IdManager.generateUniqueId()
        return settings
    }

    func removeApp(_ app: TemporaryApp) {
        managedObjectContext.performAndWait {
            if let managedApp = findApp(app, in: fetchRecords("App")) {
                managedObjectContext.delete(managedApp)
                saveData()
            }
        }
    }

    func removeHost(_ host: TemporaryHost) {
        managedObjectContext.performAndWait {
            if let managedHost = findHost(host) {
                managedObjectContext.delete(managedHost)
                saveData()
            }
        }
    }

    func saveData() {
        saveData(waitForPersistentStore: false)
    }

    func saveDataSynchronously() {
        saveData(waitForPersistentStore: true)
    }

    private func saveData(waitForPersistentStore: Bool) {
        if managedObjectContext.hasChanges {
            do {
                try managedObjectContext.save()
            } catch {
                NSLog("Unable to save hosts to database: %@", error as NSError)
            }
        }
#if os(tvOS)
        // Keep the startup snapshot current only until Settings consumes it.
        appDelegate.refreshTvOSInitialSettingsSnapshot(TemporarySettings(from: retrieveSettings()))
#endif
        if waitForPersistentStore {
            appDelegate.saveContextSynchronously()
        } else {
            appDelegate.saveContext()
        }
    }

    func getHosts() -> [TemporaryHost] {
        var hosts: [TemporaryHost] = []
        managedObjectContext.performAndWait {
            let records: [Host] = fetchRecords("Host")
            hosts = records.map { TemporaryHost(from: $0) }
        }
        return hosts
    }

    // Helpers below run on managedObjectContext's queue.
    private func findHost(_ host: TemporaryHost) -> Host? {
        let records: [Host] = fetchRecords("Host")
        return records.first { $0.uuid != nil && $0.uuid == host.uuid }
    }

    private func findApp(_ app: TemporaryApp, in records: [App]) -> App? {
        // Unlike Optional equality, Objective-C string equality never matches two nils.
        guard let appId = app.id, let hostId = app.host?.uuid else { return nil }
        return records.first { $0.id == appId && $0.host?.uuid == hostId }
    }

    private func fetchRecords<T: NSManagedObject>(_ entityName: String) -> [T] {
        let request = NSFetchRequest<T>(entityName: entityName)
        return (try? managedObjectContext.fetch(request)) ?? []
    }
}

/// Recognizes the previous 1.0 schema while keeping the project's model version unchanged.
@objc final class HostDisplayStoreCompatibility: NSObject {
    @objc(prepareStoreAtURL:type:model:error:)
    static func prepareStore(at url: URL, type: String, model: NSManagedObjectModel) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: type, at: url, options: nil
        )
        guard !model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) else { return }
        // Recognize historical 1.0 schemas without introducing a new model version.
        let identityAttributes: Set<String> = ["isFs"]
        let resolutionAttributes = identityAttributes.union(["customResolutions", "selectedResolutionIndex"])
        let clipboardAttributes: Set<String> = [
            "clipboardTextImagesEnabled", "clipboardHostFileCopyEnabled", "clipboardTransferLimitMBps"
        ]
        let historicalAttributes: [Set<String>] = [
            [],
            identityAttributes,
            resolutionAttributes,
            resolutionAttributes.union(["displayStrategy"]),
            resolutionAttributes.union(["displayStrategy", "targetDisplay", "physicalDisplayID", "physicalDisplayName"])
        ]
        // Recognize stores created before optional Host metadata additions too.
        // Model names stay at 1.0; these source schemas exist only in memory.
        let virtualIPAttribute: Set<String> = ["virtualIP"]
        let removedAttributes = historicalAttributes.flatMap { attributes in
            [attributes, attributes.union(clipboardAttributes), attributes.union(virtualIPAttribute),
             attributes.union(clipboardAttributes).union(virtualIPAttribute)]
        }
        let source = removedAttributes.lazy.compactMap { removed -> NSManagedObjectModel? in
            let candidate = model.copy() as! NSManagedObjectModel
            guard let host = candidate.entitiesByName["Host"] else { return nil }
            host.properties.removeAll { removed.contains($0.name) }
            return candidate.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) ? candidate : nil
        }.first
        // Other historical schemas continue through Core Data's existing migration path.
        guard let source else { return }
        let mapping = try NSMappingModel.inferredMappingModel(forSourceModel: source, destinationModel: model)
        let temporaryURL = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".display-migration")
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        defer { try? coordinator.destroyPersistentStore(at: temporaryURL, ofType: type, options: nil) }
        let migration = NSMigrationManager(sourceModel: source, destinationModel: model)
        try migration.migrateStore(
            from: url, sourceType: type, options: nil, with: mapping,
            toDestinationURL: temporaryURL, destinationType: type, destinationOptions: nil
        )
        try coordinator.replacePersistentStore(
            at: url, destinationOptions: nil, withPersistentStoreFrom: temporaryURL,
            sourceOptions: nil, ofType: type
        )
    }
}

// MARK: - Low-bandwidth apps (*_low)

/// Stream overrides for host apps whose name ends with "_low", for example a
/// second Sunshine "Desktop_low" entry meant for mobile internet. Stored per
/// host in UserDefaults; the global settings are never changed by it.
struct LowBandwidthProfile: Equatable {
    static let appNameSuffix = "_low"
    static let bitrateTableKbps: [Int] = [
        1_000, 2_000, 3_000, 4_000, 5_000, 6_000, 8_000, 10_000,
        12_000, 15_000, 20_000, 25_000, 30_000, 40_000, 50_000,
    ]
    static let frameRates: [Int] = [30, 60, 120]
    static let resolutionScales: [Int] = [100, 75, 50]

    var bitrateKbps = 6_000
    var frameRate = 60
    var resolutionScalePercent = 50
    var yuv444 = false

    static func applies(toAppName name: String?) -> Bool {
        guard let name else { return false }
        return name.lowercased().hasSuffix(appNameSuffix)
    }

    private static func defaultsKey(_ hostUUID: String) -> String {
        "VoidLink.lowBandwidthProfile." + hostUUID
    }

    static func load(hostUUID: String?) -> LowBandwidthProfile {
        var profile = LowBandwidthProfile()
        guard let hostUUID, !hostUUID.isEmpty,
              let stored = UserDefaults.standard.dictionary(forKey: defaultsKey(hostUUID)) else { return profile }
        if let value = stored["bitrateKbps"] as? Int, bitrateTableKbps.contains(value) { profile.bitrateKbps = value }
        if let value = stored["frameRate"] as? Int, frameRates.contains(value) { profile.frameRate = value }
        if let value = stored["resolutionScalePercent"] as? Int, resolutionScales.contains(value) {
            profile.resolutionScalePercent = value
        }
        if let value = stored["yuv444"] as? Bool { profile.yuv444 = value }
        return profile
    }

    func save(hostUUID: String?) {
        guard let hostUUID, !hostUUID.isEmpty else { return }
        UserDefaults.standard.set([
            "bitrateKbps": bitrateKbps,
            "frameRate": frameRate,
            "resolutionScalePercent": resolutionScalePercent,
            "yuv444": yuv444,
        ], forKey: Self.defaultsKey(hostUUID))
    }

    var bitrateIndex: Int {
        Self.bitrateTableKbps.firstIndex(where: { bitrateKbps <= $0 }) ?? (Self.bitrateTableKbps.count - 1)
    }

    /// Scales one stream dimension and keeps it even, as video encoders expect.
    static func scaledDimension(_ value: Int32, percent: Int) -> Int32 {
        guard percent > 0, percent < 100, value > 0 else { return value }
        let scaled = Int32((Double(value) * Double(percent) / 100).rounded())
        return max(2, scaled - scaled % 2)
    }
}

extension DataManager {
    /// Applies the host's low-bandwidth profile to a settings copy when the app
    /// name ends with "_low". Changes frame rate, bitrate and YUV 4:4:4 on that
    /// copy only; nothing is saved. Returns the resolution scale in percent
    /// that the caller applies after its own resolution logic, or 0 when the
    /// app is not a low-bandwidth app.
    @discardableResult
    @objc(applyLowBandwidthProfileToSettings:hostUUID:appName:)
    func applyLowBandwidthProfile(to settings: TemporarySettings?, hostUUID: String?, appName: String?) -> Int {
        guard LowBandwidthProfile.applies(toAppName: appName) else { return 0 }
        let profile = LowBandwidthProfile.load(hostUUID: hostUUID)
        if let settings {
            settings.framerate = NSNumber(value: profile.frameRate)
            settings.bitrate = NSNumber(value: profile.bitrateKbps)
            settings.enableYUV444 = settings.enableYUV444 && profile.yuv444
        }
        return profile.resolutionScalePercent
    }

    @objc(lowBandwidthScaledDimension:percent:)
    static func lowBandwidthScaledDimension(_ value: Int32, percent: Int) -> Int32 {
        LowBandwidthProfile.scaledDimension(value, percent: percent)
    }
}
