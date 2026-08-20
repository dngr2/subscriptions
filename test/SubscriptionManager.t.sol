// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {SubscriptionManager} from "../src/SubscriptionManager.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {FeeOnTransferERC20} from "./mocks/FeeOnTransferERC20.sol";

contract SubscriptionManagerTest is Test {
    SubscriptionManager internal mgr;
    MockERC20 internal token;

    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal merchant = makeAddr("merchant");
    address internal subscriber = makeAddr("subscriber");
    address internal keeper = makeAddr("keeper");

    uint256 internal constant T0 = 1_000_000; // absolute base timestamp
    uint256 internal constant AMOUNT = 100e18;
    uint256 internal constant PERIOD = 30 days;
    uint256 internal constant FEE_BPS = 250; // 2.5%

    function setUp() public {
        vm.warp(T0);
        vm.prank(owner);
        mgr = new SubscriptionManager(feeRecipient, FEE_BPS);

        token = new MockERC20("USD Coin", "USDC", 18);
        token.mint(subscriber, 1_000_000e18);

        vm.prank(subscriber);
        token.approve(address(mgr), type(uint256).max);
    }

    // ---------------------------------------------------------------- helpers

    function _plan() internal returns (uint256 planId) {
        vm.prank(merchant);
        planId = mgr.createPlan(merchant, address(token), AMOUNT, PERIOD);
    }

    function _sub() internal returns (uint256 planId, uint256 subId) {
        planId = _plan();
        vm.prank(subscriber);
        subId = mgr.subscribe(planId);
    }

    function _expectedFee(uint256 amount) internal view returns (uint256) {
        return (amount * mgr.feeBps()) / mgr.BPS_DENOMINATOR();
    }

    // -------------------------------------------------------------- plan setup

    function test_createPlan_storesFields() public {
        uint256 planId = _plan();
        SubscriptionManager.Plan memory p = mgr.getPlan(planId);
        assertEq(p.merchant, merchant);
        assertEq(p.token, address(token));
        assertEq(p.amount, AMOUNT);
        assertEq(p.period, PERIOD);
        assertTrue(p.active);
        assertEq(planId, 1);
    }

    function test_createPlan_revertsOnZeroInputs() public {
        vm.expectRevert(SubscriptionManager.ZeroAddress.selector);
        mgr.createPlan(address(0), address(token), AMOUNT, PERIOD);

        vm.expectRevert(SubscriptionManager.ZeroAddress.selector);
        mgr.createPlan(merchant, address(0), AMOUNT, PERIOD);

        vm.expectRevert(SubscriptionManager.ZeroAmount.selector);
        mgr.createPlan(merchant, address(token), 0, PERIOD);

        vm.expectRevert(SubscriptionManager.ZeroPeriod.selector);
        mgr.createPlan(merchant, address(token), AMOUNT, 0);
    }

    function test_subscribe_firstChargeNow() public {
        (, uint256 subId) = _sub();
        SubscriptionManager.Subscription memory s = mgr.getSubscription(subId);
        assertEq(s.subscriber, subscriber);
        assertEq(s.nextChargeTime, T0); // first-charge-now
        assertTrue(s.active);
        assertTrue(mgr.isChargeable(subId));
        assertEq(mgr.dueAmount(subId), AMOUNT);
    }

    function test_subscribe_revertsWhenPlanInactive() public {
        uint256 planId = _plan();
        vm.prank(merchant);
        mgr.deactivatePlan(planId);

        vm.prank(subscriber);
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.PlanInactive.selector, planId));
        mgr.subscribe(planId);
    }

    // ------------------------------------------------------------------ charge

    function test_charge_atDue_splitsFeeAndAdvances() public {
        (, uint256 subId) = _sub();
        uint256 fee = _expectedFee(AMOUNT);
        uint256 merchantAmount = AMOUNT - fee;

        vm.prank(keeper); // permissionless
        mgr.charge(subId);

        assertEq(token.balanceOf(feeRecipient), fee);
        assertEq(token.balanceOf(merchant), merchantAmount);
        assertEq(token.balanceOf(subscriber), 1_000_000e18 - AMOUNT);
        assertEq(fee + merchantAmount, AMOUNT); // exact split, nothing lost

        SubscriptionManager.Subscription memory s = mgr.getSubscription(subId);
        assertEq(s.nextChargeTime, T0 + PERIOD); // advanced by exactly one period
    }

    function test_charge_beforeDue_reverts() public {
        (, uint256 subId) = _sub();
        // consume the first (immediate) charge, then it is not due again
        vm.prank(keeper);
        mgr.charge(subId);

        vm.warp(T0 + PERIOD - 1);
        assertFalse(mgr.isChargeable(subId));
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.NotDue.selector, subId, T0 + PERIOD));
        mgr.charge(subId);
    }

    function test_charge_advancesExactlyOnePeriodPerCall() public {
        (, uint256 subId) = _sub();

        vm.prank(keeper);
        mgr.charge(subId);
        assertEq(mgr.getSubscription(subId).nextChargeTime, T0 + PERIOD);

        vm.warp(T0 + PERIOD);
        vm.prank(keeper);
        mgr.charge(subId);
        assertEq(mgr.getSubscription(subId).nextChargeTime, T0 + 2 * PERIOD);
    }

    // --------------------------------------------------- over-charge protection

    function test_overcharge_cannotChargeTwiceWithinPeriod() public {
        (, uint256 subId) = _sub();
        vm.prank(keeper);
        mgr.charge(subId); // consumes the T0 charge, next due at T0+PERIOD

        // still same block; not due
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.NotDue.selector, subId, T0 + PERIOD));
        mgr.charge(subId);

        // one second before the next boundary: still not due
        vm.warp(T0 + PERIOD - 1);
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.NotDue.selector, subId, T0 + PERIOD));
        mgr.charge(subId);

        assertEq(token.balanceOf(subscriber), 1_000_000e18 - AMOUNT); // charged exactly once
    }

    /// @dev First-charge-now at T0, then warp so that three charges are due
    ///      (boundaries T0, T0+PERIOD, T0+2*PERIOD). Exactly three succeed and a
    ///      fourth reverts; subscriber pays exactly 3 * AMOUNT, never more.
    function test_overcharge_threeDue_threeSucceed_fourthReverts() public {
        (, uint256 subId) = _sub();
        vm.warp(T0 + 2 * PERIOD);

        for (uint256 i = 0; i < 3; i++) {
            vm.prank(keeper);
            mgr.charge(subId);
        }

        // fourth is not yet due
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.NotDue.selector, subId, T0 + 3 * PERIOD));
        mgr.charge(subId);

        assertEq(token.balanceOf(subscriber), 1_000_000e18 - 3 * AMOUNT);
        assertEq(token.balanceOf(merchant), 3 * (AMOUNT - _expectedFee(AMOUNT)));
        assertEq(token.balanceOf(feeRecipient), 3 * _expectedFee(AMOUNT));
        assertEq(mgr.getSubscription(subId).nextChargeTime, T0 + 3 * PERIOD);
    }

    // --------------------------------------------- insufficient funds / retry

    function test_charge_insufficientAllowance_revertsStateUnchanged() public {
        (, uint256 subId) = _sub();
        vm.prank(subscriber);
        token.approve(address(mgr), AMOUNT - 1);

        uint256 nextBefore = mgr.getSubscription(subId).nextChargeTime;
        vm.expectRevert();
        mgr.charge(subId);

        // state untouched -> retry after top-up succeeds
        assertEq(mgr.getSubscription(subId).nextChargeTime, nextBefore);
        assertEq(token.balanceOf(merchant), 0);

        vm.prank(subscriber);
        token.approve(address(mgr), type(uint256).max);
        vm.prank(keeper);
        mgr.charge(subId);
        assertEq(token.balanceOf(merchant), AMOUNT - _expectedFee(AMOUNT));
        assertEq(mgr.getSubscription(subId).nextChargeTime, nextBefore + PERIOD);
    }

    function test_charge_insufficientBalance_revertsStateUnchanged() public {
        (, uint256 subId) = _sub();
        // drain subscriber
        uint256 bal = token.balanceOf(subscriber);
        vm.prank(subscriber);
        token.transfer(address(0xdead), bal);

        uint256 nextBefore = mgr.getSubscription(subId).nextChargeTime;
        vm.expectRevert();
        mgr.charge(subId);
        assertEq(mgr.getSubscription(subId).nextChargeTime, nextBefore);

        // top up and retry
        token.mint(subscriber, AMOUNT);
        vm.prank(keeper);
        mgr.charge(subId);
        assertEq(token.balanceOf(merchant), AMOUNT - _expectedFee(AMOUNT));
    }

    // ------------------------------------------------------------------ cancel

    function test_cancel_bySubscriber_stopsCharges() public {
        (, uint256 subId) = _sub();
        vm.prank(subscriber);
        mgr.cancel(subId);

        assertFalse(mgr.isChargeable(subId));
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.SubscriptionInactive.selector, subId));
        mgr.charge(subId);
    }

    function test_cancel_byMerchant_stopsCharges() public {
        (, uint256 subId) = _sub();
        vm.prank(merchant);
        mgr.cancel(subId);

        vm.warp(T0 + PERIOD);
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.SubscriptionInactive.selector, subId));
        mgr.charge(subId);
    }

    function test_cancel_byStranger_reverts() public {
        (, uint256 subId) = _sub();
        vm.prank(keeper);
        vm.expectRevert(SubscriptionManager.NotAuthorized.selector);
        mgr.cancel(subId);
    }

    function test_cancel_unknownSub_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.UnknownSubscription.selector, 999));
        mgr.cancel(999);
    }

    function test_charge_unknownSub_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.UnknownSubscription.selector, 999));
        mgr.charge(999);
    }

    // ------------------------------------------ deactivated plan: existing subs

    function test_deactivatePlan_blocksNewButExistingStillCharges() public {
        (uint256 planId, uint256 subId) = _sub();
        vm.prank(merchant);
        mgr.deactivatePlan(planId);

        // existing subscription can still be charged
        vm.prank(keeper);
        mgr.charge(subId);
        assertEq(token.balanceOf(merchant), AMOUNT - _expectedFee(AMOUNT));

        // ...and the subscriber can cancel out
        vm.prank(subscriber);
        mgr.cancel(subId);
        assertFalse(mgr.getSubscription(subId).active);
    }

    function test_deactivatePlan_onlyMerchant() public {
        uint256 planId = _plan();
        vm.prank(keeper);
        vm.expectRevert(SubscriptionManager.NotAuthorized.selector);
        mgr.deactivatePlan(planId);
    }

    // ------------------------------------------------------- fee-on-transfer

    function test_feeOnTransfer_recipientsGetActualTransfer_accountingSound() public {
        FeeOnTransferERC20 fot = new FeeOnTransferERC20(100); // 1% transfer burn
        fot.mint(subscriber, 1_000_000e18);
        vm.prank(subscriber);
        fot.approve(address(mgr), type(uint256).max);

        vm.prank(merchant);
        uint256 planId = mgr.createPlan(merchant, address(fot), AMOUNT, PERIOD);
        vm.prank(subscriber);
        uint256 subId = mgr.subscribe(planId);

        uint256 fee = _expectedFee(AMOUNT);
        uint256 merchantAmount = AMOUNT - fee;
        uint256 tax = 100; // bps
        uint256 expFeeRecv = fee - (fee * tax) / 10_000;
        uint256 expMerchantRecv = merchantAmount - (merchantAmount * tax) / 10_000;

        uint256 subBefore = fot.balanceOf(subscriber);
        vm.prank(keeper);
        mgr.charge(subId);

        // recipients get exactly what actually transferred (net of token burn)
        assertEq(fot.balanceOf(feeRecipient), expFeeRecv);
        assertEq(fot.balanceOf(merchant), expMerchantRecv);
        // subscriber debited the full nominal amount (fee + merchant legs)
        assertEq(subBefore - fot.balanceOf(subscriber), AMOUNT);
        // nothing stranded in the manager
        assertEq(fot.balanceOf(address(mgr)), 0);
    }

    // ------------------------------------------------------------ permissionless

    function test_charge_permissionless_fundsOnlyFlowSubToMerchant() public {
        (, uint256 subId) = _sub();
        address randomBot = makeAddr("randomBot");

        uint256 botBefore = token.balanceOf(randomBot);
        vm.prank(randomBot);
        mgr.charge(subId);

        // random caller receives nothing; funds only moved sub -> merchant/fee
        assertEq(token.balanceOf(randomBot), botBefore);
        assertEq(token.balanceOf(merchant), AMOUNT - _expectedFee(AMOUNT));
        assertEq(token.balanceOf(feeRecipient), _expectedFee(AMOUNT));
    }

    // -------------------------------------------------------------- owner / fee

    function test_setFeeBps_boundedByMax() public {
        uint256 maxBps = mgr.MAX_FEE_BPS();
        vm.prank(owner);
        mgr.setFeeBps(maxBps);
        assertEq(mgr.feeBps(), 500);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.FeeTooHigh.selector, 501));
        mgr.setFeeBps(501);
    }

    function test_setFeeBps_onlyOwner() public {
        vm.prank(keeper);
        vm.expectRevert();
        mgr.setFeeBps(100);
    }

    function test_setFeeRecipient() public {
        address newRecipient = makeAddr("newRecipient");
        vm.prank(owner);
        mgr.setFeeRecipient(newRecipient);
        assertEq(mgr.feeRecipient(), newRecipient);

        vm.prank(owner);
        vm.expectRevert(SubscriptionManager.ZeroAddress.selector);
        mgr.setFeeRecipient(address(0));
    }

    function test_constructor_rejectsBadArgs() public {
        vm.expectRevert(SubscriptionManager.ZeroAddress.selector);
        new SubscriptionManager(address(0), 0);
        vm.expectRevert(abi.encodeWithSelector(SubscriptionManager.FeeTooHigh.selector, 501));
        new SubscriptionManager(feeRecipient, 501);
    }

    function test_zeroFee_wholeAmountToMerchant() public {
        vm.prank(owner);
        mgr.setFeeBps(0);
        (, uint256 subId) = _sub();
        vm.prank(keeper);
        mgr.charge(subId);
        assertEq(token.balanceOf(merchant), AMOUNT);
        assertEq(token.balanceOf(feeRecipient), 0);
    }

    function test_maxFee_neverExceedsAmount() public {
        vm.prank(owner);
        mgr.setFeeBps(500);
        (, uint256 subId) = _sub();
        (uint256 fee, uint256 merchantAmount) = mgr.previewCharge(subId);
        assertEq(fee, (AMOUNT * 500) / 10_000);
        assertEq(fee + merchantAmount, AMOUNT);

        vm.prank(keeper);
        mgr.charge(subId);
        // core safety: subscriber never debited more than AMOUNT in one period
        assertEq(token.balanceOf(subscriber), 1_000_000e18 - AMOUNT);
    }
}
