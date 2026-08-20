// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title SubscriptionManager
/// @notice On-chain recurring payments. Merchants create plans; subscribers
///         approve this contract once (card-on-file / pull model) and are
///         charged `amount` every `period` seconds. `charge` is permissionless:
///         anyone (a keeper, the merchant, a bot) may trigger a due charge, and
///         funds only ever move subscriber -> merchant + feeRecipient. A bounded
///         protocol fee (`feeBps <= MAX_FEE_BPS`) is skimmed per charge.
/// @dev    Funds are never custodied by this contract. Each `charge` pulls
///         exactly `amount` via `transferFrom` and advances `nextChargeTime` by
///         exactly one `period` — so a subscriber can never be charged more than
///         `amount` per `period`, regardless of how many periods have elapsed or
///         who calls.
contract SubscriptionManager is ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;

    // --------------------------------------------------------------------- //
    //                              Constants                                //
    // --------------------------------------------------------------------- //

    /// @notice Basis-point denominator (100% = 10_000 bps).
    uint256 public constant BPS_DENOMINATOR = 10_000;

    /// @notice Hard cap on the protocol fee: 500 bps = 5%.
    uint256 public constant MAX_FEE_BPS = 500;

    // --------------------------------------------------------------------- //
    //                              Data types                               //
    // --------------------------------------------------------------------- //

    struct Plan {
        address merchant; // recipient of the net charge
        address token; // ERC20 pulled from subscribers
        uint256 amount; // charged per period
        uint256 period; // seconds between charges
        bool active; // false => no new subscriptions
    }

    struct Subscription {
        uint256 planId;
        address subscriber; // account funds are pulled from
        uint256 nextChargeTime; // earliest timestamp the next charge is due
        uint256 maxTotal; // subscriber spending cap over the sub's life; 0 => uncapped
        uint256 spentTotal; // cumulative nominal amount pulled (only tracked when capped)
        bool active; // false => canceled, no further charges
    }

    // --------------------------------------------------------------------- //
    //                               Storage                                 //
    // --------------------------------------------------------------------- //

    /// @notice Protocol fee in basis points, applied to each charge. `<= MAX_FEE_BPS`.
    uint256 public feeBps;

    /// @notice Recipient of the protocol fee portion of each charge.
    address public feeRecipient;

    /// @dev Monotonically increasing id counters; id 0 is reserved as invalid.
    uint256 public planCount;
    uint256 public subCount;

    mapping(uint256 planId => Plan) private _plans;
    mapping(uint256 subId => Subscription) private _subs;

    // --------------------------------------------------------------------- //
    //                                Events                                 //
    // --------------------------------------------------------------------- //

    event PlanCreated(
        uint256 indexed planId, address indexed merchant, address indexed token, uint256 amount, uint256 period
    );
    event PlanDeactivated(uint256 indexed planId);
    event Subscribed(
        uint256 indexed subId, uint256 indexed planId, address indexed subscriber, uint256 firstChargeTime
    );
    event SubscribedWithCap(uint256 indexed subId, uint256 maxTotal, bool delayFirstCharge);
    event Charged(
        uint256 indexed subId,
        address indexed caller,
        uint256 amount,
        uint256 fee,
        uint256 merchantAmount,
        uint256 nextChargeTime
    );
    event Canceled(uint256 indexed subId, address indexed caller);
    event FeeBpsUpdated(uint256 oldFeeBps, uint256 newFeeBps);
    event FeeRecipientUpdated(address oldRecipient, address newRecipient);

    // --------------------------------------------------------------------- //
    //                                Errors                                 //
    // --------------------------------------------------------------------- //

    error ZeroAddress();
    error ZeroAmount();
    error ZeroPeriod();
    error FeeTooHigh(uint256 feeBps);
    error PlanInactive(uint256 planId);
    error UnknownSubscription(uint256 subId);
    error SubscriptionInactive(uint256 subId);
    error NotDue(uint256 subId, uint256 nextChargeTime);
    error NotAuthorized();
    error CapBelowAmount(uint256 maxTotal, uint256 amount);
    error SpendingCapExceeded(uint256 subId);

    // --------------------------------------------------------------------- //
    //                             Construction                              //
    // --------------------------------------------------------------------- //

    /// @param initialFeeRecipient Non-zero recipient of protocol fees.
    /// @param initialFeeBps       Initial fee in bps, `<= MAX_FEE_BPS`.
    constructor(address initialFeeRecipient, uint256 initialFeeBps) Ownable(msg.sender) {
        if (initialFeeRecipient == address(0)) revert ZeroAddress();
        if (initialFeeBps > MAX_FEE_BPS) revert FeeTooHigh(initialFeeBps);
        feeRecipient = initialFeeRecipient;
        feeBps = initialFeeBps;
    }

    // --------------------------------------------------------------------- //
    //                             Merchant API                              //
    // --------------------------------------------------------------------- //

    /// @notice Create a subscription plan.
    /// @param merchant Recipient of net charges (non-zero).
    /// @param token    ERC20 pulled from subscribers (non-zero).
    /// @param amount   Amount charged each period (non-zero).
    /// @param period   Seconds between charges (non-zero).
    /// @return planId  Id of the new plan.
    function createPlan(address merchant, address token, uint256 amount, uint256 period)
        external
        returns (uint256 planId)
    {
        if (merchant == address(0) || token == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (period == 0) revert ZeroPeriod();

        planId = ++planCount;
        _plans[planId] = Plan({merchant: merchant, token: token, amount: amount, period: period, active: true});

        emit PlanCreated(planId, merchant, token, amount, period);
    }

    /// @notice Deactivate a plan: blocks new subscriptions. Existing
    ///         subscriptions remain and may still be charged until canceled.
    /// @dev    Only the plan's merchant may call.
    function deactivatePlan(uint256 planId) external {
        Plan storage plan = _plans[planId];
        if (plan.merchant != msg.sender) revert NotAuthorized();
        if (!plan.active) revert PlanInactive(planId);
        plan.active = false;
        emit PlanDeactivated(planId);
    }

    // --------------------------------------------------------------------- //
    //                            Subscriber API                             //
    // --------------------------------------------------------------------- //

    /// @notice Subscribe the caller to `planId`.
    /// @dev    First-charge-now: `nextChargeTime` is set to the current
    ///         timestamp, so the subscription is immediately chargeable. The
    ///         caller must have granted this contract sufficient ERC20 allowance
    ///         for charges to succeed (pull model — no funds move on subscribe).
    /// @return subId Id of the new subscription.
    function subscribe(uint256 planId) external returns (uint256 subId) {
        return _subscribe(planId, 0, false);
    }

    /// @notice Subscribe with subscriber-protective options.
    /// @param planId           Plan to subscribe to.
    /// @param maxTotal         Lifetime spending cap for this subscription: the
    ///                         sum of nominal `amount`s pulled can never exceed
    ///                         this, even if the subscriber left an unlimited
    ///                         ERC20 allowance. `0` means uncapped. Must be `0`
    ///                         or `>= plan.amount` (else the sub could never be
    ///                         charged).
    /// @param delayFirstCharge When true, the first charge is deferred by one
    ///                         `period` (free-trial / not-billed-today), instead
    ///                         of the default first-charge-now.
    /// @return subId Id of the new subscription.
    function subscribeWithOptions(uint256 planId, uint256 maxTotal, bool delayFirstCharge)
        external
        returns (uint256 subId)
    {
        return _subscribe(planId, maxTotal, delayFirstCharge);
    }

    function _subscribe(uint256 planId, uint256 maxTotal, bool delayFirstCharge) internal returns (uint256 subId) {
        Plan storage plan = _plans[planId];
        if (!plan.active) revert PlanInactive(planId);
        if (maxTotal != 0 && maxTotal < plan.amount) revert CapBelowAmount(maxTotal, plan.amount);

        uint256 firstChargeTime = delayFirstCharge ? block.timestamp + plan.period : block.timestamp;

        subId = ++subCount;
        _subs[subId] = Subscription({
            planId: planId,
            subscriber: msg.sender,
            nextChargeTime: firstChargeTime,
            maxTotal: maxTotal,
            spentTotal: 0,
            active: true
        });

        emit Subscribed(subId, planId, msg.sender, firstChargeTime);
        if (maxTotal != 0 || delayFirstCharge) emit SubscribedWithCap(subId, maxTotal, delayFirstCharge);
    }

    /// @notice Cancel a subscription; no further charges are possible.
    /// @dev    Callable by the subscriber or the plan's merchant.
    function cancel(uint256 subId) external {
        Subscription storage sub = _subs[subId];
        if (sub.subscriber == address(0)) revert UnknownSubscription(subId);
        if (!sub.active) revert SubscriptionInactive(subId);
        if (msg.sender != sub.subscriber && msg.sender != _plans[sub.planId].merchant) {
            revert NotAuthorized();
        }
        sub.active = false;
        emit Canceled(subId, msg.sender);
    }

    // --------------------------------------------------------------------- //
    //                          Permissionless charge                        //
    // --------------------------------------------------------------------- //

    /// @notice Charge a due subscription. PERMISSIONLESS — callable by anyone.
    /// @dev    Pulls exactly `plan.amount` from the subscriber via
    ///         `transferFrom`, sends the bounded protocol fee to `feeRecipient`
    ///         and the remainder to the merchant, then advances `nextChargeTime`
    ///         by exactly one `period`. Advancing by a single period per call
    ///         (rather than jumping to now) guarantees at most one charge is
    ///         collected per elapsed period — the caller can never drain more
    ///         than is owed. If any transfer reverts (insufficient allowance or
    ///         balance) the whole call reverts and state is left unchanged, so
    ///         the charge can be retried after a top-up.
    ///         Funds only move subscriber -> merchant / feeRecipient; the caller
    ///         (keeper) receives nothing and cannot redirect funds.
    function charge(uint256 subId) external nonReentrant {
        Subscription storage sub = _subs[subId];
        address subscriber = sub.subscriber;
        if (subscriber == address(0)) revert UnknownSubscription(subId);
        if (!sub.active) revert SubscriptionInactive(subId);
        if (block.timestamp < sub.nextChargeTime) revert NotDue(subId, sub.nextChargeTime);

        Plan storage plan = _plans[sub.planId];
        uint256 amount = plan.amount;

        // Effects: enforce the lifetime cap and advance by exactly one period,
        // both before any external call. A revert in the pulls below unwinds
        // these, leaving state unchanged (retry-safe).
        uint256 maxTotal = sub.maxTotal;
        if (maxTotal != 0) {
            uint256 spent = sub.spentTotal + amount;
            if (spent > maxTotal) revert SpendingCapExceeded(subId);
            sub.spentTotal = spent;
        }

        uint256 nextTime = sub.nextChargeTime + plan.period;
        sub.nextChargeTime = nextTime;

        uint256 fee = (amount * feeBps) / BPS_DENOMINATOR;
        uint256 merchantAmount = amount - fee;

        // Interactions: pull straight from the subscriber to each recipient.
        IERC20 token = IERC20(plan.token);
        if (fee > 0) {
            token.safeTransferFrom(subscriber, feeRecipient, fee);
        }
        token.safeTransferFrom(subscriber, plan.merchant, merchantAmount);

        emit Charged(subId, msg.sender, amount, fee, merchantAmount, nextTime);
    }

    /// @notice Charge many subscriptions in one transaction. PERMISSIONLESS.
    /// @dev    Each id is settled through the same guarded `charge` path via an
    ///         external self-call wrapped in try/catch, so any individual failure
    ///         (not due yet, canceled, cap reached, insufficient funds) is
    ///         skipped without reverting the batch or affecting the others. Each
    ///         inner `charge` keeps its own `nonReentrant` protection.
    /// @return charged Number of subscriptions successfully charged.
    function chargeBatch(uint256[] calldata subIds) external returns (uint256 charged) {
        uint256 len = subIds.length;
        for (uint256 i; i < len;) {
            try this.charge(subIds[i]) {
                unchecked {
                    ++charged;
                }
            } catch {}
            unchecked {
                ++i;
            }
        }
    }

    // --------------------------------------------------------------------- //
    //                              Owner API                                //
    // --------------------------------------------------------------------- //

    /// @notice Set the protocol fee in bps. Bounded by `MAX_FEE_BPS`.
    function setFeeBps(uint256 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh(newFeeBps);
        emit FeeBpsUpdated(feeBps, newFeeBps);
        feeBps = newFeeBps;
    }

    /// @notice Set the protocol fee recipient (non-zero).
    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        emit FeeRecipientUpdated(feeRecipient, newRecipient);
        feeRecipient = newRecipient;
    }

    // --------------------------------------------------------------------- //
    //                                Views                                  //
    // --------------------------------------------------------------------- //

    /// @notice Whether `subId` is active, currently due, and within its cap.
    function isChargeable(uint256 subId) external view returns (bool) {
        Subscription storage sub = _subs[subId];
        if (!sub.active || block.timestamp < sub.nextChargeTime) return false;
        uint256 maxTotal = sub.maxTotal;
        if (maxTotal != 0 && sub.spentTotal + _plans[sub.planId].amount > maxTotal) return false;
        return true;
    }

    /// @notice Amount that would be pulled by the next `charge`, or 0 if the
    ///         subscription is not currently chargeable (inactive, not due, or
    ///         the spending cap would be exceeded).
    function dueAmount(uint256 subId) external view returns (uint256) {
        Subscription storage sub = _subs[subId];
        if (!sub.active || block.timestamp < sub.nextChargeTime) return 0;
        uint256 amount = _plans[sub.planId].amount;
        uint256 maxTotal = sub.maxTotal;
        if (maxTotal != 0 && sub.spentTotal + amount > maxTotal) return 0;
        return amount;
    }

    /// @notice Timestamp of the next due charge for `subId`.
    function nextCharge(uint256 subId) external view returns (uint256) {
        return _subs[subId].nextChargeTime;
    }

    /// @notice Remaining spend allowed under the subscription's lifetime cap.
    ///         `type(uint256).max` when the subscription is uncapped.
    function remainingBudget(uint256 subId) external view returns (uint256) {
        Subscription storage sub = _subs[subId];
        uint256 maxTotal = sub.maxTotal;
        if (maxTotal == 0) return type(uint256).max;
        uint256 spent = sub.spentTotal;
        return maxTotal > spent ? maxTotal - spent : 0;
    }

    /// @notice Split of a charge into (protocol fee, merchant amount) for `subId`.
    function previewCharge(uint256 subId) external view returns (uint256 fee, uint256 merchantAmount) {
        uint256 amount = _plans[_subs[subId].planId].amount;
        fee = (amount * feeBps) / BPS_DENOMINATOR;
        merchantAmount = amount - fee;
    }

    /// @notice Read a plan.
    function getPlan(uint256 planId) external view returns (Plan memory) {
        return _plans[planId];
    }

    /// @notice Read a subscription.
    function getSubscription(uint256 subId) external view returns (Subscription memory) {
        return _subs[subId];
    }
}
