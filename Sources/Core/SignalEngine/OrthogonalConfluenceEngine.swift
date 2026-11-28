import Foundation

public struct FeatureSnapshot: Sendable, Equatable {
    public let symbol: String
    public let marketKind: MarketKind
    public let timeframe: Timeframe
    public let atr14: Double
    public let ema9: Double
    public let ema21: Double
    public let rsi14: Double
    public let adx14: ADXReading
    public let bb20_2: BollingerReading
    public let bb20_25: BollingerReading
    public let kc20_15: KeltnerChannelReading
    public let bbwPercentile: Double
    public let linRegMomentum: Double
    public let brr: Double
    public let quant: QuantMathSnapshot
    public let regime: RegimeSnapshot
    public let isSqueezeReleaseExempt: Bool
}

public struct ConfluenceEvaluation: Sendable, Equatable {
    public let direction: TradeDirection?
    public let primaryStrategyID: StrategyID?
    public let desiredExpiry: ExpiryHorizon
    public let tier: ConfluenceTier?
    public let confluencePct: Int
    public let effectiveConfirmations: Int
    public let strongConfirmations: Int
    public let alignedItems: [ConfirmationItem]
    public let allItems: [ConfirmationItem]
    public let noSignalReason: NoSignalReason?
    public let featureSnapshot: FeatureSnapshot
    public let psychology: PsychologyAssessment
    public let hasConfirmedSweepReclaimWick: Bool

    public var isSignalValid: Bool {
        direction != nil && tier != nil && noSignalReason == nil
    }
}

/// KairOS v2 5-Family Orthogonal Confluence Engine (F1–F5, maxPerFamily = 1, N_eff >= 3).
///
/// Enforces:
/// - Zero double-counting across families (`F1 Macro`, `F2 Quant Volatility S1/S4`,
///   `F3 Dynamic S/R S2 + Psychology Modifier`, `F4 HTF Momentum S3`, `F5 OTC S5 / Manual 5s-30s S6`).
/// - Deterministic Opposing-Strong veto across ALL families + opposing F1 (any strength) hard veto.
/// - Exact 4-tier confluence mapping (`High 72–79%`, `Higher 80–85%`, `Very Strong 86–91%`, `Elite 92–96%`).
/// - Strict `NO SIGNAL FOUND` whenever any hard veto fires or `N_eff < 3`.
public enum OrthogonalConfluenceEngine {
    public struct SRZone: Sendable, Equatable {
        public let level: Double
        public let isSupport: Bool
        public let touches: Int
    }

    public static func evaluate(
        symbol: String,
        candles: [ClosedCandle],
        timeframe: Timeframe,
        marketKind: MarketKind,
        htfCandlesByTimeframe: [Timeframe: [ClosedCandle]] = [:],
        recentTicks: [RawTick] = [],
        requestedExpiry: ExpiryHorizon = .s60,
        serverNow: TimeInterval? = nil,
        liveNewsShockVeto: String? = nil,
        crowdTrapReading: CrowdTrapReading? = nil,
        fastStartMinBars: Int = 15,
        calibratedSampleCount: Int? = nil
    ) -> ConfluenceEvaluation {
        let minBars = max(10, min(35, fastStartMinBars))
        let nowEpoch = serverNow ?? (candles.last.map { $0.openTime + TimeInterval(timeframe.rawValue) } ?? Date().timeIntervalSince1970)
        let rawRegime = RegimeClassifier.classify(
            candles: candles,
            timeframe: timeframe,
            marketKind: marketKind,
            fastStartMinBars: minBars
        )
        let quant = QuantMathEngine.evaluateSnapshot(candles: candles, timeframe: timeframe)
        let warmupTier = rawRegime.warmupTier
        let isFastStart = (warmupTier == .fastStart)

        let closes = candles.map(\.close)
        let atrPeriod = isFastStart ? min(10, max(2, candles.count - 1)) : 14
        let bbPeriod = isFastStart ? max(5, min(14, candles.count)) : 20
        let kcPeriod = isFastStart ? max(5, min(14, candles.count)) : 20
        let rsiPeriod = isFastStart ? min(14, max(2, candles.count - 1)) : 14

        let atrSeries = VectorIndicators.wilderATR(candles: candles, period: atrPeriod)
        let ema5Series = VectorIndicators.ema(values: closes, period: 5)
        let ema9Series = VectorIndicators.ema(values: closes, period: 9)
        let ema14Series = VectorIndicators.ema(values: closes, period: 14)
        let ema21Series = VectorIndicators.ema(values: closes, period: 21)
        let rsi7Series = VectorIndicators.rsi(closes: closes, period: 7)
        let rsi14Series = VectorIndicators.rsi(closes: closes, period: rsiPeriod)
        let bb2Series = VectorIndicators.bollingerBands(closes: closes, period: bbPeriod, multiplier: 2.0)
        let bb25Series = VectorIndicators.bollingerBands(closes: closes, period: bbPeriod, multiplier: 2.5)
        let kcSeries = VectorIndicators.keltnerChannel(candles: candles, period: kcPeriod, atrMultiplier: 1.5)
        let adxSeries = VectorIndicators.adx(candles: candles, period: 14)
        let bbwSeries = VectorIndicators.bollingerBandWidthSeries(bb: bb2Series)
        let linRegSeries = VectorIndicators.linRegMomentum(candles: candles, period: bbPeriod)

        let idx = max(0, candles.count - 1)
        let curATR = atrSeries.last ?? 0.0001
        let curBar = candles.last
        let curClose = curBar?.close ?? 0.0
        let curBB2 = bb2Series.last ?? BollingerReading(middle: curClose, upper: curClose, lower: curClose, stdDev: 0)
        let curBB25 = bb25Series.last ?? curBB2
        let curKC = kcSeries.last ?? KeltnerChannelReading(middle: curClose, upper: curClose, lower: curClose, atr: curATR)
        let curADX = adxSeries.last ?? ADXReading(adx: 0, plusDI: 0, minusDI: 0, isRising: false)
        let curBBWPct = VectorIndicators.bollingerBandWidthPercentile(bbwSeries: bbwSeries, at: idx, lookback: 100)
        let curLinReg = linRegSeries.last ?? 0.0
        let curBRR = curBar.map(VectorIndicators.bodyToRangeRatio(of:)) ?? 0.0

        // Detect S4 Squeeze Release first so bar t can be exempted from Pin-Risk isLowVolBlocked
        let s4Vote = evaluateS4SqueezeRelease(
            candles: candles,
            bb2: bb2Series,
            kc: kcSeries,
            bbwSeries: bbwSeries,
            linReg: linRegSeries,
            atr14: curATR
        )
        let isSqueezeExempt = (s4Vote != nil)

        // Pin-risk check: in Tier 1 Fast-Start bypass 120-bar EWMA low-vol percentile;
        // always keep Doji cluster & dead-feed active; exempt S4 squeeze release from low-vol block only.
        let ewmaSnap = VectorIndicators.ewmaVolatilityAndPinRisk(candles: candles, timeframe: timeframe)
        let isDeadFeed = !curATR.isFinite || curATR <= 1e-12
        let effectivePinBlocked: Bool = {
            if ewmaSnap.isDojiClusterBlocked || isDeadFeed {
                return true
            }
            if isFastStart {
                return false
            }
            return ewmaSnap.isLowVolBlocked && !isSqueezeExempt
        }()

        let regime: RegimeSnapshot
        if rawRegime.isPinRiskBlocked != effectivePinBlocked {
            regime = RegimeSnapshot(
                regime: rawRegime.regime,
                hurstH2: rawRegime.hurstH2,
                varianceRatio4: rawRegime.varianceRatio4,
                zStar4: rawRegime.zStar4,
                chop14: rawRegime.chop14,
                ewmaVolatility: rawRegime.ewmaVolatility,
                ewmaVolPercentile120: rawRegime.ewmaVolPercentile120,
                isPinRiskBlocked: effectivePinBlocked,
                kalmanLevel: rawRegime.kalmanLevel,
                kalmanVelocity: rawRegime.kalmanVelocity,
                kalmanInnovationZ: rawRegime.kalmanInnovationZ,
                ouGamma: rawRegime.ouGamma,
                ouHalfLifeBars: rawRegime.ouHalfLifeBars,
                session: rawRegime.session,
                regimeWeight: rawRegime.regimeWeight,
                warmupTier: rawRegime.warmupTier
            )
        } else {
            regime = rawRegime
        }

        let features = FeatureSnapshot(
            symbol: symbol,
            marketKind: marketKind,
            timeframe: timeframe,
            atr14: curATR,
            ema9: ema9Series.last ?? curClose,
            ema21: ema21Series.last ?? curClose,
            rsi14: rsi14Series.last ?? 50.0,
            adx14: curADX,
            bb20_2: curBB2,
            bb20_25: curBB25,
            kc20_15: curKC,
            bbwPercentile: curBBWPct,
            linRegMomentum: curLinReg,
            brr: curBRR,
            quant: quant,
            regime: regime,
            isSqueezeReleaseExempt: isSqueezeExempt
        )

        // Compute S2 Dynamic S/R zones (micro swings in Tier 1, full zones in Tier 2/3) + brick-wall clearance
        let zones = detectDynamicSRZones(candles: candles, atr14: curATR, isFastStart: isFastStart)
        let (nearestZone, distStructATR, callClearanceATR, putClearanceATR) = computeStructureClearance(
            close: curClose,
            atr14: curATR,
            zones: zones
        )

        let psych = MarketPsychologyEngine.evaluate(
            candles: candles,
            timeframe: timeframe,
            marketKind: marketKind,
            atr14: curATR,
            bandZ: quant.zLow,
            distStructATR: distStructATR,
            callClearanceATR: callClearanceATR,
            putClearanceATR: putClearanceATR,
            liveNewsShockVeto: liveNewsShockVeto
        )

        let defaultDesiredExpiry: ExpiryHorizon = {
            if timeframe.isUltraShortManualOnly {
                return timeframe == .s5 ? .s5 : .s30
            }
            if let ouExp = quant.ou.recommendedAutoExpiry {
                return ouExp
            }
            return requestedExpiry
        }()

        guard candles.count >= minBars, let barT = curBar, curATR > 1e-12 else {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .other("Insufficient bars (\(candles.count)/\(minBars))")
            )
        }

