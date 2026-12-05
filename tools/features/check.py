"""Feature checklist: every Pronoia feature is tied to one Forge test that must pass.

    python3 tools/features/check.py          # runs `forge test --json` itself
Exits nonzero if any listed test is missing or failing.
"""
import json, os, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
out = subprocess.run(["forge", "test", "--json"], cwd=ROOT, capture_output=True, text=True).stdout
r = json.loads(out[out.index("{"):])
# a test is named either bare ("test_x") or by suite ("AlertsTest.test_x") when names repeat
passed = set()
for suite, v in r.items():
    contract = suite.split(":")[-1]
    for n, t in v["test_results"].items():
        if t["status"] == "Success":
            passed.add(n.split("(")[0])
            passed.add(contract + "." + n.split("(")[0])
F = [
 # Reflex
 ("Reflex", "STOP fires once + latency measured", "test_stopFiresOnceAndMeasuresLatency"),
 ("Reflex", "TAKE profit", "test_takeProfit"),
 ("Reflex", "TRAIL tightened in TOXIC (real replay)", "test_replayToxicTightensTrail"),
 ("Reflex", "HF_GUARD deleverage", "test_hfGuardDeleverages"),
 ("Reflex", "HF soft line only in TOXIC", "test_hfSoftLineOnlyInToxic"),
 ("Reflex", "BUY_DIP", "test_buyDipBuysEth"),
 ("Reflex", "BUY_DIP waits while TOXIC", "test_buyDipWaitsWhileToxic"),
 ("Reflex", "RANGE exit", "test_rangeExitsOnTheUpside"),
 ("Reflex", "OCO bracket", "test_bracketStopLegFiresAndClosesTake"),
 ("Reflex", "bracket cancel refunds once", "test_bracketCancelRefundsOnce"),
 ("Reflex", "take-profit ladder", "test_ladderFiresLegByLeg"),
 ("Reflex", "expiry blocks execution + refunds", "test_expiryRefundsAndBlocksExecution"),
 ("Reflex", "anyone can expire", "test_anyoneCanExpire"),
 ("Reflex", "amend trigger", "test_amendMovesTheLevel"),
 ("Reflex", "K-swap confirmation (anti-wick)", "test_confirmNeedsConsecutiveSwaps"),
 ("Reflex", "cross-chain trigger", "test_crossChainTriggerFiresFromRemotePool"),
 ("Reflex", "cross-chain freshness (maxAge) + re-arm", "test_crossChainTooOldRearms"),
 ("Reflex", "per-owner cap + triggersOf + cancelAll", "test_ownerLimitAndCancelAll"),
 ("Reflex", "guardian pauses opening only", "test_guardianPausesOpeningOnly"),
 ("Reflex", "proceeds fee (<=1%) + withdraw", "test_feeIsTakenAndWithdrawn"),
 ("Reflex", "rescue never touches escrow", "test_rescueNeverTouchesEscrow"),
 ("Reflex", "prepaid gas fee (self-funding)", "test_prepaidGasFeeIsCharged"),
 ("Reflex", "missing gas credit never blocks a fire", "test_missingGasCreditNeverBlocksAFire"),
 ("Reflex", "transient skip re-arms", "test_notCrossedIsSkippedAndRearmed"),
 ("Reflex", "MAX_FIRES deferral", "test_maxFiresDefersRest"),
 ("Reflex", "forged callbacks rejected", "test_executorRejectsForgedCallbacks"),
 ("Reflex", "lender collateral withdraw", "test_lenderCollateralRoundTrip"),
 ("Reflex", "worst-case react() < 900k", "test_reactWorstCaseGas"),
 # Nous
 ("Nous", "MLP == integer sim (golden vectors)", "test_GoldenVectors"),
 ("Nous", "feature trace == sim", "test_GoldenTrace"),
 ("Nous", "weights hash pinned", "test_WeightsHash"),
 ("Nous", "Nous step gas", "test_nousStepGas"),
 ("Nous", "confidence margin (owner-only)", "test_marginIsOwnerOnly"),
 ("Nous", "per-market regime stats", "test_statsCountEverySwap"),
 ("Nous", "regime push to destination oracle", "test_replayPushesEveryChange"),
 ("Nous", "out-of-order push ignored", "test_oldPushIsIgnored"),
 ("Nous", "only the RC can push", "test_onlyTheReactiveContractCanPush"),
 ("Nous", "time-in-regime + freshness", "test_timeInRegimeAndFreshness"),
 ("Nous", "listener fan-out, failure isolated", "test_brokenListenerCannotBlockUpdates"),
 ("Nous", "listener cap/removal", "test_listenerCapAndRemoval"),
 ("Nous", "regime-based fee policy", "test_feeFollowsRegime"),
 ("Nous", "stale regime fee fallback", "test_staleRegimeFallsBack"),
 ("Nous", "pool charges policy fee", "test_poolChargesThePolicyFee"),
 # Orders
 ("Orders", "DCA on cron", "test_dcaRunsOnCronAndRespectsEvery"),
 ("Orders", "DCA deferred in TOXIC", "test_dcaDeferredWhileToxic"),
 ("Orders", "price-capped DCA", "test_cappedDcaWaitsForPrice"),
 ("Orders", "paycheck SPLIT", "test_splitPaysByBpsAndRejectsDuplicateRef"),
 ("Orders", "owner top-up is not a paycheck", "test_ownerDepositIsNotAPaycheck"),
 ("Orders", "RECURRING payment + maxRuns", "test_recurringPaysAndCompletes"),
 ("Orders", "REBALANCE on drift", "test_rebalanceOnDrift"),
 ("Orders", "REBALANCE min interval", "test_rebalanceHonoursMinInterval"),
 ("Orders", "PRICE_EXIT", "test_priceExitSellsBelowFloor"),
 ("Orders", "ALLOWANCE pull per period", "test_allowancePullsPerPeriod"),
 ("Orders", "DEADMAN arm/cancel/succession", "test_deadmanArmsCancelsThenSucceeds"),
 ("Orders", "linked succession across vaults/chains", "test_linkedSuccessionFollowsTheSource"),
 ("Orders", "linked succession refused if owner active", "test_linkedSuccessionRefusedWhileOwnerActiveThere"),
 ("Orders", "BREAKER freeze, guardian unfreeze", "test_breakerFreezesAndOnlyGuardianUnfreezes"),
 ("Orders", "stolen-key review window", "test_thiefDeadmanWaitsReviewWindowAndGuardianFreezes"),
 ("Orders", "recurring trips breaker", "test_recurringTripsTheBreaker"),
 ("Orders", "withdrawal allowlist", "test_allowlistBlocksUnknownDestinations"),
 ("Orders", "allowlist loosening delayed", "test_loosenWaitsForTheBreakerWindow"),
 ("Orders", "deposit + holdings mirror", "test_depositAndPokeUpdateHoldings"),
 ("Orders", "native ETH breaker", "test_ethOutflowsTripAnEthBreaker"),
 ("Orders", "ETH to heirs", "test_ethGoesToHeirs"),
 ("Orders", "sweep stray tokens", "test_sweepOnlyStrayTokens"),
 ("Orders", "amend order", "test_amendChangesScheduleEverywhere"),
 ("Orders", "pause/resume order", "test_pausedOrderIsNotProposed"),
 ("Orders", "recovery address", "test_recoveryTakesOverAfterSilence"),
 ("Orders", "recovery blocked while frozen", "test_recoveryBlockedWhileFrozen"),
 ("Orders", "skip back-off then retry", "test_dcaSkipBacksOffInsteadOfRetryingEveryTick"),
 ("Orders", "cron cadence switch / off", "test_setCronSwitchesAndStops"),
 ("Orders", "callback gas fits limits", "test_callbackGasFitsLimits"),
 # Core
 ("Core", "FundingLow warning", "test_fundingLowSignalsOncePerDip"),
 ("Core", "RC pause/resume", "test_pauseResume"),
 ("Core", "all event topics distinct", "test_allTopicsDistinct"),
 # ---------------------------------------------------------------- added Dec 5 (50 features)
 # Core
 ("Core", "two-step ownership of reactive contracts", "PlatformTest.test_twoStepOwnershipOfReactive"),
 ("Core", "callback budget per time window", "PlatformTest.test_callbackBudgetDropsInsteadOfReverting"),
 ("Core", "react/callback counters + status()", "PlatformTest.test_reactiveCountersAndStatus"),
 ("Core", "registry: versions + lookup by name/address", "PlatformTest.test_registryVersionsAndLookup"),
 ("Core", "registry: deprecate + paginated listing", "PlatformTest.test_registryDeprecateAndListing"),
 ("Core", "registry: writers + two-step admin", "PlatformTest.test_registryWritersAndAdmin"),
 ("Core", "lens: batch reads for the dashboard", "PlatformTest.test_lensBatchReads"),
 ("Core", "pool TWAP (time-weighted tick)", "PlatformTest.test_twapTracksTimeWeightedTick"),
 ("Core", "bounded observation ring", "PlatformTest.test_twapObservationOncePerBlock"),
 # Reflex
 ("Reflex", "TWAP guard vs manipulated spot (re-arms)", "PlatformTest.test_twapGuardSkipsManipulatedSpotAndRearms"),
 ("Reflex", "operators manage, never take funds", "PlatformTest.test_operatorManagesButCannotTakeFunds"),
 ("Reflex", "transfer trigger (bracket moves whole)", "PlatformTest.test_transferTriggerMovesBracketAndProceeds"),
 ("Reflex", "labels + batch trigger read", "PlatformTest.test_labelsAndBatchRead"),
 ("Reflex", "executor lifetime stats", "PlatformTest.test_executorStatsCountEveryOutcome"),
 ("Reflex", "two-step admin + TWAP window", "PlatformTest.test_twoStepAdminAndTwapWindow"),
 ("Reflex", "latency histogram, lookup, recent", "PlatformTest.test_latencyHistogramAndPercentiles"),
 ("Reflex", "on-chain p50/p95", "PlatformTest.test_latencyPercentileBuckets"),
 ("Reflex", "lender top-up + borrow more", "PlatformTest.test_lenderAddCollateralAndBorrowMore"),
 # Nous
 ("Nous", "regime at a past time", "PlatformTest.test_oracleRegimeAtReadsHistory"),
 ("Nous", "confidence + stale-safe read", "PlatformTest.test_oracleConfidenceAndSafeRead"),
 ("Nous", "per-pool fee override", "PlatformTest.test_feePolicyPerPoolOverride"),
 ("Nous", "on-chain model card (hash, metrics)", "PlatformTest.test_modelCardPinsWeightsAndMetrics"),
 ("Nous", "model as a public view (batch, margin)", "PlatformTest.test_modelCardRunsTheSameNetwork"),
 # Orders
 ("Orders", "panic pause of every order", "OrdersToolsTest.test_pauseAllPausesEverythingButTheBreaker"),
 ("Orders", "batch withdraw", "OrdersToolsTest.test_withdrawManyFollowsWithdrawRules"),
 ("Orders", "succession timeline view", "OrdersToolsTest.test_successionStatusTimeline"),
 ("Orders", "active order list + labels", "OrdersToolsTest.test_activeOrdersAndLabels"),
 ("Orders", "vaults per owner + pagination", "OrdersToolsTest.test_hubIndexesVaultsPerOwner"),
 # Sentinel (approval kill-switch)
 ("Sentinel", "threat feed curators flag/clear", "SentinelTest.test_feedCuratorsFlagAndClear"),
 ("Sentinel", "guarded allowance caps spending", "SentinelTest.test_grantCapsSpending"),
 ("Sentinel", "per-period cap resets", "SentinelTest.test_periodCapResets"),
 ("Sentinel", "grant expiry", "SentinelTest.test_grantExpires"),
 ("Sentinel", "owner revoke / revokeAll", "SentinelTest.test_ownerRevokeAndRevokeAll"),
 ("Sentinel", "flag on one chain blocks every chain", "SentinelTest.test_flagOnOneChainBlocksEveryChain"),
 ("Sentinel", "severity threshold", "SentinelTest.test_lowSeverityIsIgnored"),
 ("Sentinel", "clear unblocks everywhere", "SentinelTest.test_clearUnblocksEverywhere"),
 ("Sentinel", "forged block rejected", "SentinelTest.test_onlyReactiveCanBlock"),
 ("Sentinel", "bounded feeds/guards", "SentinelTest.test_registrationBounds"),
 # Alerts
 ("Alerts", "price-above alert", "AlertsTest.test_priceAboveFires"),
 ("Alerts", "price-below alert", "AlertsTest.test_priceBelowFires"),
 ("Alerts", "regime alert from the oracle", "AlertsTest.test_regimeAlertFiresOnOracleUpdate"),
 ("Alerts", "percentage-move alert", "AlertsTest.test_moveBpsAlertFires"),
 ("Alerts", "repeating alert + cooldown", "AlertsTest.test_repeatingAlertRespectsCooldown"),
 ("Alerts", "alert expiry", "AlertsTest.test_expiredAlertIsSkippedAndRetired"),
 ("Alerts", "hook call, failure isolated", "AlertsTest.test_hookIsCalledAndFailureIsIsolated"),
 ("Alerts", "per-owner cap + pagination", "AlertsTest.test_ownerCapAndPagination"),
 ("Alerts", "forged fire rejected", "AlertsTest.test_onlyReactiveCanFire"),
 ("Alerts", "MAX_FIRES deferral", "AlertsTest.test_maxFiresDefersRest"),
 ("Alerts", "armed cap per book", "AlertsTest.test_rejectsBeyondMaxArmed"),
 ("Alerts", "worst-case react() < 900k", "AlertsTest.test_reactWorstCaseGas"),
 # Hardening from the Dec 5 security review
 ("Hardening", "lost Reflex callback re-arms after timeout", "test_lostCallbackRearmsAfterTimeout"),
 ("Hardening", "lost alert fire re-arms after timeout", "test_lostFireRearmsAfterTimeout"),
 ("Hardening", "HF guard closes when loan repaid", "test_hfGuardClosesWhenLoanRepaid"),
 ("Hardening", "HF guard closes when guardian changes", "test_hfGuardClosesWhenGuardianChanges"),
 ("Hardening", "HF guard follows a riskier loan", "test_hfGuardFollowsRiskierLoan"),
 ("Hardening", "per-owner cap per Reflex market", "test_ownerCapPerMarket"),
 ("Hardening", "per-owner cap per alert book", "test_ownerCapPerBook"),
 ("Hardening", "price-watch cap per vault", "test_vaultWatchCap"),
 ("Hardening", "new flag re-blocks after admin unblock", "test_newFeedFlagReblocksAfterAdminUnblock"),
 ("Hardening", "removed curator cannot clear", "test_removedCuratorCannotClear"),
 ("Hardening", "Sentinel RC counts reacts / funding", "test_sentinelCountsReacts"),
 ("Hardening", "breaker not flushed by dust withdrawals", "test_breakerNotFlushedByDustWithdrawals"),
 ("Hardening", "breaker window slides out", "test_breakerWindowSlidesOut"),
 ("Hardening", "ping disarms every dead-man switch", "test_pingDisarmsEveryDeadman"),
 ("Hardening", "tick price at extreme ticks", "test_priceAtExtremeTicks"),
]
ok = 0
rows = []
for area, feat, test in F:
    good = test in passed
    ok += good
    rows.append({"area": area, "feature": feat, "test": test, "pass": good})
    print(f"{'OK ' if good else 'MISSING'} {area:9} {feat:45} {test}")
print(f"\n{ok}/{len(F)} features backed by a passing test")

# The dashboard's Tests page reads this file.
suites = {s.split(":")[-1]: {"file": s.split(":")[0], "tests": len(v["test_results"]),
          "passed": sum(t["status"] == "Success" for t in v["test_results"].values())} for s, v in r.items()}
json.dump({"features": rows, "suites": suites}, open(os.path.join(ROOT, "web", "features.json"), "w"), indent=1)
sys.exit(0 if ok == len(F) else 1)
