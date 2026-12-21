//
//  NightscoutService.swift
//  NightscoutServiceKit
//
//  Created by Darin Krauss on 6/20/19.
//  Copyright © 2019 LoopKit Authors. All rights reserved.
//

import os.log
import LoopKit
import NightscoutKit

public enum NightscoutServiceError: Error {
    case incompatibleTherapySettings
    case missingCredentials
    case missingCommandSource
}


public final class NightscoutService: Service {

    public let pluginIdentifier = "NightscoutService"

    public static let localizedTitle = LocalizedString("Nightscout", comment: "The title of the Nightscout service")
    
    public let objectIdCacheKeepTime = TimeInterval(24 * 60 * 60)

    public weak var serviceDelegate: ServiceDelegate?
    
    public weak var stateDelegate: StatefulPluggableDelegate?

    public weak var remoteDataServiceDelegate: RemoteDataServiceDelegate?

    let remoteCommandGate = RemoteCommandGate()

    public var siteURL: URL? {
        didSet {
            lockedUploader.value = nil
            if let oldValue, oldValue != siteURL {
                lockedObjectIdCache.value = ObjectIdCache()
                stateDelegate?.pluginDidUpdateState(self)
            }
        }
    }

    public var apiSecret: String? {
        didSet {
            lockedUploader.value = nil
        }
    }
    
    public var isOnboarded: Bool

    public let otpManager: OTPManager
    
    /// Maps loop syncIdentifiers to Nightscout objectIds
    var objectIdCache: ObjectIdCache {
        get {
            return lockedObjectIdCache.value
        }
        set {
            lockedObjectIdCache.value = newValue
        }
    }
    private let lockedObjectIdCache: Locked<ObjectIdCache>

    /// The last profile uploaded, without its dates, so an unchanged profile isn't uploaded again
    private let lastUploadedProfile: Locked<String?>

    /// Created on first use for the current `siteURL` and `apiSecret`; reset when either changes
    private let lockedUploader = Locked<NightscoutClient?>(nil)

    var uploader: NightscoutClient? {
        return lockedUploader.mutate { uploader in
            if uploader == nil, let siteURL, let apiSecret {
                uploader = NightscoutClient(siteURL: siteURL, apiSecret: apiSecret)
            }
        }
    }
    
    private let commandSourceV1: RemoteCommandSourceV1

    private var _objectIdLookup: ObjectIdLookup?

    var objectIdLookup: ObjectIdLookup? {
        get {
            if let _objectIdLookup {
                return _objectIdLookup
            }
            guard let siteURL, let apiSecret else {
                return nil
            }
            return NightscoutObjectIdLookup(siteURL: siteURL, apiSecret: apiSecret)
        }
        set {
            _objectIdLookup = newValue
        }
    }

    private let log = OSLog(category: "NightscoutService")

    public init() {
        self.isOnboarded = false
        self.lockedObjectIdCache = Locked(ObjectIdCache())
        self.lastUploadedProfile = Locked(nil)
        self.otpManager = OTPManager(secretStore: KeychainManager())
        self.commandSourceV1 = RemoteCommandSourceV1(otpManager: otpManager)
        self.commandSourceV1.delegate = self
    }

    public required init?(rawState: RawStateValue) {
        self.isOnboarded = rawState["isOnboarded"] as? Bool ?? true   // Backwards compatibility

        if let objectIdCacheRaw = rawState["objectIdCache"] as? ObjectIdCache.RawValue,
            let objectIdCache = ObjectIdCache(rawValue: objectIdCacheRaw)
        {
            self.lockedObjectIdCache = Locked(objectIdCache)
        } else {
            self.lockedObjectIdCache = Locked(ObjectIdCache())
        }

        self.lastUploadedProfile = Locked(rawState["lastUploadedProfile"] as? String)

        self.otpManager = OTPManager(secretStore: KeychainManager())
        self.commandSourceV1 = RemoteCommandSourceV1(otpManager: otpManager)
        self.commandSourceV1.delegate = self
        
        restoreCredentials()
    }

    public var rawState: RawStateValue {
        var rawState: RawStateValue = [
            "isOnboarded": isOnboarded,
            "objectIdCache": objectIdCache.rawValue
        ]
        rawState["lastUploadedProfile"] = lastUploadedProfile.value
        return rawState
    }

