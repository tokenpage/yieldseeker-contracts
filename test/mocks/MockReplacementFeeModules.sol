// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {YieldSeekerBorrowFeeModule} from "../../src/fees/BorrowFeeModule.sol";
import {YieldSeekerFeeTracker} from "../../src/fees/FeeTracker.sol";
import {YieldSeekerYieldFeeModule} from "../../src/fees/YieldFeeModule.sol";

/// @notice The real yield fee module, declared as the replacement of `replaces` (it imports nothing: tests only)
contract ReplacementYieldFeeModule is YieldSeekerYieldFeeModule {
    address private immutable _REPLACES;

    constructor(YieldSeekerFeeTracker feeTracker, uint256 maxFeeRateBps, address replaces) YieldSeekerYieldFeeModule(feeTracker, maxFeeRateBps) {
        _REPLACES = replaces;
    }

    function REPLACES() external view override returns (address) {
        return _REPLACES;
    }
}

/// @notice The real borrow fee module, declared as the replacement of `replaces` (it imports nothing: tests only)
contract ReplacementBorrowFeeModule is YieldSeekerBorrowFeeModule {
    address private immutable _REPLACES;

    constructor(YieldSeekerFeeTracker feeTracker, uint256 maxFeeRateBps, address replaces) YieldSeekerBorrowFeeModule(feeTracker, maxFeeRateBps) {
        _REPLACES = replaces;
    }

    function REPLACES() external view override returns (address) {
        return _REPLACES;
    }
}
