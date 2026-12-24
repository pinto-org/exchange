// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IPump} from "src/interfaces/pumps/IPump.sol";
import {IMultiFlowPumpErrors} from "src/interfaces/pumps/IMultiFlowPumpErrors.sol";
import {IWell, Call} from "src/interfaces/IWell.sol";
import {IInstantaneousPump} from "src/interfaces/pumps/IInstantaneousPump.sol";
import {IMultiFlowPumpWellFunction} from "src/interfaces/IMultiFlowPumpWellFunction.sol";
import {ICumulativePump} from "src/interfaces/pumps/ICumulativePump.sol";
import {ABDKMathQuad} from "src/libraries/ABDKMathQuad.sol";
import {LibBytes16} from "src/libraries/LibBytes16.sol";
import {LibLastReserveBytes} from "src/libraries/LibLastReserveBytes.sol";
import {Math} from "oz/utils/math/Math.sol";
import {SafeCast} from "oz/utils/math/SafeCast.sol";
import {LibMath} from "src/libraries/LibMath.sol";

/**
 * @title MultiFlowPump
 * @author Brendan
 * @notice Stores a geometric EMA and cumulative geometric SMA for each reserve.
 * @dev A Pump designed for use in Beanstalk with 2 tokens.
 *
 * This Pump has 3 main features:
 *  1. Multi-block MEV resistence reserves
 *  2. MEV-resistant Geometric EMA intended for instantaneous reserve queries
 *  3. MEV-resistant Cumulative Geometric intended for SMA reserve queries
 *
 * Note: If an `update` call is made with a reserve of 0, the Geometric mean oracles will be set to 0.
 * Each Well is responsible for ensuring that an `update` call cannot be made with a reserve of 0.
 *
 * Capped reserves are only ever calculated by the Well Function. If any Well Function call that capping needs
 * fails, for any reason, the Pump holds its last capped reserves: the stored last reserves, and the reserves every
 * read function is based on, are either the previous last reserves or a value produced entirely by Well Function
 * calls that succeeded. No placeholder value stands in for a failed call. An update that holds writes nothing, not
 * even its time. See {_capReserves}.
 */
