// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice ERC20 that burns a fixed basis-point fee on every transfer, so the
///         recipient receives strictly less than the nominal amount. Used to
///         verify charge accounting stays sound under deflationary tokens.
contract FeeOnTransferERC20 is ERC20 {
    uint256 public immutable transferFeeBps;
    uint256 public constant BPS = 10_000;

    constructor(uint256 transferFeeBps_) ERC20("FeeOnTransfer", "FOT") {
        transferFeeBps = transferFeeBps_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @dev Burns `transferFeeBps` of every non-mint/non-burn transfer.
    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0) || transferFeeBps == 0) {
            super._update(from, to, value);
            return;
        }
        uint256 fee = (value * transferFeeBps) / BPS;
        super._update(from, to, value - fee);
        super._update(from, address(0), fee); // burn the fee
    }
}
