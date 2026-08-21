// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {SubscriptionManager} from "../src/SubscriptionManager.sol";

/// @title Deploy
/// @notice Deploys {SubscriptionManager}.
/// @dev The contract's constructor is `(address initialFeeRecipient, uint256 initialFeeBps)`
///      and it sets `Ownable(msg.sender)` — so the broadcasting deployer key becomes the
///      contract owner. Configure the deployment via environment variables:
///
///        FEE_RECIPIENT  - address that receives the protocol fee portion of each charge
///                         (must be non-zero; enforced by the constructor).
///        FEE_BPS        - initial protocol fee in basis points; must be <= 500 (MAX_FEE_BPS).
///        OWNER          - OPTIONAL. If set and different from the deployer, ownership is
///                         transferred to this address after deployment.
///
///      Run with (see DEPLOY.md for the full command and env setup):
///        forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL" --broadcast
contract Deploy is Script {
    function run() external returns (SubscriptionManager manager) {
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        uint256 feeBps = vm.envUint("FEE_BPS");
        address owner = vm.envOr("OWNER", address(0));

        vm.startBroadcast();

        manager = new SubscriptionManager(feeRecipient, feeBps);

        // The deployer is the owner (Ownable(msg.sender)). Optionally hand off ownership.
        if (owner != address(0) && owner != manager.owner()) {
            manager.transferOwnership(owner);
        }

        vm.stopBroadcast();

        console2.log("SubscriptionManager deployed at:", address(manager));
        console2.log("owner:", manager.owner());
        console2.log("feeRecipient:", manager.feeRecipient());
        console2.log("feeBps:", manager.feeBps());
    }
}