        // Quant hard vetoes:
        // - Tier 1 Fast-Start: bypass 100-bar VRR and PE_4; keep tieFraction > 0.30 hard veto.
        // - Tier 2/3: enforce full quant.hardVetoReason.
        if isFastStart {
            if quant.entropy.tieFraction > 0.30 {
                return makeEmptyEvaluation(
                    features: features,
                    psych: psych,
                    desiredExpiry: defaultDesiredExpiry,
                    reason: .hardVeto(String(format: "Flat/Stale Price Action (Tie %.0f%% > 30%%)", quant.entropy.tieFraction * 100.0))
                )
            }
        } else if let qVeto = quant.hardVetoReason {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto(qVeto)
            )
        }

        if effectivePinBlocked {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto("Pin-Risk / Doji Cluster Veto")
            )
        }

        if let generalVeto = psych.generalHardVeto {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto(generalVeto)
            )
        }

        // MARK: Evaluate 5 Orthogonal Families (max 1 vote per family)

        var familyVotes: [ConfirmationItem] = []

        // F1: Macro HTF Structure (5m / 10m / 30m) — in Tier 1 Fast-Start, fall back to causal EMA(5/9/14)+Kalman anchor if HTF < 12 bars
        let htfBars = selectMacroHTFBars(timeframe: timeframe, htfMap: htfCandlesByTimeframe, fallback: candles)
        let f1Item: ConfirmationItem?
        if isFastStart && htfBars.count < 12 {
            f1Item = evaluateFastStartF1Anchor(
                ema5: ema5Series,
                ema9: ema9Series,
                ema14: ema14Series,
                quant: quant,
                bar: barT
            )
        } else {
            f1Item = evaluateFamilyF1MacroStructure(
                symbol: symbol,
                marketKind: marketKind,
                htfCandles: htfBars,
                currentPrice: barT.close,
                serverNow: nowEpoch
            ) ?? (isFastStart ? evaluateFastStartF1Anchor(
                ema5: ema5Series,
                ema9: ema9Series,
                ema14: ema14Series,
                quant: quant,
                bar: barT
            ) : nil)
        }
        if let f1Item { familyVotes.append(f1Item) }

        // F2: Quant Volatility (S1 Mean-Reversion sweep-and-reclaim OR S4 Squeeze Breakout)
        let f2Result = evaluateFamilyF2QuantVolatility(
            candles: candles,
            bb2Series: bb2Series,
            features: features,
            s4Vote: s4Vote,
            isFastStart: isFastStart
        )
        if let f2Veto = f2Result.hardVeto {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto(f2Veto)
            )
        }
        if let f2Item = f2Result.item { familyVotes.append(f2Item) }

        // F3: Dynamic S/R (S2) + MarketPsychologyEngine Modifier (Exact Single-Vote Contract)
        if let f3Item = evaluateFamilyF3DynamicSR(
            bar: barT,
            atr14: curATR,
            nearestZone: nearestZone,
            psych: psych
        ) {
            familyVotes.append(f3Item)
        }

        // F4: HTF Momentum (S3a / S3b + Fast-Start EMA(5/9/14) + Live FX Intra-Candle Phase)
        let f4Result = evaluateFamilyF4HTFMomentum(
            candles: candles,
            timeframe: timeframe,
            marketKind: marketKind,
            ema5: ema5Series,
            ema9: ema9Series,
            ema14: ema14Series,
            ema21: ema21Series,
            rsi7: rsi7Series,
            rsi14: rsi14Series,
            features: features,
            htfCandles: htfBars,
            expirySec: Double(defaultDesiredExpiry.rawValue),
            serverNow: nowEpoch,
            isFastStart: isFastStart
        )
        if let f4Item = f4Result.item { familyVotes.append(f4Item) }

        // F5: OTC S5 Exhaustion (4-bar in Tier 1, 5-bar in Tier 2/3) OR Manual 5s/30s S6 OR Fast-Start EMA Tick Imbalance
        let f5Result = evaluateFamilyF5MicroOrOTC(
            candles: candles,
            timeframe: timeframe,
            marketKind: marketKind,
            atr14: curATR,
            quant: quant,
            htfCandles: htfBars,
            recentTicks: recentTicks,
            isFastStart: isFastStart
        )
        if let f5Veto = f5Result.hardVeto {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto(f5Veto)
            )
        }
        if let f5Item = f5Result.item { familyVotes.append(f5Item) }

        // MARK: Deterministic Directional Consensus & Voting

        let callVotes = familyVotes.filter { $0.direction == .call }
        let putVotes = familyVotes.filter { $0.direction == .put }

        let candidateDirection: TradeDirection
        let aligned: [ConfirmationItem]
        let opposing: [ConfirmationItem]

        if callVotes.count > putVotes.count {
            candidateDirection = .call
            aligned = callVotes
            opposing = putVotes
        } else if putVotes.count > callVotes.count {
            candidateDirection = .put
            aligned = putVotes
            opposing = callVotes
        } else if !callVotes.isEmpty {
            let callStrong = callVotes.filter { $0.strength == .strong }.count
            let putStrong = putVotes.filter { $0.strength == .strong }.count
            if callStrong != putStrong {
                candidateDirection = callStrong > putStrong ? .call : .put
            } else {
                let cq = callVotes.map(\.quality).reduce(0, +)
                let pq = putVotes.map(\.quality).reduce(0, +)
                candidateDirection = cq >= pq ? .call : .put
            }
            aligned = candidateDirection == .call ? callVotes : putVotes
            opposing = candidateDirection == .call ? putVotes : callVotes
        } else {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .insufficientConfluence(aligned: 0, required: 3)
            )
        }

        // Directional psychology hard veto (FOMO Climax / Brick-Wall Clearance)
        if let dirVeto = psych.hardVetoReason(for: candidateDirection) {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto(dirVeto)
            )
        }

        // Live FX Intra-Candle Phase veto if applicable
        if let phaseVeto = f4Result.hardVeto {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto(phaseVeto)
            )
        }

        // OTC Crowd Trap check
        let hasSweepWick = (candidateDirection == .call ? psych.lwr : psych.uwr) >= 0.35
        if marketKind == .otc, let crowd = crowdTrapReading,
           crowd.blocks(direction: candidateDirection, hasConfirmedSweepReclaimWick: hasSweepWick)
        {
            return makeEmptyEvaluation(
                features: features,
                psych: psych,
                desiredExpiry: defaultDesiredExpiry,
                reason: .hardVeto("OTC Crowd-Trap / Round-Number Pin Veto")
            )
        }

        // Opposing F1 (any strength) = hard veto
        if opposing.contains(where: { $0.family == .macroStructure }) {
            return ConfluenceEvaluation(
                direction: nil, primaryStrategyID: nil, desiredExpiry: defaultDesiredExpiry,
                tier: nil, confluencePct: 0, effectiveConfirmations: 0, strongConfirmations: 0,
                alignedItems: aligned, allItems: familyVotes,
                noSignalReason: .opposingStructure,
                featureSnapshot: features, psychology: psych,
                hasConfirmedSweepReclaimWick: hasSweepWick
            )
        }

        // Deterministic Opposing-Strong Veto across ALL families
        let nOppStrong = opposing.filter { $0.strength == .strong }.count
        if nOppStrong > 0 {
            return ConfluenceEvaluation(
                direction: nil, primaryStrategyID: nil, desiredExpiry: defaultDesiredExpiry,
                tier: nil, confluencePct: 0, effectiveConfirmations: 0, strongConfirmations: 0,
                alignedItems: aligned, allItems: familyVotes,
                noSignalReason: .opposingStrongConfirmation,
                featureSnapshot: features, psychology: psych,
                hasConfirmedSweepReclaimWick: hasSweepWick
            )
        }

        let nOppStandard = opposing.filter { $0.strength == .standard }.count
        let nEff = aligned.count - nOppStandard
        guard nEff >= 3 else {
            return ConfluenceEvaluation(
                direction: nil, primaryStrategyID: nil, desiredExpiry: defaultDesiredExpiry,
                tier: nil, confluencePct: 0, effectiveConfirmations: max(0, nEff), strongConfirmations: 0,
                alignedItems: aligned, allItems: familyVotes,
                noSignalReason: .insufficientConfluence(aligned: max(0, nEff), required: 3),
                featureSnapshot: features, psychology: psych,
                hasConfirmedSweepReclaimWick: hasSweepWick
            )
        }

        // Anchor & Trigger structural requirement:
        // Anchor = F1 on Live; F1 or F3 on OTC (or F3 in Fast-Start when HTF < 12 bars). Trigger = F2, F4, or F5.
        let hasAnchor: Bool
        if marketKind == .live && !isFastStart {
            hasAnchor = aligned.contains { $0.family == .macroStructure }
        } else {
            hasAnchor = aligned.contains { $0.family == .macroStructure || $0.family == .dynamicSRPsychology }
        }
        let hasTrigger = aligned.contains {
            $0.family == .quantVolatility || $0.family == .htfMomentum || $0.family == .microExhaustion
        }
        guard hasAnchor && hasTrigger else {
            return ConfluenceEvaluation(
                direction: nil, primaryStrategyID: nil, desiredExpiry: defaultDesiredExpiry,
                tier: nil, confluencePct: 0, effectiveConfirmations: nEff, strongConfirmations: 0,
                alignedItems: aligned, allItems: familyVotes,
                noSignalReason: .missingAnchorOrTrigger,
                featureSnapshot: features, psychology: psych,
                hasConfirmedSweepReclaimWick: hasSweepWick
            )
        }

        // Exact 4-Tier Mapping with Continuous 3-Tier Confidence Caps & Soft PE_3 Penalty
        let sAligned = aligned.filter { $0.strength == .strong }.count
        let eligibleFamilies = (marketKind == .live && timeframe.rawValue >= Timeframe.m1.rawValue && !isFastStart) ? 4 : 5
        let qBar = aligned.map(\.quality).reduce(0.0, +) / Double(max(1, aligned.count))

        let rawTier = Self.mapConfluenceTier(
            nEff: nEff,
            sAligned: sAligned,
            eligibleFamilies: eligibleFamilies
        )
        let tierRange = rawTier.rangePct
        var pct = tierRange.lowerBound + Int((Double(tierRange.upperBound - tierRange.lowerBound) * max(0.0, min(1.0, qBar))).rounded())

        // Soft -6% noise penalty for Miller-Madow PE_3 high-noise warning below N = 65
        if warmupTier != .fullQuant && quant.entropy.isHighNoiseWarning {
            pct -= 6
        }

        // Enforce continuous 3-tier confidence ceilings:
        // Tier 1 (.fastStart): <= 78%
        // Tier 2 (.standard):  <= 85%
        // Tier 3 Uncalibrated: <= 91%
        // Tier 3 Full Maturity (N >= 120 && >= 30 calibrated trades): <= 96%
        let confidenceCeiling: Int
        switch warmupTier {
        case .cold:
            confidenceCeiling = 0
        case .fastStart:
            confidenceCeiling = 78
        case .standard:
            confidenceCeiling = 85
        case .fullQuant:
            let hasFullMaturity = candles.count >= 120 && (calibratedSampleCount ?? 0) >= StatisticalCalibration.minCalibratedSampleCount
            confidenceCeiling = hasFullMaturity ? 96 : 91
        }
        pct = min(pct, confidenceCeiling)

        // Suppress actionable signals below 72% across all tiers
        guard pct >= 72 else {
            return ConfluenceEvaluation(
                direction: nil, primaryStrategyID: nil, desiredExpiry: defaultDesiredExpiry,
                tier: nil, confluencePct: max(0, pct), effectiveConfirmations: nEff, strongConfirmations: sAligned,
                alignedItems: aligned, allItems: familyVotes,
                noSignalReason: .insufficientConfluence(aligned: nEff, required: 3),
                featureSnapshot: features, psychology: psych,
                hasConfirmedSweepReclaimWick: hasSweepWick
            )
        }

        let effectiveTier: ConfluenceTier = {
            if pct >= 92 { return .elite }
            if pct >= 86 { return .veryStrong }
            if pct >= 80 { return .higher }
            return .high
        }()

        let primaryStrategy = selectPrimaryStrategyID(
            aligned: aligned,
            timeframe: timeframe,
            marketKind: marketKind,
            isSqueeze: isSqueezeExempt
        )

        return ConfluenceEvaluation(
            direction: candidateDirection,
            primaryStrategyID: primaryStrategy,
            desiredExpiry: defaultDesiredExpiry,
            tier: effectiveTier,
            confluencePct: pct,
            effectiveConfirmations: nEff,
            strongConfirmations: sAligned,
            alignedItems: aligned,
            allItems: familyVotes,
            noSignalReason: nil,
            featureSnapshot: features,
            psychology: psych,
            hasConfirmedSweepReclaimWick: hasSweepWick
        )
    }

    /// Exact 4-tier confluence mapping from Section 2.4.
    public static func mapConfluenceTier(
        nEff: Int,
        sAligned: Int,
        eligibleFamilies: Int
    ) -> ConfluenceTier {
        if (nEff >= 5 && sAligned >= 1) || (eligibleFamilies == 4 && nEff >= 4 && sAligned >= 2) {
            return .elite
        }
        if (nEff == 4 && sAligned >= 1 && (eligibleFamilies == 5 || sAligned == 1)) || (nEff >= 5 && sAligned == 0) {
            return .veryStrong
        }
        if (nEff == 3 && sAligned >= 1) || (nEff == 4 && sAligned == 0) {
            return .higher
        }
        return .high
    }

    // MARK: - Family F1: Macro HTF Structure (5m / 10m / 30m)

    private static func selectMacroHTFBars(
        timeframe: Timeframe,
        htfMap: [Timeframe: [ClosedCandle]],
        fallback: [ClosedCandle]
    ) -> [ClosedCandle] {
        let preferred: [Timeframe]
        switch timeframe {
        case .s5, .s30, .m1:
            preferred = [.m5, .m10, .m30]
        case .m2, .m3:
            preferred = [.m10, .m30, .m5]
        case .m5, .m10:
            preferred = [.m30, .m10, .m5]
        case .m30, .h1:
            preferred = [.m30, .h1]
        }
        for tf in preferred {
            if let bars = htfMap[tf], bars.count >= 15 {
                return bars
            }
        }
        return fallback
    }

    private static func evaluateFamilyF1MacroStructure(
        symbol: String,
        marketKind: MarketKind,
        htfCandles: [ClosedCandle],
        currentPrice: Double,
        serverNow: TimeInterval
    ) -> ConfirmationItem? {
        guard htfCandles.count >= 12 else { return nil }
        let htfTF = htfCandles.last?.timeframe ?? .m5
        let fractalK = (htfTF.rawValue >= Timeframe.m30.rawValue) ? 2 : 3
        let atrHTF = VectorIndicators.wilderATR(candles: htfCandles, period: 14).last ?? 0.0001
        guard atrHTF > 1e-12 else { return nil }

        let n = htfCandles.count
        var swingHighs: [(idx: Int, price: Double)] = []
        var swingLows: [(idx: Int, price: Double)] = []

        if n >= (2 * fractalK) + 1 {
            for p in fractalK..<(n - fractalK) {
                var isH = true
                var isL = true
                for j in (p - fractalK)...(p + fractalK) where j != p {
                    if htfCandles[j].high > htfCandles[p].high { isH = false }
                    if htfCandles[j].low < htfCandles[p].low { isL = false }
                }
                if isH { swingHighs.append((p, htfCandles[p].high)) }
                if isL { swingLows.append((p, htfCandles[p].low)) }
            }
        }

        let lastBar = htfCandles[n - 1]
        let prevBar = htfCandles[n - 2]
        let lastRange = max(lastBar.high - lastBar.low, 1e-12)
        let lastBody = abs(lastBar.close - lastBar.open)
        let lastBRR = lastBody / lastRange

        var bullScore = 0.0
        var bearScore = 0.0
        var bullTags: [String] = []
        var bearTags: [String] = []

        // 1. Liquidity Sweep + Reclaim (single-bar wick >= 0.45*range OR 2-bar reclaim) + EQH/EQL
        if let lastSL = swingLows.last {
            let sweepDepth = lastSL.price - lastBar.low
            let lwr = VectorIndicators.lowerWickRatio(of: lastBar)
            let singleBarReclaim = sweepDepth >= 0.10 * atrHTF && sweepDepth <= 1.25 * atrHTF
                && lastBar.close > lastSL.price && lwr >= 0.45
            let twoBarReclaim = (lastSL.price - prevBar.low) >= 0.10 * atrHTF
                && (lastSL.price - prevBar.low) <= 1.25 * atrHTF
                && lastBar.close > lastSL.price && lastBar.close > lastBar.open
            if singleBarReclaim || twoBarReclaim {
                bullScore += 0.55
                bullTags.append("SSL Sweep")
            }
            if swingLows.count >= 2 {
                let prevSL = swingLows[swingLows.count - 2]
                if abs(lastSL.price - prevSL.price) <= 0.15 * atrHTF && currentPrice >= lastSL.price {
                    bullScore += 0.20
                    bullTags.append("EQL")
                }
            }
        }
        if let lastSH = swingHighs.last {
            let sweepDepth = lastBar.high - lastSH.price
            let uwr = VectorIndicators.upperWickRatio(of: lastBar)
            let singleBarReclaim = sweepDepth >= 0.10 * atrHTF && sweepDepth <= 1.25 * atrHTF
                && lastBar.close < lastSH.price && uwr >= 0.45
            let twoBarReclaim = (prevBar.high - lastSH.price) >= 0.10 * atrHTF
                && (prevBar.high - lastSH.price) <= 1.25 * atrHTF
                && lastBar.close < lastSH.price && lastBar.close < lastBar.open
            if singleBarReclaim || twoBarReclaim {
                bearScore += 0.55
                bearTags.append("BSL Sweep")
            }
            if swingHighs.count >= 2 {
                let prevSH = swingHighs[swingHighs.count - 2]
                if abs(lastSH.price - prevSH.price) <= 0.15 * atrHTF && currentPrice <= lastSH.price {
                    bearScore += 0.20
                    bearTags.append("EQH")
                }
            }
        }

        // 2. Displacement (body >= 1.20 * ATR_HTF, BRR >= 0.60) & BOS / CHoCH
        let isDisplacement = lastBody >= 1.20 * atrHTF && lastBRR >= 0.60
        if isDisplacement {
            if lastBar.close > lastBar.open {
                bullScore += 0.40
                bullTags.append("Displacement")
            } else if lastBar.close < lastBar.open {
                bearScore += 0.40
                bearTags.append("Displacement")
            }
        }
        if let lastSH = swingHighs.last, lastBar.close > lastSH.price {
            bullScore += 0.35
            bullTags.append("BOS+")
        }
        if let lastSL = swingLows.last, lastBar.close < lastSL.price {
            bearScore += 0.35
            bearTags.append("BOS-")
        }

        // 3. Unmitigated FVG (gap >= 0.25 * ATR_HTF) & Fresh Order Block (maxAge 30, priorTouches == 0)
        let fvgStart = max(2, n - 15)
        for i in fvgStart..<n {
            let bullGap = htfCandles[i].low - htfCandles[i - 2].high
            if bullGap >= 0.25 * atrHTF {
                let mitigated = (i < n - 1) && htfCandles[(i + 1)..<n].contains { $0.low <= htfCandles[i - 2].high }
                if !mitigated && currentPrice >= htfCandles[i - 2].high - 0.30 * atrHTF {
                    bullScore += 0.30
                    bullTags.append("FVG+")
                    break
                }
            }
            let bearGap = htfCandles[i - 2].low - htfCandles[i].high
            if bearGap >= 0.25 * atrHTF {
                let mitigated = (i < n - 1) && htfCandles[(i + 1)..<n].contains { $0.high >= htfCandles[i - 2].low }
                if !mitigated && currentPrice <= htfCandles[i - 2].low + 0.30 * atrHTF {
                    bearScore += 0.30
                    bearTags.append("FVG-")
                    break
                }
            }
        }

        // Fresh OB check (maxAge 30 HTF bars, priorTouches == 0)
        let obStart = max(1, n - 30)
        for i in stride(from: n - 2, through: obStart, by: -1) {
            let nextB = htfCandles[i + 1]
            let nextBody = abs(nextB.close - nextB.open)
            let nextBRR = VectorIndicators.bodyToRangeRatio(of: nextB)
            guard nextBody >= 1.20 * atrHTF && nextBRR >= 0.60 else { continue }
            let ob = htfCandles[i]
            if nextB.close > nextB.open && ob.close < ob.open {
                let touchedBefore = (i + 2 < n - 1) && htfCandles[(i + 2)..<(n - 1)].contains { $0.low <= ob.high }
                if !touchedBefore && currentPrice >= ob.low && currentPrice <= ob.high + 0.25 * atrHTF {
                    bullScore += 0.35
                    bullTags.append("Fresh OB+")
                    break
                }
            } else if nextB.close < nextB.open && ob.close > ob.open {
                let touchedBefore = (i + 2 < n - 1) && htfCandles[(i + 2)..<(n - 1)].contains { $0.high >= ob.low }
                if !touchedBefore && currentPrice <= ob.high && currentPrice >= ob.low - 0.25 * atrHTF {
                    bearScore += 0.35
                    bearTags.append("Fresh OB-")
                    break
                }
            }
        }

        // 4. DST-Aware Judas Swing (Live FX / Indices ONLY; strictly disabled on OTC)
        if marketKind == .live && isInDSTJudasWindow(symbol: symbol, utcEpoch: serverNow) {
            if bullScore > bearScore && bullTags.contains("SSL Sweep") {
                bullScore += 0.25
                bullTags.append("Judas")
            } else if bearScore > bullScore && bearTags.contains("BSL Sweep") {
                bearScore += 0.25
                bearTags.append("Judas")
            }
        }

        let minThreshold = 0.35
        if bullScore >= minThreshold && bullScore > bearScore + 0.10 {
            let strength: ConfirmationStrength = bullScore >= 0.75 ? .strong : .standard
            return ConfirmationItem(
                family: .macroStructure,
                direction: .call,
                strength: strength,
                quality: min(1.0, bullScore),
                label: "F1 Macro \(bullTags.prefix(2).joined(separator: "+"))",
                detail: "HTF \(htfTF.displayLabel) bullish structure"
            )
        }
        if bearScore >= minThreshold && bearScore > bullScore + 0.10 {
            let strength: ConfirmationStrength = bearScore >= 0.75 ? .strong : .standard
            return ConfirmationItem(
                family: .macroStructure,
                direction: .put,
                strength: strength,
                quality: min(1.0, bearScore),
                label: "F1 Macro \(bearTags.prefix(2).joined(separator: "+"))",
                detail: "HTF \(htfTF.displayLabel) bearish structure"
            )
        }
        return nil
    }

    /// Causal Tier-1 Fast-Start macro anchor using EMA(5/9/14) alignment + Joseph Kalman velocity
    /// when HTF candles have < 12 bars.
    private static func evaluateFastStartF1Anchor(
        ema5: [Double],
        ema9: [Double],
        ema14: [Double],
        quant: QuantMathSnapshot,
        bar: ClosedCandle
    ) -> ConfirmationItem? {
        guard let e5 = ema5.last, let e9 = ema9.last, let e14 = ema14.last else { return nil }
        let bullStack = e5 > e9 && e9 > e14
        let bearStack = e5 < e9 && e9 < e14

        if bullStack || (quant.kalman.velocityZ >= 0.80 && bar.close >= e9) {
            return ConfirmationItem(
                family: .macroStructure,
                direction: .call,
                strength: .standard,
                quality: bullStack ? 0.68 : 0.56,
                label: "F1 Fast-Start Bullish Trend",
                detail: String(format: "EMA5/9/14 bull • VelZ %+.2f", quant.kalman.velocityZ)
            )
        }
        if bearStack || (quant.kalman.velocityZ <= -0.80 && bar.close <= e9) {
            return ConfirmationItem(
                family: .macroStructure,
                direction: .put,
                strength: .standard,
                quality: bearStack ? 0.68 : 0.56,
                label: "F1 Fast-Start Bearish Trend",
                detail: String(format: "EMA5/9/14 bear • VelZ %+.2f", quant.kalman.velocityZ)
            )
        }
        return nil
    }

    /// DST-aware London (`08:00–08:30 Europe/London`) and New York (`08:00–08:30 America/New_York` FX
    /// or `09:30–10:00 America/New_York` indices) Judas Swing killzone check.
    public static func isInDSTJudasWindow(symbol: String, utcEpoch: TimeInterval) -> Bool {
        let date = Date(timeIntervalSince1970: utcEpoch)
        let upper = symbol.uppercased()
        let isIndex = upper.contains("US30") || upper.contains("NAS") || upper.contains("SPX")
            || upper.contains("NDX") || upper.contains("DOW") || upper.contains("US100") || upper.contains("US500")

        if let londonTZ = TimeZone(identifier: "Europe/London") {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = londonTZ
            let c = cal.dateComponents([.hour, .minute], from: date)
            let mins = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            if mins >= 480 && mins <= 510 { return true } // 08:00–08:30 London
        }
        if let nyTZ = TimeZone(identifier: "America/New_York") {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = nyTZ
            let c = cal.dateComponents([.hour, .minute], from: date)
            let mins = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            if isIndex {
                if mins >= 570 && mins <= 600 { return true } // 09:30–10:00 NY indices
            } else {
                if mins >= 480 && mins <= 510 { return true } // 08:00–08:30 NY FX
            }
        }
        return false
    }

    // MARK: - Family F2: Quant Volatility (S1 Mean-Reversion OR S4 Squeeze Breakout)

    private static func evaluateFamilyF2QuantVolatility(
        candles: [ClosedCandle],
        bb2Series: [BollingerReading],
        features: FeatureSnapshot,
        s4Vote: ConfirmationItem?,
        isFastStart: Bool
    ) -> (item: ConfirmationItem?, hardVeto: String?) {
        // S4 Squeeze Breakout takes precedence when squeeze release fires in trending/release regime
        if let s4Vote, features.regime.regime != .meanReverting {
            return (s4Vote, nil)
        }

        // S1 Quant Mean-Reversion (Sweep-and-Reclaim Rule)
        guard features.regime.regime == .meanReverting,
              candles.count >= 2,
              bb2Series.count == candles.count
        else {
            return (s4Vote, nil)
        }

        let idx = candles.count - 1
        let prev = idx - 1
        let bar = candles[idx]
        let prevBar = candles[prev]
        let bb = bb2Series[idx]
        let prevBB = bb2Series[prev]

        if !isFastStart {
            // Hard veto if ADX(14) > 35 && rising
            if features.adx14.adx > 35.0 && features.adx14.isRising {
                return (nil, String(format: "S1 ADX Trend Veto (ADX %.1f > 35 rising)", features.adx14.adx))
            }
            guard features.adx14.adx <= 30.0 && !features.adx14.isRising else {
                return (nil, nil)
            }
            guard !features.quant.volatility.isMeanReversionVetoed else {
                return (nil, nil)
            }
        }

        guard bb.stdDev > 1e-12 else { return (nil, nil) }

        let prevStd = prevBB.stdDev > 1e-12 ? prevBB.stdDev : bb.stdDev
        let zLowBar = (bar.low - bb.middle) / bb.stdDev
        let zLowPrev = (prevBar.low - prevBB.middle) / prevStd
        let zLow = min(zLowBar, zLowPrev)

        let zHighBar = (bar.high - bb.middle) / bb.stdDev
        let zHighPrev = (prevBar.high - prevBB.middle) / prevStd
        let zHigh = max(zHighBar, zHighPrev)

        let lwr = VectorIndicators.lowerWickRatio(of: bar)
        let uwr = VectorIndicators.upperWickRatio(of: bar)

        // BUY (CALL): (bar[t].low <= bb.lower OR bar[t-1].low <= prevBB.lower)
        //             AND zLow <= -2.0 AND bar[t].close > bb.lower
        //             AND (bar[t].close > bar[t].open OR lwr >= 0.35)
        let sweptLower = (bar.low <= bb.lower) || (prevBar.low <= prevBB.lower)
        if sweptLower
            && zLow <= -2.0
            && bar.close > bb.lower
            && (bar.close > bar.open || lwr >= 0.35)
        {
            let absZ = abs(zLow)
            let isStrong = (absZ >= 2.5 && (bar.low <= features.bb20_25.lower || lwr >= 0.45))
            let q = min(1.0, 0.58 + (min(absZ, 3.5) - 2.0) * 0.22 + lwr * 0.22)
            return (
                ConfirmationItem(
                    family: .quantVolatility,
                    direction: .call,
                    strength: isStrong ? .strong : .standard,
                    quality: q,
                    label: "F2 S1 Quant MR",
                    detail: String(format: "Zlow=%.2f LWR=%.0f%%", zLow, lwr * 100)
                ),
                nil
            )
        }

        // SELL (PUT): (bar[t].high >= bb.upper OR bar[t-1].high >= prevBB.upper)
        //             AND zHigh >= +2.0 AND bar[t].close < bb.upper
        //             AND (bar[t].close < bar[t].open OR uwr >= 0.35)
        let sweptUpper = (bar.high >= bb.upper) || (prevBar.high >= prevBB.upper)
        if sweptUpper
            && zHigh >= 2.0
            && bar.close < bb.upper
            && (bar.close < bar.open || uwr >= 0.35)
        {
            let absZ = abs(zHigh)
            let isStrong = (absZ >= 2.5 && (bar.high >= features.bb20_25.upper || uwr >= 0.45))
            let q = min(1.0, 0.58 + (min(absZ, 3.5) - 2.0) * 0.22 + uwr * 0.22)
            return (
                ConfirmationItem(
                    family: .quantVolatility,
                    direction: .put,
                    strength: isStrong ? .strong : .standard,
                    quality: q,
                    label: "F2 S1 Quant MR",
                    detail: String(format: "Zhigh=%.2f UWR=%.0f%%", zHigh, uwr * 100)
                ),
                nil
            )
        }

        return (nil, nil)
    }

    private static func evaluateS4SqueezeRelease(
        candles: [ClosedCandle],
        bb2: [BollingerReading],
        kc: [KeltnerChannelReading],
        bbwSeries: [Double],
        linReg: [Double],
        atr14: Double
    ) -> ConfirmationItem? {
        let count = candles.count
        guard count >= 25, bb2.count == count, kc.count == count, linReg.count == count, atr14 > 1e-12 else {
            return nil
        }

        let idx = count - 1
        let prev = idx - 1

        // Verify BB inside KC for >= 6 consecutive bars ending at t-1
        var squeezeBars = 0
        for i in stride(from: prev, through: max(0, prev - 12), by: -1) {
            if bb2[i].upper <= kc[i].upper && bb2[i].lower >= kc[i].lower {
                squeezeBars += 1
            } else {
                break
            }
        }
        guard squeezeBars >= 6 else { return nil }

        // BBW <= 20th percentile on t-1
        let prevBBWPct = VectorIndicators.bollingerBandWidthPercentile(bbwSeries: bbwSeries, at: prev, lookback: 100)
        guard prevBBWPct <= 0.20 else { return nil }

        let barT = candles[idx]
        let rangeT = barT.high - barT.low
        let brrT = VectorIndicators.bodyToRangeRatio(of: barT)
        // Conflict-free with FOMO Climax Veto 2: range in [1.15, 2.20] * ATR14
        guard brrT >= 0.55,
              rangeT >= 1.15 * atr14,
              rangeT <= 2.20 * atr14
        else {
            return nil
        }

        let mom = linReg[idx]
        if barT.close > kc[idx].upper && barT.close > barT.open && mom > 0 {
            let strong = squeezeBars >= 8 && brrT >= 0.68
            return ConfirmationItem(
                family: .quantVolatility,
                direction: .call,
                strength: strong ? .strong : .standard,
                quality: min(1.0, 0.65 + Double(min(squeezeBars, 12)) * 0.025),
                label: "F2 S4 Squeeze Breakout",
                detail: "\(squeezeBars)b squeeze release CALL"
            )
        }
        if barT.close < kc[idx].lower && barT.close < barT.open && mom < 0 {
            let strong = squeezeBars >= 8 && brrT >= 0.68
            return ConfirmationItem(
                family: .quantVolatility,
                direction: .put,
                strength: strong ? .strong : .standard,
                quality: min(1.0, 0.65 + Double(min(squeezeBars, 12)) * 0.025),
                label: "F2 S4 Squeeze Breakout",
                detail: "\(squeezeBars)b squeeze release PUT"
            )
        }
        return nil
    }

    // MARK: - Family F3: Dynamic S/R (S2) + Psychology Modifier (Exact Single-Vote Contract)

    private static func detectDynamicSRZones(
        candles: [ClosedCandle],
        atr14: Double,
        isFastStart: Bool = false
    ) -> [SRZone] {
        let minNeeded = isFastStart ? 10 : 25
        guard candles.count >= minNeeded, atr14 > 1e-12 else { return [] }
        let lastClose = candles[candles.count - 1].close
        let tol = max(0.35 * atr14, 0.00005 * lastClose)
        let lookbackStart = isFastStart ? 0 : max(2, candles.count - 140)
        let scanEnd = candles.count - 1

        var candidateLevels: [(idx: Int, price: Double, isSupport: Bool)] = []
        if scanEnd > lookbackStart + 1 {
            for i in (lookbackStart + 1)..<scanEnd {
                if candles[i].low <= candles[i - 1].low && candles[i].low <= candles[i + 1].low {
                    candidateLevels.append((i, candles[i].low, true))
                }
                if candles[i].high >= candles[i - 1].high && candles[i].high >= candles[i + 1].high {
                    candidateLevels.append((i, candles[i].high, false))
                }
            }
        }

        let minTouches = isFastStart ? 2 : 3
        let minBarSpacing = isFastStart ? 2 : 8

        var zones: [SRZone] = []
        var visited = [Bool](repeating: false, count: candidateLevels.count)

        for i in 0..<candidateLevels.count where !visited[i] {
            let seed = candidateLevels[i]
            var sumP = seed.price
            var countP = 1
            visited[i] = true
            for j in (i + 1)..<candidateLevels.count where !visited[j] {
                if candidateLevels[j].isSupport == seed.isSupport && abs(candidateLevels[j].price - seed.price) <= tol {
                    sumP += candidateLevels[j].price
                    countP += 1
                    visited[j] = true
                }
            }
            let level = sumP / Double(countP)

            var touches = 0
            var lastTouchBar = -100
            var consecutiveBreaks = 0
            var invalidated = false

            for b in lookbackStart..<candles.count {
                let c = candles[b]
                if seed.isSupport {
                    if c.close < level - tol {
                        consecutiveBreaks += 1
                        if consecutiveBreaks >= 2 { invalidated = true; break }
                    } else {
                        consecutiveBreaks = 0
                    }
                    if c.low <= level + tol && c.low >= level - tol && (b - lastTouchBar) >= minBarSpacing {
                        touches += 1
                        lastTouchBar = b
                    }
                } else {
                    if c.close > level + tol {
                        consecutiveBreaks += 1
                        if consecutiveBreaks >= 2 { invalidated = true; break }
                    } else {
                        consecutiveBreaks = 0
                    }
                    if c.high >= level - tol && c.high <= level + tol && (b - lastTouchBar) >= minBarSpacing {
                        touches += 1
                        lastTouchBar = b
                    }
                }
            }

            if !invalidated && touches >= minTouches && touches <= 6 {
                zones.append(SRZone(level: level, isSupport: seed.isSupport, touches: touches))
            }
        }

        // Tier-1 Fast-Start micro S/R fallback: latest unbroken causal swing + round number confluence
        if isFastStart && zones.isEmpty {
            let roundStep = roundNumberStep(for: lastClose)
            if let latestSupport = candidateLevels.reversed().first(where: { $0.isSupport }) {
                let broken = candles[(latestSupport.idx + 1)..<candles.count].contains { $0.close < latestSupport.price - tol }
                if !broken {
                    zones.append(SRZone(level: latestSupport.price, isSupport: true, touches: 1))
                }
            }
            if let latestResist = candidateLevels.reversed().first(where: { !$0.isSupport }) {
                let broken = candles[(latestResist.idx + 1)..<candles.count].contains { $0.close > latestResist.price + tol }
                if !broken {
                    zones.append(SRZone(level: latestResist.price, isSupport: false, touches: 1))
                }
            }
            if roundStep > 0 {
                let nearestRound = round(lastClose / roundStep) * roundStep
                if abs(lastClose - nearestRound) <= tol {
                    zones.append(SRZone(level: nearestRound, isSupport: lastClose >= nearestRound, touches: 2))
                }
            }
        }

        return zones
    }

    private static func computeStructureClearance(
        close: Double,
        atr14: Double,
        zones: [SRZone]
    ) -> (nearest: SRZone?, distStructATR: Double, callClearanceATR: Double, putClearanceATR: Double) {
        let safeATR = max(atr14, 1e-12)
        var nearest: SRZone?
        var minDist = Double.infinity
        var callClearance = Double.infinity
        var putClearance = Double.infinity

        for z in zones {
            let dATR = abs(close - z.level) / safeATR
            if dATR < minDist {
                minDist = dATR
                nearest = z
            }
            if !z.isSupport && z.level > close {
                callClearance = min(callClearance, (z.level - close) / safeATR)
            }
            if z.isSupport && z.level < close {
                putClearance = min(putClearance, (close - z.level) / safeATR)
            }
        }

        // Also check proportional round-number brick-wall clearance
        let roundStep = roundNumberStep(for: close)
        if roundStep > 0 {
            let nextUp = ceil(close / roundStep) * roundStep
            let nextDown = floor(close / roundStep) * roundStep
            if nextUp > close + 1e-12 {
                callClearance = min(callClearance, (nextUp - close) / safeATR)
            }
            if nextDown < close - 1e-12 {
                putClearance = min(putClearance, (close - nextDown) / safeATR)
            }
        }

        return (nearest, minDist, callClearance, putClearance)
    }

    private static func evaluateFamilyF3DynamicSR(
        bar: ClosedCandle,
        atr14: Double,
        nearestZone: SRZone?,
        psych: PsychologyAssessment
    ) -> ConfirmationItem? {
        // Exact single-vote contract: ONLY an active S2 zone can originate d_F3 (zero mid-air psychology votes)
        guard let zone = nearestZone else { return nil }
        let tol = max(0.35 * atr14, 0.00005 * bar.close)

        let dir: TradeDirection?
        if zone.isSupport && bar.low <= zone.level + tol && bar.close >= zone.level - (0.15 * atr14) {
            dir = .call
        } else if !zone.isSupport && bar.high >= zone.level - tol && bar.close <= zone.level + (0.15 * atr14) {
            dir = .put
        } else {
            dir = nil
        }

        guard let dF3 = dir else { return nil }

        let alignedPsych = dF3.sign * psych.f3Score
        let strength: ConfirmationStrength
        if alignedPsych <= -0.60 {
            return nil // Self-cancellation by strongly opposing psychology
        } else if alignedPsych >= 0.60 {
            strength = .strong
        } else {
            strength = .standard
        }

        let quality = max(0.35, min(1.0, 0.55 + 0.06 * Double(zone.touches) + 0.30 * max(0.0, alignedPsych)))
        return ConfirmationItem(
            family: .dynamicSRPsychology,
            direction: dF3,
            strength: strength,
            quality: quality,
            label: "F3 S2 \(zone.isSupport ? "Support" : "Resist") (\(zone.touches)T)",
            detail: String(format: "Psych f3=%.2f", psych.f3Score)
        )
    }

    // MARK: - Family F4: HTF Momentum (S3a Pullback / S3b Expansion + Fast-Start + Live Intra-Candle Phase)

    private static func evaluateFamilyF4HTFMomentum(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        marketKind: MarketKind,
        ema5: [Double],
        ema9: [Double],
        ema14: [Double],
        ema21: [Double],
        rsi7: [Double],
        rsi14: [Double],
        features: FeatureSnapshot,
        htfCandles: [ClosedCandle],
        expirySec: Double,
        serverNow: TimeInterval,
        isFastStart: Bool
    ) -> (item: ConfirmationItem?, hardVeto: String?) {
        let minNeeded = isFastStart ? 10 : 25
        guard features.regime.regime == .trending, candles.count >= minNeeded else {
            return (nil, nil)
        }
        let idx = candles.count - 1
        let prev = idx - 1
        let bar = candles[idx]

        let fastEMA = isFastStart ? ema5 : ema9
        let slowEMA = isFastStart ? ema14 : ema21
        let activeRSI = isFastStart ? rsi7 : rsi14

        let bullishStack = isFastStart ? (ema5[idx] > ema9[idx] && ema9[idx] > ema14[idx]) : (ema9[idx] > ema21[idx])
        let bearishStack = isFastStart ? (ema5[idx] < ema9[idx] && ema9[idx] < ema14[idx]) : (ema9[idx] < ema21[idx])
        guard bullishStack || bearishStack else { return (nil, nil) }

        let dir: TradeDirection = bullishStack ? .call : .put

        // S3a: pullback into EMA ribbon + RSI reset
        var pullbackBars = 0
        let lookback = isFastStart ? 4 : 6
        for i in stride(from: prev, through: max(0, prev - lookback), by: -1) {
            let against = (dir == .call) ? (candles[i].close < candles[i].open) : (candles[i].close > candles[i].open)
            if against { pullbackBars += 1 }
        }
        let touchedRibbon = (dir == .call)
            ? (bar.low <= max(fastEMA[idx], slowEMA[idx]) && bar.close > bar.open)
            : (bar.high >= min(fastEMA[idx], slowEMA[idx]) && bar.close < bar.open)
        let rsiReset = (dir == .call)
            ? ((38.0...65.0).contains(activeRSI[idx]) && activeRSI[idx] >= activeRSI[prev])
            : ((35.0...62.0).contains(activeRSI[idx]) && activeRSI[idx] <= activeRSI[prev])
        let minPullback = isFastStart ? 1 : 2
        let s3a = (minPullback...6).contains(pullbackBars) && touchedRibbon && rsiReset

        // S3b: Expansion alignment: EMA stacked in d, expanding spread, low CHOP
        let spreadNow = abs(fastEMA[idx] - slowEMA[idx])
        let spreadPrev = abs(fastEMA[prev] - slowEMA[prev])
        let chopLimit = isFastStart ? 48.0 : 38.2
        let s3b = (spreadNow > spreadPrev) && (features.regime.chop14 < chopLimit)
            && ((dir == .call && bar.close > bar.open) || (dir == .put && bar.close < bar.open))

        guard s3a || s3b else { return (nil, nil) }

        // Live FX Intra-Candle Phase check against parent HTF bar (when HTF >= 12 bars)
        var strength: ConfirmationStrength = (s3a && s3b) ? .strong : .standard
        if marketKind == .live,
           htfCandles.count >= 12,
           let htfTF = htfCandles.last?.timeframe,
           htfTF.rawValue > timeframe.rawValue
        {
            let htfWidth = Double(htfTF.rawValue)
            let htfOpen = floor(serverNow / htfWidth) * htfWidth
            let elapsedHTF = max(0.0, serverNow - htfOpen)
            let phase = elapsedHTF / htfWidth
            let remainingHTF = max(0.0, htfWidth - elapsedHTF)

            if phase < 0.20 {
                return (nil, "Live FX HTF Intra-Candle Early Phase (< 20%)")
            } else if phase > 0.70 && remainingHTF < expirySec {
                return (nil, "Live FX HTF Late Phase (Remaining < Expiry)")
            } else if phase >= 0.20 && phase <= 0.70 && features.brr >= 0.40 {
                strength = .strong
            }
        }

        let label = s3a ? "F4 S3a EMA Pullback" : "F4 S3b Trend Expansion"
        let quality = min(1.0, 0.60 + max(0.0, (50.0 - features.regime.chop14) / 50.0) * 0.35)
        return (
            ConfirmationItem(
                family: .htfMomentum,
                direction: dir,
                strength: strength,
                quality: quality,
                label: label,
                detail: String(format: "CHOP=%.1f RSI=%.1f", features.regime.chop14, activeRSI[idx])
            ),
            nil
        )
    }

    // MARK: - Family F5: OTC S5 Exhaustion OR Manual 5s/30s S6 Microstructure OR Fast-Start Tick Imbalance

    private static func evaluateFamilyF5MicroOrOTC(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        marketKind: MarketKind,
        atr14: Double,
        quant: QuantMathSnapshot,
        htfCandles: [ClosedCandle],
        recentTicks: [RawTick],
        isFastStart: Bool
    ) -> (item: ConfirmationItem?, hardVeto: String?) {
        // Manual 5s / 30s -> S6 Microstructure
        if timeframe.isUltraShortManualOnly {
            let closes = ContiguousArray(candles.map(\.close))
            let winSec = timeframe == .s5 ? 15.0 : 30.0
            let micro = QuantMathEngine.evaluateTickMicrostructure(
                ticks: recentTicks,
                closes: closes,
                windowSec: winSec
            )
            if micro.isPingPongVetoed {
                return (nil, String(format: "S6 Ping-Pong Veto (ER=%.2f SFR=%.2f)", micro.erTick, micro.sfr))
            }
            guard micro.zTickRate >= 1.5 else { return (nil, nil) }

            let zK = quant.kalman.innovationZ
            let htfBias: Int
            if let lastHTF = htfCandles.last {
                htfBias = lastHTF.close >= lastHTF.open ? 1 : -1
            } else {
                htfBias = quant.kalman.velocity >= 0 ? 1 : -1
            }

            // Test signed directions d in {+1 (CALL), -1 (PUT)}
            for dir in [TradeDirection.call, TradeDirection.put] {
                let d = dir.sign
                let dInt = (dir == .call) ? 1 : -1
                // 6A Micro-Snapback: requires signed reversalDirectionSign == d (+1 CALL, -1 PUT)
                let s6a = (d * zK <= -2.6)
                    && micro.reversalDirectionSign == dInt
                    && micro.reversalTickCount >= 2
                    && micro.spikeReclaimRatio >= 0.20
                // 6B Micro-Impulse: d * TDI >= +0.65 && HTF_bias == d && d * Z_kalman in [1.2, 2.2]
                let s6b = (d * micro.tdi >= 0.65)
                    && (Double(htfBias) == d)
                    && (d * zK >= 1.2 && d * zK <= 2.2)

                if s6a || s6b {
                    let isStrong = micro.zTickRate >= 2.2 && (s6a ? abs(zK) >= 3.0 : abs(micro.tdi) >= 0.78)
                    return (
                        ConfirmationItem(
                            family: .microExhaustion,
                            direction: dir,
                            strength: isStrong ? .strong : .standard,
                            quality: min(1.0, 0.65 + min(0.30, (micro.zTickRate - 1.5) * 0.15)),
                            label: s6a ? "F5 S6A Micro-Snapback" : "F5 S6B Micro-Impulse",
                            detail: String(format: "Zrate=%.1f TDI=%.2f Zk=%.2f", micro.zTickRate, micro.tdi, zK)
                        ),
                        nil
                    )
                }
            }
            return (nil, nil)
        }

        // Fast-Start EMA Tick Imbalance (|I_t| >= 0.35) when live ticks exist
        if isFastStart && recentTicks.count >= 4 {
            let (imbalance, thetaNorm) = QuantMathEngine.computeEMATickImbalance(ticks: recentTicks)
            if abs(imbalance) >= 0.35 {
                let dir: TradeDirection = imbalance > 0 ? .call : .put
                let isStrong = abs(imbalance) >= 0.65
                return (
                    ConfirmationItem(
                        family: .microExhaustion,
                        direction: dir,
                        strength: isStrong ? .strong : .standard,
                        quality: min(1.0, 0.55 + abs(imbalance) * 0.40),
                        label: "F5 Tick Order-Flow",
                        detail: String(format: "EMA Imb %+.2f • Theta %+.2f", imbalance, thetaNorm)
                    ),
                    nil
                )
            }
        }

        // OTC-only S5 Streak Exhaustion into Round Number (4-bar in Tier 1, 5-bar in Tier 2/3)
        guard marketKind == .otc, candles.count >= 10, let barT = candles.last else {
            return (nil, nil)
        }

        let signedStreak = quant.markov.signedStreakLength
        let streakLen = abs(signedStreak)
        let minStreak = isFastStart ? 4 : 5
        guard streakLen >= minStreak else { return (nil, nil) }

        let streakIsBullish = signedStreak > 0
        let fadeDirection: TradeDirection = streakIsBullish ? .put : .call

        // Hard Marubozu Runaway Veto:
        // isRunawayMarubozu(b) = matchesStreakDir && brr >= 0.85 && rejWick <= 0.08 && body >= 1.10 * ATR14
        func isRunawayMarubozu(_ b: ClosedCandle) -> Bool {
            let matchesDir = streakIsBullish ? (b.close > b.open) : (b.close < b.open)
            guard matchesDir else { return false }
            let brr = VectorIndicators.bodyToRangeRatio(of: b)
            let rejWick = streakIsBullish ? VectorIndicators.upperWickRatio(of: b) : VectorIndicators.lowerWickRatio(of: b)
            let body = abs(b.close - b.open)
            return brr >= 0.85 && rejWick <= 0.08 && body >= 1.10 * atr14
        }

        let prior3 = Array(candles.dropLast().suffix(3))
        let priorMarubozuCount = prior3.filter(isRunawayMarubozu).count

        var runawayAcceleration = false
        if streakLen >= 9 && candles.count >= streakLen {
            let streakBars = Array(candles.suffix(streakLen))
            let first3Mean = streakBars.prefix(3).map { abs($0.close - $0.open) }.reduce(0, +) / 3.0
            let last3Mean = streakBars.suffix(3).map { abs($0.close - $0.open) }.reduce(0, +) / 3.0
            if first3Mean > 1e-12 && last3Mean >= 0.90 * first3Mean {
                runawayAcceleration = true
            }
        }

        if isRunawayMarubozu(barT) || priorMarubozuCount >= 2 || runawayAcceleration {
            return (nil, "S5 Marubozu Runaway Veto (Streak \(streakLen))")
        }

        // Round-number proximity (<= 0.35 * ATR14)
        let roundStep = roundNumberStep(for: barT.close)
        let nearestRound = round(barT.close / roundStep) * roundStep
        let distRoundATR = abs(barT.close - nearestRound) / max(atr14, 1e-12)
        guard distRoundATR <= 0.35 else { return (nil, nil) }

        // Body deceleration <= 0.85x prior bar & rejection wick >= 0.30 * range
        let prevBar = candles[candles.count - 2]
        let bodyT = abs(barT.close - barT.open)
        let bodyPrev = max(abs(prevBar.close - prevBar.open), 1e-12)
        let rejWick = (fadeDirection == .call)
            ? VectorIndicators.lowerWickRatio(of: barT)
            : VectorIndicators.upperWickRatio(of: barT)

        guard bodyT <= 0.85 * bodyPrev && rejWick >= 0.30 else {
            return (nil, nil)
        }

        let revProb = quant.markov.streakReversalProbability ?? 0.55
        let isStrong = streakLen >= 6 && rejWick >= 0.42 && revProb >= 0.60
        return (
            ConfirmationItem(
                family: .microExhaustion,
                direction: fadeDirection,
                strength: isStrong ? .strong : .standard,
                quality: min(1.0, 0.58 + rejWick * 0.35 + max(0.0, revProb - 0.50) * 0.40),
                label: "F5 S5 OTC Exhaustion (\(streakLen)b)",
                detail: String(format: "Round %.2f ATR • Wick %.0f%%", distRoundATR, rejWick * 100)
            ),
            nil
        )
    }

    // MARK: - Helpers

    private static func selectPrimaryStrategyID(
        aligned: [ConfirmationItem],
        timeframe: Timeframe,
        marketKind: MarketKind,
        isSqueeze: Bool
    ) -> StrategyID {
        if timeframe.isUltraShortManualOnly { return .s6MicrostructureSpot }
        if isSqueeze && aligned.contains(where: { $0.family == .quantVolatility }) { return .s4SqueezeBreakout }
        if marketKind == .otc && aligned.contains(where: { $0.family == .microExhaustion }) { return .s5OTCRoundExhaustion }
        if aligned.contains(where: { $0.family == .quantVolatility }) { return .s1QuantMeanReversion }
        if aligned.contains(where: { $0.family == .htfMomentum }) { return .s3HTFMomentumPullback }
        return .s2DynamicSRRejection
    }

    /// Price-scale-proportional round-number grid step (prevents false Veto 4 brick-wall locks on BTC/XAU/Indices).
    public static func roundNumberStep(for price: Double) -> Double {
        if price >= 20_000.0 { return 500.0 }
        if price >= 5_000.0 { return 100.0 }
        if price >= 1_000.0 { return 10.0 }
        if price >= 500.0 { return 5.0 }
        if price >= 50.0 { return 0.50 }
        if price >= 10.0 { return 0.05 }
        return 0.0050 // .000 and .500 on major FX (e.g., 1.08000 / 1.08500)
    }

    private static func makeEmptyEvaluation(
        features: FeatureSnapshot,
        psych: PsychologyAssessment,
        desiredExpiry: ExpiryHorizon,
        reason: NoSignalReason
    ) -> ConfluenceEvaluation {
        ConfluenceEvaluation(
            direction: nil,
            primaryStrategyID: nil,
            desiredExpiry: desiredExpiry,
            tier: nil,
            confluencePct: 0,
            effectiveConfirmations: 0,
            strongConfirmations: 0,
            alignedItems: [],
            allItems: [],
            noSignalReason: reason,
            featureSnapshot: features,
            psychology: psych,
            hasConfirmedSweepReclaimWick: false
        )
    }
}
