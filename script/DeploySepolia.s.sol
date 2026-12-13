// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {DemoSetup} from "./DemoSetup.sol";

/// @notice Deploys the testnet demo and writes the addresses for the web UI.
///
/// With a key in .env (PRIVATE_KEY, SEPOLIA_RPC_URL; Foundry loads .env automatically):
///
///   forge script script/DeploySepolia.s.sol --rpc-url sepolia --broadcast
///
/// Or with an encrypted keystore instead (leave PRIVATE_KEY out of .env):
///
///   forge script script/DeploySepolia.s.sol --rpc-url sepolia --account deployer --broadcast
///
/// Set DEPLOY_OUT to change where the addresses go (default: docs/deployments/sepolia.json).
contract DeploySepolia is Script, DemoSetup {
    function run() external returns (Demo memory d) {
        require(block.chainid == 11155111, "Sepolia only (or an anvil fork of it)");

        // A key from .env if there is one; otherwise whatever signer the CLI was given
        // (--account, --ledger, --unlocked ...).
        uint256 key = vm.envOr("PRIVATE_KEY", uint256(0));
        if (key == 0) {
            // Foundry's placeholder sender: no wallet was configured at all.
            (, address sender,) = vm.readCallers();
            require(
                sender != 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38,
                "No deployer: set PRIVATE_KEY in .env, or pass --account <keystore>"
            );
        }
        if (key != 0) vm.startBroadcast(key);
        else vm.startBroadcast();
        // Inside a broadcast, contracts created with `new` are sent by the broadcaster, so the
        // initial token supply and the LP position go to the deployer.
        (, address deployer,) = vm.readCallers();
        d = _deployDemo(deployer);
        vm.stopBroadcast();

        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "block", block.number);
        vm.serializeAddress(o, "settler", address(d.settler));
        vm.serializeAddress(o, "tUSD", address(d.tUSD));
        vm.serializeAddress(o, "tETH", address(d.tETH));
        vm.serializeAddress(o, "pool", d.pool);
        vm.serializeUint(o, "fee", FEE);
        vm.serializeAddress(o, "quoter", SEPOLIA_QUOTER_V2);
        string memory json = vm.serializeAddress(o, "permit2", 0x000000000022D473030F116dDEE9F6B43aC78BA3);

        string memory out = vm.envOr("DEPLOY_OUT", string("docs/deployments/sepolia.json"));
        vm.createDir("docs/deployments", true); // git does not keep empty folders
        vm.writeJson(json, out);

        console.log("MiniSettler", address(d.settler));
        console.log("tUSD       ", address(d.tUSD));
        console.log("tETH       ", address(d.tETH));
        console.log("pool       ", d.pool);
        console.log("wrote      ", out);
    }
}