contract MultiFlowPump is IPump, IMultiFlowPumpErrors, IInstantaneousPump, ICumulativePump {
    using LibLastReserveBytes for bytes32;
    using LibBytes16 for bytes32;
    using ABDKMathQuad for bytes16;
    using ABDKMathQuad for uint256;
    using SafeCast for int256;
    using Math for uint256;
    using LibMath for uint256;

    uint256 constant CAP_PRECISION = 1e18;
    uint256 constant CAP_PRECISION2 = 2 ** 128;
    bytes16 constant MAX_CONVERT_TO_128x128 = 0x407dffffffffffffffffffffffffffff;

    struct PumpState {
        uint40 lastTimestamp;
        uint256[] lastReserves;
        bytes16[] emaReserves;
        bytes16[] cumulativeReserves;
        bool capped;
    }

    struct CapReservesParameters {
        bytes16[][] maxRateChanges;
        bytes16 maxLpSupplyIncrease;
        bytes16 maxLpSupplyDecrease;
    }

    struct CapRatesVariables {
        uint256 r;
        uint256 rLast;
        uint256 rLimit;
        uint256[] ratios;
    }

    //////////////////// PUMP ////////////////////

    /**
     * @dev Update the Pump's manipulation resistant reserve balances for a given `well` with `reserves`.
     */
    function update(uint256[] calldata reserves, bytes calldata data) external {
        // Require two token well
        if (reserves.length != 2) {
            revert TooManyTokens();
        }

        (bytes16 alpha, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        uint256 numberOfReserves = reserves.length;
        PumpState memory pumpState;

        // All reserves are stored starting at the msg.sender address slot in storage.
        bytes32 slot = _getSlotForAddress(msg.sender);

        // Read: Last Timestamp & Last Reserves
        (, pumpState.lastTimestamp, pumpState.lastReserves) = slot.readLastReserves();

        // If the last timestamp is 0, then the pump has never been used before.
        if (pumpState.lastTimestamp == 0) {
            _init(slot, uint40(block.timestamp), reserves);
            return;
        }

        if (reserves[0] == 0 && reserves[1] == 0) {
            slot.resetLastReserves(numberOfReserves);
            return;
        }

        bytes16 alphaN;
        bytes16 deltaTimestampBytes;
        uint256 capExponent;
        // Isolate in brackets to prevent stack too deep errors
        {
            uint256 deltaTimestamp = _getDeltaTimestamp(pumpState.lastTimestamp);
            // If no time has passed, don't update the pump reserves.
            if (deltaTimestamp == 0) return;
            alphaN = alpha.powu(deltaTimestamp);
            deltaTimestampBytes = deltaTimestamp.fromUInt();
            // Round up in case capInterval > block time to guarantee capExponent > 0 if time has passed since the last update.
            capExponent = calcCapExponent(deltaTimestamp, capInterval);
        }

        (pumpState.capped, pumpState.lastReserves) =
            _capReserves(msg.sender, pumpState.lastReserves, reserves, capExponent, crp);
        // The capped reserves cannot be calculated. Write nothing, so that the limits of the next update also cover the
        // time since the last recorded one.
        if (!pumpState.capped) return;

        // If the last reserves have been manipulated to 0, reset the pump.
        if (pumpState.lastReserves[0] == 0 && pumpState.lastReserves[1] == 0) {
            slot.resetLastReserves(numberOfReserves);
            return;
        }

        // Read: Cumulative & EMA Reserves
        // Start at the slot after `pumpState.lastReserves`
        uint256 numSlots = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, numSlots)
        }
        pumpState.emaReserves = slot.readBytes16(numberOfReserves);
        assembly {
            slot := add(slot, numSlots)
        }
        pumpState.cumulativeReserves = slot.readBytes16(numberOfReserves);

        bytes16 lastReserve;
        for (uint256 i; i < numberOfReserves; ++i) {
            lastReserve = pumpState.lastReserves[i].fromUIntToLog2();
            pumpState.emaReserves[i] =
                lastReserve.mul((ABDKMathQuad.ONE.sub(alphaN))).add(pumpState.emaReserves[i].mul(alphaN));
            pumpState.cumulativeReserves[i] = pumpState.cumulativeReserves[i].add(lastReserve.mul(deltaTimestampBytes));
        }

        // Write: Cumulative & EMA Reserves
        // Order matters: work backwards to avoid using a new memory var to count up
        slot.storeBytes16(pumpState.cumulativeReserves);
        assembly {
            slot := sub(slot, numSlots)
        }
        slot.storeBytes16(pumpState.emaReserves);
        assembly {
            slot := sub(slot, numSlots)
        }

        // Write: Last Timestamp & Last Reserves
        slot.storeLastReserves(uint40(block.timestamp), pumpState.lastReserves);
    }

    /**
     * @dev On first update for a particular Well, initialize oracle with
     * reserves data.
     *
     * The first reserves are stored as they are, without a call to the Well Function. If the Well Function cannot
     * calculate the LP token supply and the rate of these reserves, the Pump holds them for as long as that stays
     * so (see {_capReserves}). Whoever adds this Pump to a Well that already has reserves should check this first.
     */
    function _init(bytes32 slot, uint40 lastTimestamp, uint256[] memory reserves) internal {
        uint256 numberOfReserves = reserves.length;
        bytes16[] memory byteReserves = new bytes16[](numberOfReserves);

        // Skip {_capReserve} since we have no prior reference

        for (uint256 i; i < numberOfReserves; ++i) {
            uint256 _reserve = reserves[i];
            if (_reserve == 0) return;
            byteReserves[i] = _reserve.fromUIntToLog2();
        }

        // Write: Last Timestamp & Last Reserves
        slot.storeLastReserves(lastTimestamp, reserves);

        // Write: EMA Reserves
        // Start at the slot after `byteReserves`
        uint256 numSlots = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, numSlots)
        }
        slot.storeBytes16(byteReserves); // EMA Reserves
    }

    //////////////////// LAST RESERVES ////////////////////

    /**
     * @dev Reads the last capped reserves from the Pump from storage.
     */
    function readLastCappedReserves(
        address well,
        bytes memory
    ) public view returns (uint256[] memory lastCappedReserves) {
        uint8 numberOfReserves;
        (numberOfReserves,, lastCappedReserves) = _getSlotForAddress(well).readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
    }

    /**
     * @dev Reads the capped reserves from the Pump updated to the current block using the current reserves of `well`.
     */
    function readCappedReserves(
        address well,
        bytes calldata data
    ) external view returns (uint256[] memory cappedReserves) {
        (, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        bytes32 slot = _getSlotForAddress(well);
        uint256[] memory currentReserves = IWell(well).getReserves();
        uint8 numberOfReserves;
        uint40 lastTimestamp;
        (numberOfReserves, lastTimestamp, cappedReserves) = slot.readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 deltaTimestamp = _getDeltaTimestamp(lastTimestamp);
        if (deltaTimestamp == 0) {
            return cappedReserves;
        }

        uint256 capExponent = calcCapExponent(deltaTimestamp, capInterval);
        (, cappedReserves) = _capReserves(well, cappedReserves, currentReserves, capExponent, crp);
    }

    /**
     * @notice Cap `reserves` to have at most a maximum % increase/decrease in rate and a maximum % increase/decrease in total liquidity
     * in relation to `lastReserves` based on the parameters defined in `crp` and the time passed since the last update, which is used
     * to calculate `capExponent`.
     * @param well The address of the Well
     * @param lastReserves The last capped reserves.
     * @param reserves The current reserves being capped.
     * @param capExponent The exponent to raise the all % changes to.
     * @param crp The parameters for capping reserves. See {CapReservesParameters}.
     * @return success Whether the capped reserves were calculated. If not, `cappedReserves` is a copy of `lastReserves`.
     * @return cappedReserves The current reserves capped to the maximum % changes defined by `crp`.
     *
     * @dev If a Well Function call needed to cap the reserves fails, for any reason, the Pump "holds": the read
     * functions use `lastReserves`, and {update} writes nothing. A failure is never replaced by a placeholder value.
     *
     * The Pump also holds if the Well Function cannot calculate the LP token supply and the rate of the capped
     * reserves themselves. Those are the two calculations the next call starts from, so reserves that fail them
     * could never be left again: every later call would hold. Holding one step earlier keeps the Pump able to
     * follow the Well as soon as the Well Function can calculate again.
     *
     * A hold must not record the time of the update. If it did, anyone could keep the Pump where the Well Function
     * cannot solve for the limited rate (with Stable2: outside its lookup table) by updating it in every block: every
     * step would be refused, and the next one would start again from a single interval. As it is, `capExponent` keeps
     * growing until the limit reaches a rate the Well Function can solve for, or the Well's own rate, which needs no
     * solving. A Pump that is a factor `f` away from the Well arrives in at most about log(f) / log(1 + the maximum
     * rate change) intervals, whoever updates it and however often. The limits never allow more than they allow in a
     * Well that nobody touches for the same time.
     *
     * This needs a maximum rate change per interval well above the precision of the Well Function's solver. Stable2
     * misses the requested rate by up to about 1% at the edge of its table, which can undo a smaller step.
     *
     * The check is made on the capped reserves before they are stored. Storage keeps the first 104 bits of each
     * reserve as a quadruple-precision float (see {LibLastReserveBytes}), which is exact for reserves below 2^89.
     * Above that, the stored reserves are rounded down and the check holds for them only approximately.
     *
     * The returned array is always newly allocated or the (possibly modified) `reserves` array. It is never
     * `lastReserves`, and `lastReserves` is never modified.
     */
    function _capReserves(
        address well,
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 capExponent,
        CapReservesParameters memory crp
    ) internal view returns (bool success, uint256[] memory cappedReserves) {
        Call memory wf = IWell(well).wellFunction();
        IMultiFlowPumpWellFunction mfpWf = IMultiFlowPumpWellFunction(wf.target);

        // The order that the LP token supply and the rates are capped are dependent upon the values of the reserves to maximize precision.
        (success, cappedReserves) = _capLpTokenSupply(lastReserves, reserves, capExponent, crp, mfpWf, wf.data, true);

        if (success) {
            // If `_capLpTokenSupply` returns an empty array, then the rates should be capped first.
            if (cappedReserves.length == 0) {
                (success, cappedReserves) = _capRates(lastReserves, reserves, capExponent, crp, mfpWf, wf.data);
                if (success) {
                    (success, cappedReserves) =
                        _capLpTokenSupply(lastReserves, cappedReserves, capExponent, crp, mfpWf, wf.data, false);
                }
            } else {
                (success, cappedReserves) = _capRates(lastReserves, cappedReserves, capExponent, crp, mfpWf, wf.data);
            }
        }

        // Hold if a Well Function call failed, or if the Pump could not continue from the capped reserves.
        success = success && _canCapFrom(cappedReserves, mfpWf, wf.data);
        if (!success) cappedReserves = _copyReserves(lastReserves);
    }

    /**
     * @dev Returns whether the Well Function can perform, on `reserves`, the two calculations that capping starts
     * from when `reserves` are the last capped reserves: the LP token supply and the rate, in the orientation
     * {_capRates} uses.
     */
    function _canCapFrom(
        uint256[] memory reserves,
        IMultiFlowPumpWellFunction mfpWf,
        bytes memory data
    ) internal view returns (bool success) {
        (success,) = tryCalcLpTokenSupply(mfpWf, reserves, data);
        if (!success) return false;
        (uint256 i, uint256 j) = reserves[0] > reserves[1] ? (0, 1) : (1, 0);
        (success,) = tryCalcRate(mfpWf, reserves, i, j, data);
    }

    /**
     * @dev Cap the change in ratio of `reserves` to a maximum % change from `lastReserves`.
     * Returns `success = false` and a copy of `lastReserves` if a Well Function call fails.
     * `reserves` may be modified and returned.
     */
    function _capRates(
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 capExponent,
        CapReservesParameters memory crp,
        IMultiFlowPumpWellFunction mfpWf,
        bytes memory data
    ) internal view returns (bool success, uint256[] memory cappedReserves) {
        cappedReserves = reserves;
        // Part 1: Cap Rates
        // Use the larger reserve as the numerator for the ratio to maximize precision
        (uint256 i, uint256 j) = lastReserves[0] > lastReserves[1] ? (0, 1) : (1, 0);
        CapRatesVariables memory crv;
        (success, crv.rLast) = tryCalcRate(mfpWf, lastReserves, i, j, data);
        if (success) (success, crv.r) = tryCalcRate(mfpWf, cappedReserves, i, j, data);
        // The rate of the last or of the current reserves cannot be calculated: hold.
        if (!success) return (false, _copyReserves(lastReserves));

        // A rate that the Well Function itself returns as the maximum is infinite, which can only be due to
        // unintended behavior. Therefore, to get the reseves back to a normal state, return the current reserves.
        // (A rate that could not be calculated at all holds, above.)
        if (crv.rLast == type(uint256).max) {
            return (true, reserves);
        }

        // If the ratio increased, check that it didn't increase above the max.
        if (crv.r > crv.rLast) {
            bytes16 tempExp = ABDKMathQuad.ONE.add(crp.maxRateChanges[i][j]).powu(capExponent);
            crv.rLimit = tempExp.cmp(MAX_CONVERT_TO_128x128) != -1
                ? crv.rLimit = type(uint256).max
                : crv.rLast.mulDivOrMax(tempExp.to128x128().toUint256(), CAP_PRECISION2);
            if (crv.r > crv.rLimit) {
                success = calcReservesAtRatioSwap(mfpWf, crv.rLimit, cappedReserves, i, j, data);
            }
            // If the ratio decreased, check that it didn't overflow during calculation
        } else if (crv.r < crv.rLast) {
            bytes16 tempExp = ABDKMathQuad.ONE.div(ABDKMathQuad.ONE.add(crp.maxRateChanges[j][i])).powu(capExponent);
            // Check for overflow before converting to 128x128
            if (tempExp.cmp(MAX_CONVERT_TO_128x128) != -1) {
                crv.rLimit = 0; // Set limit to 0 in case of overflow
            } else {
                crv.rLimit = crv.rLast.mulDiv(tempExp.to128x128().toUint256(), CAP_PRECISION2);
            }
            if (crv.r < crv.rLimit) {
                success = calcReservesAtRatioSwap(mfpWf, crv.rLimit, cappedReserves, i, j, data);
            }
        }
        // The Well Function cannot calculate the reserves at the rate limit: hold.
        if (!success) cappedReserves = _copyReserves(lastReserves);
    }

    /**
     * @dev Cap the change in LP Token Supply of `reserves` to a maximum % change from `lastReserves`.
     * Returns `success = false` and a copy of `lastReserves` if a Well Function call fails.
     * Returns `success = true` and an empty array if `returnIfBelowMin` is set and the LP Token Supply has to be
     * capped down: the caller then caps the rates first. An empty array never signals a failure.
     */
    function _capLpTokenSupply(
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 capExponent,
        CapReservesParameters memory crp,
        IMultiFlowPumpWellFunction mfpWf,
        bytes memory data,
        bool returnIfBelowMin
    ) internal view returns (bool success, uint256[] memory cappedReserves) {
        cappedReserves = reserves;
        // Part 2: Cap LP Token Supply Change
        uint256 lastLpTokenSupply;
        uint256 lpTokenSupply;
        (success, lastLpTokenSupply) = tryCalcLpTokenSupply(mfpWf, lastReserves, data);
        if (success) (success, lpTokenSupply) = tryCalcLpTokenSupply(mfpWf, cappedReserves, data);
        // The LP Token Supply of the last or of the current reserves cannot be calculated: hold.
        if (!success) return (false, _copyReserves(lastReserves));

        // If LP Token Supply increased, check that it didn't increase above the max.
        if (lpTokenSupply > lastLpTokenSupply) {
            bytes16 tempExp = ABDKMathQuad.ONE.add(crp.maxLpSupplyIncrease).powu(capExponent);
            uint256 maxLpTokenSupply = tempExp.cmp(MAX_CONVERT_TO_128x128) != -1
                ? type(uint256).max
                : lastLpTokenSupply.mulDiv(tempExp.to128x128().toUint256(), CAP_PRECISION2);

            if (lpTokenSupply > maxLpTokenSupply) {
                // If `_capLpTokenSupply` decreases the reserves, cap the ratio first, to maximize precision.
                if (returnIfBelowMin) return (true, new uint256[](0));
                (success, cappedReserves) =
                    tryCalcLPTokenUnderlying(mfpWf, maxLpTokenSupply, cappedReserves, lpTokenSupply, data);
            }
            // If LP Token Supply decreased, check that it didn't decrease below the min.
        } else if (lpTokenSupply < lastLpTokenSupply) {
            uint256 minLpTokenSupply = lastLpTokenSupply
                * (ABDKMathQuad.ONE.sub(crp.maxLpSupplyDecrease)).powu(capExponent).to128x128().toUint256() / CAP_PRECISION2;
            if (lpTokenSupply < minLpTokenSupply) {
                (success, cappedReserves) =
                    tryCalcLPTokenUnderlying(mfpWf, minLpTokenSupply, cappedReserves, lpTokenSupply, data);
            }
        }
        // The Well Function cannot calculate the reserves at the capped LP Token Supply: hold.
        if (!success) cappedReserves = _copyReserves(lastReserves);
    }

    //////////////////// EMA RESERVES ////////////////////

    function readLastInstantaneousReserves(
        address well,
        bytes memory
    ) external view returns (uint256[] memory emaReserves) {
        bytes32 slot = _getSlotForAddress(well);
        uint8 numberOfReserves = slot.readNumberOfReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, offset)
        }
        bytes16[] memory byteReserves = slot.readBytes16(numberOfReserves);
        emaReserves = new uint256[](numberOfReserves);
        for (uint256 i; i < numberOfReserves; ++i) {
            emaReserves[i] = byteReserves[i].pow_2ToUInt();
        }
    }

    function readInstantaneousReserves(
        address well,
        bytes memory data
    ) external view returns (uint256[] memory emaReserves) {
        (bytes16 alpha, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        bytes32 slot = _getSlotForAddress(well);
        uint256[] memory reserves = IWell(well).getReserves();
        (uint8 numberOfReserves, uint40 lastTimestamp, uint256[] memory lastReserves) = slot.readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, offset)
        }
        bytes16[] memory lastEmaReserves = slot.readBytes16(numberOfReserves);
        emaReserves = new uint256[](numberOfReserves);
        uint256 deltaTimestamp = _getDeltaTimestamp(lastTimestamp);
        // If no time has passed, return last EMA reserves.
        if (deltaTimestamp == 0) {
            for (uint256 i; i < numberOfReserves; ++i) {
                emaReserves[i] = lastEmaReserves[i].pow_2ToUInt();
            }
            return emaReserves;
        }
        uint256 capExponent = calcCapExponent(deltaTimestamp, capInterval);
        (, lastReserves) = _capReserves(well, lastReserves, reserves, capExponent, crp);
        bytes16 alphaN = alpha.powu(deltaTimestamp);
        for (uint256 i; i < numberOfReserves; ++i) {
            emaReserves[i] = lastReserves[i].fromUIntToLog2().mul((ABDKMathQuad.ONE.sub(alphaN))).add(
                lastEmaReserves[i].mul(alphaN)
            ).pow_2ToUInt();
        }
    }

    //////////////////// CUMULATIVE RESERVES ////////////////////

    /**
     * @notice Read the latest cumulative reserves of `well`.
     */
    function readLastCumulativeReserves(
        address well,
        bytes memory
    ) external view returns (bytes16[] memory cumulativeReserves) {
        bytes32 slot = _getSlotForAddress(well);
        uint8 numberOfReserves = slot.readNumberOfReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves) << 1;
        assembly {
            slot := add(slot, offset)
        }
        cumulativeReserves = slot.readBytes16(numberOfReserves);
    }

    function readCumulativeReserves(
        address well,
        bytes memory data
    ) external view returns (bytes memory cumulativeReserves) {
        bytes16[] memory byteCumulativeReserves = _readCumulativeReserves(well, data);
        cumulativeReserves = abi.encode(byteCumulativeReserves);
    }

    function _readCumulativeReserves(
        address well,
        bytes memory data
    ) internal view returns (bytes16[] memory cumulativeReserves) {
        (, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        bytes32 slot = _getSlotForAddress(well);
        uint256[] memory reserves = IWell(well).getReserves();
        (uint8 numberOfReserves, uint40 lastTimestamp, uint256[] memory lastReserves) = slot.readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves) << 1;
        assembly {
            slot := add(slot, offset)
        }
        cumulativeReserves = slot.readBytes16(numberOfReserves);
        uint256 deltaTimestamp = _getDeltaTimestamp(lastTimestamp);
        // If no time has passed, return last cumulative reserves.
        if (deltaTimestamp == 0) {
            return cumulativeReserves;
        }
        bytes16 deltaTimestampBytes = deltaTimestamp.fromUInt();
        uint256 capExponent = calcCapExponent(deltaTimestamp, capInterval);
        (, lastReserves) = _capReserves(well, lastReserves, reserves, capExponent, crp);
        // Currently, there is so support for overflow.
        for (uint256 i; i < cumulativeReserves.length; ++i) {
            cumulativeReserves[i] = cumulativeReserves[i].add(lastReserves[i].fromUIntToLog2().mul(deltaTimestampBytes));
        }
    }

    function readTwaReserves(
        address well,
        bytes calldata startCumulativeReserves,
        uint256 startTimestamp,
        bytes memory data
    ) public view returns (uint256[] memory twaReserves, bytes memory cumulativeReserves) {
        bytes16[] memory byteCumulativeReserves = _readCumulativeReserves(well, data);
        bytes16[] memory byteStartCumulativeReserves = abi.decode(startCumulativeReserves, (bytes16[]));
        twaReserves = new uint256[](byteCumulativeReserves.length);

        // Overflow is desired on `startTimestamp`, so SafeCast is not used.
        bytes16 deltaTimestamp = _getDeltaTimestamp(uint40(startTimestamp)).fromUInt();
        if (deltaTimestamp == bytes16(0)) {
            revert NoTimePassed();
        }
        for (uint256 i; i < byteCumulativeReserves.length; ++i) {
            // Currently, there is no support for overflow.
            twaReserves[i] =
                (byteCumulativeReserves[i].sub(byteStartCumulativeReserves[i])).div(deltaTimestamp).pow_2ToUInt();
        }
        cumulativeReserves = abi.encode(byteCumulativeReserves);
    }

    //////////////////// HELPERS ////////////////////

    /**
     * @dev Calculate the cap exponent for a given `deltaTimestamp` and `capInterval`.
     */
    function calcCapExponent(uint256 deltaTimestamp, uint256 capInterval) private pure returns (uint256 capExponent) {
        capExponent = ((deltaTimestamp - 1) / capInterval + 1);
    }

    /**
     * @dev Calculates the capped reserves given a rate limit and writes them into `reserves`.
     * Both reserves are coordinates of one point: the point on the Well Function's curve through `reserves`
     * (same LP token supply) at which the rate is `rLimit`.
     *
     * A Well Function may be unable to solve for one coordinate while it can solve for the other. Stable2, for
     * example, starts each solve from a lookup table indexed by the target price, and the price it looks up for
     * reserve `j` is the reciprocal of the one it looks up for reserve `i`. When only one solve succeeds, the
     * other coordinate is calculated from it at the same LP token supply, as Stable2 does inside its own solver.
     *
     * Returns false, leaving `reserves` unchanged, if neither coordinate can be calculated. A failure is not
     * assumed to be an overflow, and no placeholder value is ever written: a reserve that was never observed
     * would enter the EMA and cumulative reserves.
     */
    function calcReservesAtRatioSwap(
        IMultiFlowPumpWellFunction mfpWf,
        uint256 rLimit,
        uint256[] memory reserves,
        uint256 i,
        uint256 j,
        bytes memory data
    ) private view returns (bool success) {
        uint256[] memory ratios = new uint256[](2);
        ratios[i] = rLimit;
        (success, ratios[j]) = tryRatioPrecision(mfpWf, j, data);
        if (!success) return false;
        (bool successI, uint256 cappedReserveI) = tryCalcReserveAtRatioSwap(mfpWf, reserves, i, ratios, data);
        (bool successJ, uint256 cappedReserveJ) = tryCalcReserveAtRatioSwap(mfpWf, reserves, j, ratios, data);
        if (!successI && !successJ) return false;
        if (!successJ) {
            (successJ, cappedReserveJ) = tryCalcReserveOnCurve(mfpWf, reserves, j, cappedReserveI, data);
            if (!successJ) return false;
        } else if (!successI) {
            (successI, cappedReserveI) = tryCalcReserveOnCurve(mfpWf, reserves, i, cappedReserveJ, data);
            if (!successI) return false;
        }
        // Use a minimum of 1 for reserve. Geometric means will be set to 0 if a reserve is 0.
        reserves[i] = Math.max(cappedReserveI, 1);
        reserves[j] = Math.max(cappedReserveJ, 1);
        return true;
    }

    /**
     * @dev Calculates reserve `k` of the point on the Well Function's curve through `reserves` (same LP token supply)
     * whose other reserve is `otherReserve`. Returns `success = false` if the Well Function reverts.
     */
    function tryCalcReserveOnCurve(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        uint256 k,
        uint256 otherReserve,
        bytes memory data
    ) internal view returns (bool success, uint256 reserve) {
        uint256 lpTokenSupply;
        try wf.calcLpTokenSupply(reserves, data) returns (uint256 _lpTokenSupply) {
            lpTokenSupply = _lpTokenSupply;
        } catch {
            return (false, 0);
        }
        uint256[] memory point = new uint256[](2);
        point[k] = reserves[k];
        point[k == 0 ? 1 : 0] = otherReserve;
        try wf.calcReserve(point, k, lpTokenSupply, data) returns (uint256 _reserve) {
            success = true;
            reserve = _reserve;
        } catch {}
    }

    /**
     * @dev Returns a copy of `reserves`, so that the returned capped reserves never alias the caller's array.
     */
    function _copyReserves(
        uint256[] memory reserves
    ) private pure returns (uint256[] memory copy) {
        copy = new uint256[](reserves.length);
        for (uint256 k; k < reserves.length; ++k) {
            copy[k] = reserves[k];
        }
    }

    /**
     * @dev Convert an `address` into a `bytes32` by zero padding the right 12 bytes.
     */
    function _getSlotForAddress(
        address addressValue
    ) internal pure returns (bytes32 _slot) {
        _slot = bytes32(bytes20(addressValue)); // Because right padded, no collision on adjacent
    }

    /**
     * @dev Get the slot number that contains the `n`th element of an array.
     * slots are seperated by 32 bytes to allow for future expansion of the Pump (i.e supporting Well with more than 3 tokens).
     */
    function _getSlotsOffset(
        uint256 numberOfReserves
    ) internal pure returns (uint256 _slotsOffset) {
        _slotsOffset = ((numberOfReserves - 1) / 2 + 1) << 5;
    }

    /**
     * @dev Get the delta between the current and provided timestamp as a `uint256`.
     */
    function _getDeltaTimestamp(
        uint40 lastTimestamp
    ) internal view returns (uint256 _deltaTimestamp) {
        return uint256(uint40(block.timestamp) - lastTimestamp);
    }

    /**
     * @dev Returns `success = false` if `calcReserveAtRatioSwap` fails, for any reason.
     * The caller must not use `reserve` when `success` is false.
     */
    function tryCalcReserveAtRatioSwap(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        uint256 i,
        uint256[] memory ratios,
        bytes memory data
    ) internal view returns (bool success, uint256 reserve) {
        try wf.calcReserveAtRatioSwap(reserves, i, ratios, data) returns (uint256 _reserve) {
            success = true;
            reserve = _reserve;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `ratioPrecision` fails, for any reason.
     * The caller must not use `precision` when `success` is false.
     */
    function tryRatioPrecision(
        IMultiFlowPumpWellFunction wf,
        uint256 j,
        bytes memory data
    ) internal view returns (bool success, uint256 precision) {
        try wf.ratioPrecision(j, data) returns (uint256 _precision) {
            success = true;
            precision = _precision;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `calcLpTokenSupply` fails, for any reason.
     * The caller must not use `lpTokenSupply` when `success` is false.
     */
    function tryCalcLpTokenSupply(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        bytes memory data
    ) internal view returns (bool success, uint256 lpTokenSupply) {
        try wf.calcLpTokenSupply(reserves, data) returns (uint256 _lpTokenSupply) {
            success = true;
            lpTokenSupply = _lpTokenSupply;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `calcRate` fails, for any reason.
     * The caller must not use `rate` when `success` is false.
     */
    function tryCalcRate(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        uint256 i,
        uint256 j,
        bytes memory data
    ) internal view returns (bool success, uint256 rate) {
        try wf.calcRate(reserves, i, j, data) returns (uint256 _rate) {
            success = true;
            rate = _rate;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `calcLPTokenUnderlying` fails, for any reason, or if it does not return one
     * amount for each reserve. The caller must not use `underlyingAmounts` when `success` is false.
     */
    function tryCalcLPTokenUnderlying(
        IMultiFlowPumpWellFunction wf,
        uint256 lpTokenAmount,
        uint256[] memory reserves,
        uint256 lpTokenSupply,
        bytes memory data
    ) internal view returns (bool success, uint256[] memory underlyingAmounts) {
        try wf.calcLPTokenUnderlying(lpTokenAmount, reserves, lpTokenSupply, data) returns (
            uint256[] memory _underlyingAmounts
        ) {
            success = _underlyingAmounts.length == reserves.length;
            underlyingAmounts = _underlyingAmounts;
        } catch {}
    }
}
