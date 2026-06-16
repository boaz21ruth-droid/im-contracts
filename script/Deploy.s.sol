// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/P2PEscrow.sol";

contract Deploy is Script {
    function run() external {
        address arbitrator   = vm.envAddress("ARBITRATOR_ADDRESS");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");

        vm.startBroadcast();
        P2PEscrow escrow = new P2PEscrow(
            arbitrator,
            30,          // 0.3% fee
            feeRecipient
        );
        vm.stopBroadcast();

        console.log("P2PEscrow deployed at:", address(escrow));
    }
}