    public var lastDosingDecisionForAutomaticDose: StoredDosingDecision?

    public var hasConfiguration: Bool { return siteURL != nil && apiSecret?.isEmpty == false }

    public func verifyConfiguration(completion: @escaping (Error?) -> Void) {
        guard hasConfiguration, let siteURL = siteURL, let apiSecret = apiSecret else {
            completion(NightscoutServiceError.missingCredentials)
            return
        }

        let uploader = NightscoutClient(siteURL: siteURL, apiSecret: apiSecret)
        uploader.checkAuth(completion)
    }

    public func completeCreate() {
        saveCredentials()
    }

    public func completeOnboard() {
        isOnboarded = true

        saveCredentials()
        stateDelegate?.pluginDidUpdateState(self)
    }

    public func completeUpdate() {
        lastUploadedProfile.value = nil
        saveCredentials()
        stateDelegate?.pluginDidUpdateState(self)
    }

    public func completeDelete() {
        clearCredentials()
        stateDelegate?.pluginWantsDeletion(self)
    }

    private func saveCredentials() {
        try? KeychainManager().setNightscoutCredentials(siteURL: siteURL, apiSecret: apiSecret)
    }

    public func restoreCredentials() {
        if let credentials = try? KeychainManager().getNightscoutCredentials() {
            self.siteURL = credentials.siteURL
            self.apiSecret = credentials.apiSecret
        }
    }

    public func clearCredentials() {
        siteURL = nil
        apiSecret = nil
        try? KeychainManager().setNightscoutCredentials()
    }
    
}

