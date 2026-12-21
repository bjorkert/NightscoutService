//
//  StoredDosingDecision.swift
//  NightscoutServiceKit
//
//  Created by Darin Krauss on 10/17/19.
//  Copyright © 2019 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import NightscoutKit

extension StoredDosingDecision {
    
    var loopStatusIOB: IOBStatus? {
        guard let insulinOnBoard = insulinOnBoard else {
            return nil
        }
        return IOBStatus(timestamp: insulinOnBoard.startDate, iob: insulinOnBoard.value)
    }
    
    var loopStatusCOB: COBStatus? {
        guard let carbsOnBoard = carbsOnBoard else {
            return nil
        }
        return COBStatus(cob: carbsOnBoard.quantity.doubleValue(for: LoopUnit.gram), timestamp: carbsOnBoard.startDate)
    }
    
    var loopStatusPredicted: PredictedBG? {
        guard let predictedGlucose = predictedGlucose, let startDate = predictedGlucose.first?.startDate else {
            return nil
        }
        return PredictedBG(startDate: startDate, values: predictedGlucose.map { $0.quantity.hkQuantity })
    }
    
    var loopStatusAutomaticDoseRecommendation: NightscoutKit.AutomaticDoseRecommendation? {
        guard let automaticDoseRecommendation = automaticDoseRecommendation else {
            return nil
        }
        
        let nightscoutTempBasalAdjustment = TempBasalAdjustment(
            rate: automaticDoseRecommendation.basalAdjustment.unitsPerHour,
            duration: automaticDoseRecommendation.basalAdjustment.duration
        )
        
        return NightscoutKit.AutomaticDoseRecommendation(
            timestamp: date,
            tempBasalAdjustment: nightscoutTempBasalAdjustment,
            bolusVolume: automaticDoseRecommendation.bolusUnits ?? 0)
    }

    var loopStatusRecommendedBolus: Double? {
        guard let manualBolusRecommendation = manualBolusRecommendation else {
            return nil
        }
        return manualBolusRecommendation.recommendation.amount
    }

    var loopStatusBolusCalculation: BolusCalculation? {
        guard let manualBolusRequested = manualBolusRequested else {
            return nil
        }
        let glucose = manualGlucoseSample.map { ($0.quantity, $0.startDate) } ?? historicalGlucose?.last.map { ($0.quantity, $0.startDate) }
        return BolusCalculation(
            requested: manualBolusRequested,
            recommended: manualBolusRecommendation?.recommendation.amount,
            recommendationDate: manualBolusRecommendation?.date,
            carbs: carbEntry?.quantity.doubleValue(for: LoopUnit.gram),
            carbsDate: carbEntry?.startDate,
            carbSyncIdentifier: carbEntry?.syncIdentifier,
            glucose: glucose?.0.doubleValue(for: .milligramsPerDeciliter),
            glucoseDate: glucose?.1)
    }
    
    var loopStatusEnacted: LoopEnacted? {
        guard errors.isEmpty else {
            return nil
        }
        // NS needs to be updated to support an "enacted" field with no rate. Once that happens, we should not report a fake cancel here, and rate/duration should be nil instead of 0
        return LoopEnacted(
            rate: enactedTempBasal?.unitsPerHour ?? 0,
            duration: enactedTempBasal?.duration ?? 0,
            timestamp: date,
            received: true,
            bolusVolume: enactedBolusAmount ?? 0
        )
    }

    var loopStatusFailureReason: String? {
        return errors.first?.description
    }
    
    var pumpStatusBattery: BatteryStatus? {
        guard let pumpBatteryChargeRemaining = pumpManagerStatus?.pumpBatteryChargeRemaining else {
            return nil
        }
        return BatteryStatus(percent: Int(round(pumpBatteryChargeRemaining * 100)), voltage: nil, status: nil)
    }
    
    var pumpStatusBolusing: Bool {
        guard let pumpManagerStatus = pumpManagerStatus, case .inProgress = pumpManagerStatus.bolusState else {
            return false
        }
        return true
    }
    
    var pumpStatusReservoir: Double? {
        guard let lastReservoirValue = lastReservoirValue, lastReservoirValue.startDate > Date().addingTimeInterval(.minutes(-15)) else {
            return nil
        }
        return lastReservoirValue.unitVolume
    }
    
