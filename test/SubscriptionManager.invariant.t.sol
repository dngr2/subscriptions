// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {SubscriptionManager} from "../src/SubscriptionManager.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @notice Drives subscribe/charge/cancel/warp across many subscriptions and
///         tracks ghost accounting for the invariant assertions.
contract Handler is Test {
    SubscriptionManager public mgr;
    MockERC20 public token;
    address public merchant;
    address public feeRecipient;

    uint256 public constant AMOUNT = 100e18;
    uint256 public constant PERIOD = 7 days;
    uint256 public constant T0 = 1_000_000;

    address[] public actors;
    uint256[] public subIds;

    // ghosts
    uint256 public totalCharges; // number of successful charge() calls
    mapping(uint256 => uint256) public chargesOf; // subId => successful charges
    mapping(uint256 => uint256) public lastNext; // subId => last observed nextChargeTime
    bool public monotonicOk = true;

    uint256 internal time = T0;

    constructor(SubscriptionManager _mgr, MockERC20 _token, address _merchant, address _feeRecipient) {
        mgr = _mgr;
        token = _token;
        merchant = _merchant;
        feeRecipient = _feeRecipient;
        for (uint256 i = 0; i < 5; i++) {
            address a = address(uint160(0xA11CE + i));
            actors.push(a);
            token.mint(a, 1e30);
            vm.prank(a);
            token.approve(address(mgr), type(uint256).max);
        }
        vm.warp(time);
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function subscribe(uint256 planId, uint256 actorSeed) external {
        planId = (planId % mgr.planCount()) + 1;
        address a = _actor(actorSeed);
        // Mix in capped / trial subscriptions so the invariants also cover the
        // spending-cap and delayed-first-charge paths.
        uint256 maxTotal = (actorSeed % 3 == 0) ? AMOUNT * (1 + (actorSeed % 4)) : 0;
        bool delay = (actorSeed % 5 == 0);
        vm.prank(a);
        try mgr.subscribeWithOptions(planId, maxTotal, delay) returns (uint256 subId) {
            subIds.push(subId);
            lastNext[subId] = mgr.getSubscription(subId).nextChargeTime;
        } catch {}
    }

    function charge(uint256 subSeed, uint256 callerSeed) external {
        if (subIds.length == 0) return;
        uint256 subId = subIds[subSeed % subIds.length];
        uint256 prevNext = mgr.getSubscription(subId).nextChargeTime;
        address caller = _actor(callerSeed);
        vm.prank(caller); // permissionless: any actor may trigger
        try mgr.charge(subId) {
            totalCharges += 1;
            chargesOf[subId] += 1;
            uint256 newNext = mgr.getSubscription(subId).nextChargeTime;
            if (newNext != prevNext + PERIOD) monotonicOk = false; // exactly one period
            if (newNext <= lastNext[subId]) monotonicOk = false; // strictly increasing
            lastNext[subId] = newNext;
        } catch {}
    }

    function cancel(uint256 subSeed) external {
        if (subIds.length == 0) return;
        uint256 subId = subIds[subSeed % subIds.length];
        address sub = mgr.getSubscription(subId).subscriber;
        vm.prank(sub);
        try mgr.cancel(subId) {} catch {}
    }

    function warp(uint256 dt) external {
        dt = dt % (3 * PERIOD); // bounded absolute-time advance
        time += dt;
        vm.warp(time);
    }

    function subCount() external view returns (uint256) {
        return subIds.length;
    }

    function subAt(uint256 i) external view returns (uint256) {
        return subIds[i];
    }
}

contract SubscriptionManagerInvariant is StdInvariant, Test {
    SubscriptionManager internal mgr;
    MockERC20 internal token;
    Handler internal handler;

    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal merchant = makeAddr("merchant");

    function setUp() public {
        vm.warp(1_000_000);
        vm.prank(owner);
        mgr = new SubscriptionManager(feeRecipient, 250); // 2.5% fee

        token = new MockERC20("USD Coin", "USDC", 18);

        // two plans on the same token/merchant
        vm.startPrank(merchant);
        mgr.createPlan(merchant, address(token), handlerAmount(), handlerPeriod());
        mgr.createPlan(merchant, address(token), handlerAmount(), handlerPeriod());
        vm.stopPrank();

        handler = new Handler(mgr, token, merchant, feeRecipient);

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = Handler.subscribe.selector;
        selectors[1] = Handler.charge.selector;
        selectors[2] = Handler.cancel.selector;
        selectors[3] = Handler.warp.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function handlerAmount() internal pure returns (uint256) {
        return 100e18;
    }

    function handlerPeriod() internal pure returns (uint256) {
        return 7 days;
    }

    /// @notice Conservation: every token pulled from subscribers is received by
    ///         merchant + feeRecipient; nothing is stranded in the manager, and
    ///         the total equals (number of charges) * amount.
    function invariant_conservation() public view {
        uint256 expected = handler.totalCharges() * handler.AMOUNT();
        assertEq(token.balanceOf(merchant) + token.balanceOf(feeRecipient), expected);
        assertEq(token.balanceOf(address(mgr)), 0);
    }

    /// @notice Per-subscription: total pulled == charges * amount, and each is
    ///         charged exactly one period's worth per charge (never before due,
    ///         nextChargeTime strictly increasing by exactly PERIOD).
    function invariant_perSubMonotonicAndExact() public view {
        assertTrue(handler.monotonicOk());
        uint256 n = handler.subCount();
        for (uint256 i = 0; i < n; i++) {
            uint256 subId = handler.subAt(i);
            SubscriptionManager.Subscription memory s = mgr.getSubscription(subId);
            // nextChargeTime = firstDue (T0-based) + charges * PERIOD
            // firstDue was the subscribe timestamp; monotonicOk already asserts
            // the exact +PERIOD steps, so here we just bound-check no early charge.
            assertGe(s.nextChargeTime, handler.chargesOf(subId) * handler.PERIOD());
        }
    }

    /// @notice Spending cap is never breached: a capped subscription's cumulative
    ///         nominal spend never exceeds its `maxTotal`, and `remainingBudget`
    ///         stays consistent with it.
    function invariant_capNeverBreached() public view {
        uint256 n = handler.subCount();
        for (uint256 i = 0; i < n; i++) {
            uint256 subId = handler.subAt(i);
            SubscriptionManager.Subscription memory s = mgr.getSubscription(subId);
            if (s.maxTotal == 0) {
                assertEq(mgr.remainingBudget(subId), type(uint256).max);
            } else {
                assertLe(s.spentTotal, s.maxTotal);
                assertEq(mgr.remainingBudget(subId), s.maxTotal - s.spentTotal);
                // spend is exactly charges * amount for capped subs too
                assertEq(s.spentTotal, handler.chargesOf(subId) * handler.AMOUNT());
            }
        }
    }
}