extension NightscoutService: RemoteDataService {
    public func uploadTemporaryOverrideData(updated: [LoopKit.TemporaryScheduleOverride], deleted: [LoopKit.TemporaryScheduleOverride]) async throws {
        guard let uploader = uploader else {
            return
        }

        let updates = updated.map { OverrideTreatment(override: $0) }

        let deletions = deleted.map { $0.syncIdentifier.uuidString }

        try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Void, Error>) -> Void in
            uploader.deleteTreatmentsById(deletions, completionHandler: { (error) in
                if let error = error {
                    self.log.error("Overrides deletions failed to delete %{public}@: %{public}@", String(describing: deletions), String(describing: error))
                } else {
                    if deletions.count > 0 {
                        self.log.debug("Deleted ids: %@", deletions)
                    }
                    uploader.upload(updates) { (result) in
                        switch result {
                        case .failure(let error):
                            self.log.error("Failed to upload overrides %{public}@: %{public}@", String(describing: updates.map {$0.dictionaryRepresentation}), String(describing: error))
                            continuation.resume(throwing: error)
                        case .success:
                            self.log.debug("Uploaded overrides %@", String(describing: updates.map {$0.dictionaryRepresentation}))
                            continuation.resume()
                        }
                    }
                }
            })
        })
    }


    public var alertDataLimit: Int? { return 1000 }

    public func uploadAlertData(_ stored: [SyncAlertObject]) async throws {
    }

    public var carbDataLimit: Int? { return 1000 }

    public func uploadCarbData(created: [SyncCarbObject], updated: [SyncCarbObject], deleted: [SyncCarbObject]) async throws {
        guard hasConfiguration, let uploader = uploader else {
            return
        }
        
        let uploadedSyncIdentifiers = try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<[String], Error>) -> Void in
            uploader.createCarbData(created) { result in
                switch result {
                case .failure(let error):
                    continuation.resume(throwing: error)
                case .success(let createdObjectIds):
                    let uploadedSyncIdentifiers = createdObjectIds.compactMap { $0.syncIdentifier }
                    self.addObjectIds(createdObjectIds.compactMap { created in created.syncIdentifier.map { (syncIdentifier: $0, objectId: created.objectId) } }, from: uploader.siteURL)
                    self.stateDelegate?.pluginDidUpdateState(self)

                    uploader.updateCarbData(updated, usingObjectIdCache: self.objectIdCache) { result in
                        switch result {
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        case .success:
                            uploader.deleteCarbData(deleted, usingObjectIdCache: self.objectIdCache) { result in
                                switch result {
                                case .failure(let error):
                                    continuation.resume(throwing: error)
                                case .success:
                                    self.lockedObjectIdCache.mutate { $0.purge(before: Date().addingTimeInterval(-self.objectIdCacheKeepTime)) }
                                    self.stateDelegate?.pluginDidUpdateState(self)
                                    continuation.resume(returning: uploadedSyncIdentifiers)
                                }
                            }
                        }
                    }
                }
            }
        })
        await resolveMissingObjectIds(syncIdentifiers: uploadedSyncIdentifiers, from: uploader.siteURL)
    }

    public var doseDataLimit: Int? { return 1000 }

    public func uploadDoseData(created: [DoseEntry], deleted: [DoseEntry]) async throws {
        guard hasConfiguration, let uploader = uploader else {
            return
        }

        let uploadedSyncIdentifiers = try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<[String], Error>) -> Void in
            uploader.createDoses(created, usingObjectIdCache: self.objectIdCache) { (result) in
                switch (result) {
                case .failure(let error):
                    continuation.resume(throwing: error)
                case .success(let createdObjectIds):
                    let uploadedSyncIdentifiers = createdObjectIds.compactMap { $0.syncIdentifier }
                    self.addObjectIds(createdObjectIds.compactMap { created in created.syncIdentifier.map { (syncIdentifier: $0, objectId: created.objectId) } }, from: uploader.siteURL)
                    self.stateDelegate?.pluginDidUpdateState(self)

                    uploader.deleteDoses(deleted.filter { !$0.isMutable }, usingObjectIdCache: self.objectIdCache) { result in
                        switch result {
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        case .success:
                            self.lockedObjectIdCache.mutate { $0.purge(before: Date().addingTimeInterval(-self.objectIdCacheKeepTime)) }
                            self.stateDelegate?.pluginDidUpdateState(self)
                            continuation.resume(returning: uploadedSyncIdentifiers)
                        }
                    }
                }
            }
        })
        await resolveMissingObjectIds(syncIdentifiers: uploadedSyncIdentifiers, from: uploader.siteURL)
    }

    /// Upper bound on Nightscout lookups after one upload
    static let maxObjectIdLookups = 10

    /// Stores objectIds received from `siteURL` when it is still the configured site; returns whether they were stored
    @discardableResult
    func addObjectIds(_ objectIds: [(syncIdentifier: String, objectId: String)], from siteURL: URL?) -> Bool {
        var stored = false
        lockedObjectIdCache.mutate { objectIdCache in
            // A change of `siteURL` replaces the cache under this same lock
            guard siteURL == self.siteURL else {
                return
            }
            for (syncIdentifier, objectId) in objectIds {
                objectIdCache.add(syncIdentifier: syncIdentifier, objectId: objectId)
            }
            stored = true
        }
        return stored
    }

    /// Looks up, on `siteURL`, the objectId of uploaded treatments whose upload response had none
    func resolveMissingObjectIds(syncIdentifiers: [String], from siteURL: URL?) async {
        let missing = syncIdentifiers.filter { syncIdentifier in
            ObjectIdCache.creationTime(ofObjectId: objectIdCache.findObjectIdBySyncIdentifier(syncIdentifier) ?? "") == nil
        }
        guard !missing.isEmpty, siteURL == self.siteURL, let lookup = objectIdLookup else {
            return
        }
        var resolved = false
        for syncIdentifier in missing.prefix(Self.maxObjectIdLookups) {
            do {
                if let objectId = try await lookup.objectId(forSyncIdentifier: syncIdentifier) {
                    if addObjectIds([(syncIdentifier: syncIdentifier, objectId: objectId)], from: siteURL) {
                        resolved = true
                    }
                }
            } catch {
                log.error("Failed to look up objectId: %{public}@", String(describing: error))
            }
        }
        if resolved {
            stateDelegate?.pluginDidUpdateState(self)
        }
    }

    public var dosingDecisionDataLimit: Int? { return 50 }  // Each can be up to 20K bytes of serialized JSON, target ~1M or less

    public func uploadDosingDecisionData(_ stored: [StoredDosingDecision]) async throws {
        guard hasConfiguration, let uploader = uploader else {
            return
        }

        var uploadPairs: [(StoredDosingDecision, StoredDosingDecision?)] = []

        for decision in stored {
            switch decision.reason {
            case "loop":
                lastDosingDecisionForAutomaticDose = decision
            case "updateRemoteRecommendation", "normalBolus", "simpleBolus", "watchBolus":
                uploadPairs.append((decision, lastDosingDecisionForAutomaticDose))
            default:
                break
            }
        }

        let statuses = uploadPairs.map { (decision, automaticDoseDecision) in
            return decision.deviceStatus(automaticDoseDecision: automaticDoseDecision)
        }

        guard statuses.count > 0 else {
            return
        }

        try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Void, Error>) -> Void in
            uploader.uploadDeviceStatuses(statuses) { result in
                switch result {
                case .success:
                    self.lastDosingDecisionForAutomaticDose = nil
                default:
                    break
                }
                continuation.resume()
            }
        })
    }

    public var glucoseDataLimit: Int? { return 1000 }

    public func uploadGlucoseData(_ stored: [StoredGlucoseSample]) async throws {
        guard hasConfiguration, let uploader = uploader else {
            return
        }

        try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Void, Error>) -> Void in
            uploader.uploadGlucoseSamples(stored) { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        })
    }

    public var pumpEventDataLimit: Int? { return 1000 }

    public func uploadPumpEventData(_ stored: [PersistedPumpEvent]) async throws {

        guard hasConfiguration, let uploader = uploader else {
            return
        }

        let source = "loop://\(await UIDevice.current.name)"

        let treatments = stored.compactMap { (event) -> NightscoutTreatment? in
            // ignore doses; we'll get those via uploadDoseData
            guard event.dose == nil else {
                return nil
            }
            return event.treatment(source: source)
        }

        try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Void, Error>) -> Void in
            uploader.upload(treatments) { (result) in
                switch result {
                case .failure(let error):
                    self.log.error("Failed to upload pump events %{public}@: %{public}@", String(describing: treatments.map {$0.dictionaryRepresentation}), String(describing: error))
                    continuation.resume(throwing: error)
                case .success:
                    self.log.debug("Uploaded overrides %@", String(describing: treatments.map {$0.dictionaryRepresentation}))
                    continuation.resume()
                }
            }
        })
    }

    public var settingsDataLimit: Int? { return 400 }  // Each can be up to 2.5K bytes of serialized JSON, target ~1M or less

    public func uploadSettingsData(_ stored: [StoredSettings]) async throws {
        guard hasConfiguration, let uploader = uploader else {
            return
        }

        var previous = lastUploadedProfile.value
        var changed: [ProfileSet] = []
        for profileSet in stored.compactMap({ $0.profileSet }) {
            let content = Self.profileContent(profileSet)
            if content == nil || content != previous {
                changed.append(profileSet)
                previous = content
            }
        }

        guard !changed.isEmpty else {
            return
        }

        try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Void, Error>) -> Void in
            uploader.uploadProfiles(changed) { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        })

        lastUploadedProfile.value = previous
        stateDelegate?.pluginDidUpdateState(self)
    }

    static func profileContent(_ profileSet: ProfileSet) -> String? {
        var representation = profileSet.dictionaryRepresentation
        representation["startDate"] = nil
        representation["mills"] = nil
        guard let data = try? JSONSerialization.data(withJSONObject: representation, options: .sortedKeys) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
    
    public func fetchStoredTherapySettings(completion: @escaping (Result<(TherapySettings,Date), Error>) -> Void) {
        guard let uploader = uploader else {
            completion(.failure(NightscoutServiceError.missingCredentials))
            return
        }

        uploader.fetchCurrentProfile(completion: { result in
            switch result {
            case .success(let profileSet):
                if let therapySettings = profileSet.therapySettings {
                    completion(.success((therapySettings,profileSet.startDate)))
                } else {
                    completion(.failure(NightscoutServiceError.incompatibleTherapySettings))
                }
                break
            case .failure(let error):
                completion(.failure(error))
            }
        })
    }

    public var exerciseDataLimit: Int? { return 100 }

    public var exerciseDataDescription: String? {
        LocalizedString("Nightscout receives your workouts and shows them as Exercise treatments.", comment: "What Nightscout does with exercise data, shown with the exercise data setting")
    }

    public func uploadExerciseData(added: [StoredWorkout], deleted: [UUID]) async throws {
        guard hasConfiguration, let uploader = uploader else {
            return
        }

        let source = "loop://\(await UIDevice.current.name)"
        let treatments = added.map { $0.treatment(enteredBy: source) }
        let deletions = deleted.map(\.uuidString)

        try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Void, Error>) -> Void in
            uploader.deleteTreatmentsById(deletions) { error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                uploader.upload(treatments) { result in
                    switch result {
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    case .success:
                        continuation.resume()
                    }
                }
            }
        })
    }

    public func uploadCgmEventData(_ stored: [LoopKit.PersistedCgmEvent]) async throws {
        guard hasConfiguration, let uploader = uploader else {
            return
        }

        try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Void, Error>) -> Void in
            uploader.uploadCgmEvents(stored) { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        })
    }

    
    public func remoteNotificationWasReceived(_ notification: [String: AnyObject]) async throws {
        let commandSource = try commandSource(notification: notification)
        await commandSource.remoteNotificationWasReceived(notification)
    }
    
    private func commandSource(notification: [String: AnyObject]) throws -> RemoteCommandSource {
        return commandSourceV1
    }

}