    var pumpStatus: PumpStatus? {
        guard let pumpManagerStatus = pumpManagerStatus else {
            return nil
        }

        return PumpStatus(
            clock: date,
            pumpID: pumpManagerStatus.device.localIdentifier ?? "Unknown",
            manufacturer: pumpManagerStatus.device.manufacturer,
            model: pumpManagerStatus.device.model,
            iob: nil,
            battery: pumpStatusBattery,
            suspended: pumpManagerStatus.basalDeliveryState?.isSuspended,
            bolusing: pumpStatusBolusing,
            reservoir: pumpStatusReservoir,
            secondsFromGMT: pumpManagerStatus.timeZone.secondsFromGMT(),
            reservoirDisplayOverride: pumpStatusHighlight?.localizedMessage,
            reservoirLevelOverride: pumpStatusHighlight?.reservoirLevelOverride
        )
    }
    
    var overrideStatus: NightscoutKit.OverrideStatus {
        guard let scheduleOverride = scheduleOverride, scheduleOverride.isActive(),
            let glucoseTargetRange = glucoseTargetRangeSchedule?.value(at: date) else
        {
            return NightscoutKit.OverrideStatus(timestamp: date, active: false)
        }
        
        let unit = glucoseTargetRangeSchedule?.unit ?? LoopUnit.milligramsPerDeciliter
        let lowerTarget = LoopQuantity(unit: unit, doubleValue: glucoseTargetRange.minValue)
        let upperTarget = LoopQuantity(unit: unit, doubleValue: glucoseTargetRange.maxValue)
        let currentCorrectionRange = CorrectionRange(minValue: lowerTarget.hkQuantity, maxValue: upperTarget.hkQuantity)
        let duration = scheduleOverride.duration != .indefinite ? round(scheduleOverride.actualEndDate.timeIntervalSince(date)): nil
        
        return NightscoutKit.OverrideStatus(name: scheduleOverride.context.name,
                                                  timestamp: date,
                                                  active: true,
                                                  currentCorrectionRange: currentCorrectionRange,
                                                  duration: duration,
                                                  multiplier: scheduleOverride.settings.insulinNeedsScaleFactor)
    }
    
    var uploaderStatus: UploaderStatus {
        let uploaderDevice = UIDevice.current
        let battery = uploaderDevice.isBatteryMonitoringEnabled ? Int(uploaderDevice.batteryLevel * 100) : 0
        let isCharging: Bool? = uploaderDevice.isBatteryMonitoringEnabled
            ? (uploaderDevice.batteryState == .charging || uploaderDevice.batteryState == .full)
            : nil
        return UploaderStatus(name: uploaderDevice.name, timestamp: date, battery: battery, isCharging: isCharging, timeZone: controllerTimeZone.identifier)
    }
    
    func deviceStatus(automaticDoseDecision: StoredDosingDecision?) -> DeviceStatus {
        return DeviceStatus(device: "loop://\(UIDevice.current.name)",
            timestamp: date,
            pumpStatus: pumpStatus,
            uploaderStatus: uploaderStatus,
            loopStatus: LoopStatus(name: Bundle.main.bundleDisplayName,
                                   version: Bundle.main.fullVersionString,
                                   timestamp: date,
                                   iob: loopStatusIOB,
                                   cob: loopStatusCOB,
                                   predicted: loopStatusPredicted,
                                   automaticDoseRecommendation: loopStatusAutomaticDoseRecommendation,
                                   recommendedBolus: loopStatusRecommendedBolus,
                                   bolusCalculation: loopStatusBolusCalculation,
                                   enacted: automaticDoseDecision?.loopStatusEnacted,
                                   failureReason: automaticDoseDecision?.loopStatusFailureReason,
                                   failureCode: automaticDoseDecision?.errors.first?.id,
                                   algorithmExperiments: (automaticDoseDecision?.algorithmExperiments ?? algorithmExperiments)?.map { $0.jsonObject },
                                   build: loopStatusBuild),
            overrideStatus: overrideStatus)
    }

    var loopStatusBuild: [String: String]? {
        guard let build = controllerStatus?.build else {
            return nil
        }
        return [
            "version": build.version,
            "buildNumber": build.buildNumber,
            "workspaceBranch": build.workspaceBranch,
            "workspaceRevision": build.workspaceRevision,
            "buildDate": build.buildDate,
        ].compactMapValues { $0 }
    }
    
}

extension StoredDosingDecision.Issue {
    var description: String {
        var description = id
        if let details = details {
            description += String(describing: details)
        }
        return description
    }
}

extension StoredDosingDecision.StoredDeviceHighlight {
    var reservoirLevelOverride: NightscoutSeverityLevel {
        switch state {
        case .normalPump, .normalCGM:
            return .none
        case .warning:
            return .warn
        case .critical:
            return .urgent
        }
    }
}