extension NightscoutService: RemoteCommandSourceV1Delegate {
    
    func commandSourceV1(_: RemoteCommandSourceV1, handleAction action: Action, remoteNotification: RemoteNotification) async throws {
        
        let returnInfo = remoteNotification.getReturnNotificationInfo()
        if returnInfo == nil {
            os_log("No return notification info available, response will not be sent", log: .default, type: .info)
        } else {
            os_log("Return notification info available, will send response after command processing", log: .default, type: .info)
        }
        
        var commandType: RemoteNotificationResponseManager.CommandType = .bolus // Default, will be set in switch
        var success = false
        var message = ""
        
        do {
            switch action {
            case .temporaryScheduleOverride(let overrideCommand):
                commandType = .override
                try await self.serviceDelegate?.enactRemoteOverride(
                    name: overrideCommand.name,
                    durationTime: overrideCommand.durationTime,
                    remoteAddress: overrideCommand.remoteAddress
                )
                success = true
                message = "Override '\(overrideCommand.name)' enacted successfully"
                
            case .cancelTemporaryOverride:
                commandType = .cancelOverride
                try await self.serviceDelegate?.cancelRemoteOverride()
                success = true
                message = "Override cancelled successfully"
                
            case .bolusEntry(let bolusCommand):
                commandType = .bolus
                let request = RemoteRequest(
                    serviceIdentifier: pluginIdentifier,
                    requestId: remoteNotification.id,
                    requester: remoteNotification.enteredBy,
                    requestedAt: bolusCommand.sentAt
                )
                try await remoteCommandGate.deliverBolus(
                    amountInUnits: bolusCommand.amountInUnits,
                    request: request,
                    context: remoteCommandContext(sentAt: bolusCommand.sentAt, knownThroughId: bolusCommand.knownThroughId),
                    treatmentSource: remoteDataServiceDelegate
                ) {
                    try await self.serviceDelegate?.deliverRemoteBolus(amountInUnits: bolusCommand.amountInUnits, decisionId: nil, request: request)
                }
                success = true
                message = String(format: "Bolus of %.2f units delivered successfully", bolusCommand.amountInUnits)
                
            case .carbsEntry(let carbCommand):
                commandType = .carbs
                try await remoteCommandGate.deliverCarbs(
                    context: remoteCommandContext(sentAt: carbCommand.sentAt, knownThroughId: carbCommand.knownThroughId),
                    treatmentSource: remoteDataServiceDelegate
                ) {
                    try await self.serviceDelegate?.deliverRemoteCarbs(
                        amountInGrams: carbCommand.amountInGrams,
                        absorptionTime: carbCommand.absorptionTime,
                        foodType: carbCommand.foodType,
                        startDate: carbCommand.startDate
                    )
                }
                success = true
                message = String(format: "Carbs entry of %.1f g delivered successfully", carbCommand.amountInGrams)
            }
        } catch {
            message = Self.failureMessage(for: error)
            // Send failure response before rethrowing
            if let returnInfo = returnInfo {
                await RemoteNotificationResponseManager.shared.sendResponseNotification(
                    to: returnInfo,
                    commandType: commandType,
                    success: false,
                    message: message
                )
            }
            throw error
        }
        
        // Send success response
        if let returnInfo = returnInfo {
            await RemoteNotificationResponseManager.shared.sendResponseNotification(
                to: returnInfo,
                commandType: commandType,
                success: success,
                message: message
            )
        }
    }
    
    func commandSourceV1(_: RemoteCommandSourceV1, validationError error: Error, remoteNotification: RemoteNotification) async {
        guard let returnInfo = remoteNotification.getReturnNotificationInfo() else {
            return
        }
        guard let message = Self.validationFailureMessage(for: error) else {
            log.default("No reply to a command with a password already used")
            return
        }
        await RemoteNotificationResponseManager.shared.sendResponseNotification(
            to: returnInfo,
            commandType: Self.commandType(for: remoteNotification.toRemoteAction()),
            success: false,
            message: message
        )
    }

    /// A rejection's reply text is the whole reply, worded the same as Trio's
    static func failureMessage(for error: Error) -> String {
        if let rejection = error as? RemoteCommandRejection {
            return rejection.replyText
        }
        return "Command failed: \(error.localizedDescription)"
    }

    /// Password errors get a generic reply that does not repeat the password. A password already used gets no reply,
    /// as it is the same command delivered again and the sender already has the reply to the first delivery.
    static func validationFailureMessage(for error: Error) -> String? {
        if case .previouslyUsed = error as? OTPManager.OTPValidationError {
            return nil
        }
        if error is OTPManager.OTPValidationError {
            return passwordNotAcceptedMessage
        }
        if case .missingOTP = error as? RemoteCommandValidator.NotificationValidationError {
            return passwordNotAcceptedMessage
        }
        return failureMessage(for: error)
    }

    static let passwordNotAcceptedMessage = "Command failed: The password was not accepted."

    static func commandType(for action: Action) -> RemoteNotificationResponseManager.CommandType {
        switch action {
        case .temporaryScheduleOverride:
            return .override
        case .cancelTemporaryOverride:
            return .cancelOverride
        case .bolusEntry:
            return .bolus
        case .carbsEntry:
            return .carbs
        }
    }

    /// Known treatments are included only when treatments are uploaded and `knownThroughId` is a plausible ObjectId.
    func remoteCommandContext(sentAt: Date?, knownThroughId: String?) -> RemoteCommandContext? {
        guard let sentAt else {
            return nil
        }
        var knownTreatments: RemoteCommandContext.KnownTreatments?
        if hasConfiguration, let knownThroughId {
            knownTreatments = objectIdCache.knownTreatments(throughObjectId: knownThroughId)
        }
        return RemoteCommandContext(sentAt: sentAt, knownTreatments: knownTreatments)
    }
    
    func commandSourceV1(_: RemoteCommandSourceV1, uploadError error: Error, notification: [String: AnyObject]) async throws {
        
        guard let uploader = self.uploader else {throw NightscoutServiceError.missingCredentials}
        var commandDescription = "Loop Remote Action Error"
        if let remoteNotification = try? notification.toRemoteNotification() {
            commandDescription = remoteNotification.toRemoteAction().description
        }
        
        let notificationJSON = try JSONSerialization.data(withJSONObject: notification)
        let notificationJSONString = String(data: notificationJSON, encoding: .utf8) ?? ""
        
        let noteBody = """
        \(error.localizedDescription)
        \(notificationJSONString)
        """

        let treatment = NightscoutTreatment(
            timestamp: Date(),
            enteredBy: commandDescription,
            notes: noteBody,
            eventType: .note
        )
        
        return try await withCheckedThrowingContinuation { continuation in
            uploader.upload([treatment], completionHandler: { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            })
        }
    }
}

extension KeychainManager {

    func setNightscoutCredentials(siteURL: URL? = nil, apiSecret: String? = nil) throws {
        let credentials: InternetCredentials?

        if let siteURL = siteURL, let apiSecret = apiSecret {
            credentials = InternetCredentials(username: NightscoutAPIAccount, password: apiSecret, url: siteURL)
        } else {
            credentials = nil
        }

        try replaceInternetCredentials(credentials, forAccount: NightscoutAPIAccount)
    }

    func getNightscoutCredentials() throws -> (siteURL: URL, apiSecret: String) {
        let credentials = try getInternetCredentials(account: NightscoutAPIAccount)

        return (siteURL: credentials.url, apiSecret: credentials.password)
    }

}

fileprivate let NightscoutAPIAccount = "NightscoutAPI"
