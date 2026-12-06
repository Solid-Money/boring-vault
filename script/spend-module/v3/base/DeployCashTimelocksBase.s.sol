// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/**
 * @title DeployCashTimelocksBase
 * @notice The two timelocks that govern the v3 cash core: 48 hours for code, ownership and roles,
 *         8 hours for parameters. Run before `DeploySpendModuleV3Base`.
 *
 * @dev Each is an OpenZeppelin `TimelockController`, self-administered once deployed. The proposer
 *      and executor is that tier's own Safe (separate signer sets, so neither tier can act for the
 *      other). A COUNCIL Safe is a canceller on both, so a malicious queued change can be killed
 *      during its delay without waiting for the proposer's signers.
 *
 *      **The council must not be the guardian.** A canceller can veto every timelocked change,
 *      including the one that would remove it, and the guardian can pause instantly. A guardian that
 *      could also cancel could therefore pause the module and block its own removal indefinitely.
 *      Kept apart, a compromised guardian costs at most the 48h it takes to replace it, and a
 *      compromised council can freeze governance but cannot stop cards. `DeploySpendModuleV3Base`
 *      refuses a guardian that holds the canceller role. Give the council the highest threshold of
 *      the four Safes: it is the one that can veto.
 *
 *      The deployer is the temporary admin only long enough to add the council as canceller, then
 *      renounces in the same broadcast; the script asserts it holds no role at the end.
 *
 *        forge script script/spend-module/v3/base/DeployCashTimelocksBase.s.sol --rpc-url base --slow -vvv
 *
 *      Env: UPGRADE_SAFE, PARAMS_SAFE, COUNCIL_SAFE. Optional: UPGRADE_DELAY (default 48h),
 *      PARAMS_DELAY (default 8h).
 */
contract DeployCashTimelocksBase is Script {
    function run() external {
        require(block.chainid == 8453, "Base (8453) only");

        address upgradeSafe = vm.envAddress("UPGRADE_SAFE");
        address paramsSafe = vm.envAddress("PARAMS_SAFE");
        address councilSafe = vm.envAddress("COUNCIL_SAFE");
        uint256 upgradeDelay = vm.envOr("UPGRADE_DELAY", uint256(48 hours));
        uint256 paramsDelay = vm.envOr("PARAMS_DELAY", uint256(8 hours));

        require(upgradeSafe != paramsSafe, "upgrade and params tiers need separate Safes");
        require(councilSafe != upgradeSafe && councilSafe != paramsSafe, "the council must be its own Safe");
        require(
            upgradeSafe.code.length != 0 && paramsSafe.code.length != 0 && councilSafe.code.length != 0,
            "all three Safes must be deployed"
        );
        require(upgradeDelay >= 48 hours, "upgrade delay below 48h");
        require(paramsDelay >= 8 hours && paramsDelay < upgradeDelay, "params delay must be 8h..upgrade delay");

        vm.startBroadcast();
        TimelockController upgrade = _deploy(upgradeDelay, upgradeSafe, councilSafe);
        TimelockController params = _deploy(paramsDelay, paramsSafe, councilSafe);
        vm.stopBroadcast();

        _verify(upgrade, upgradeDelay, upgradeSafe, councilSafe);
        _verify(params, paramsDelay, paramsSafe, councilSafe);

        console.log("OWNER_TIMELOCK  (48h):", address(upgrade));
        console.log("PARAMS_TIMELOCK (8h): ", address(params));
        console.log("The module's GUARDIAN must be none of these Safes and not", councilSafe);
    }

    function _deploy(uint256 delay, address safe, address councilSafe) private returns (TimelockController t) {
        address[] memory members = new address[](1);
        members[0] = safe;
        t = new TimelockController(delay, members, members, msg.sender);
        t.grantRole(t.CANCELLER_ROLE(), councilSafe);
        t.renounceRole(t.DEFAULT_ADMIN_ROLE(), msg.sender);
    }

    function _verify(TimelockController t, uint256 delay, address safe, address councilSafe) private view {
        require(t.getMinDelay() == delay, "delay");
        require(t.hasRole(t.PROPOSER_ROLE(), safe), "proposer");
        require(t.hasRole(t.EXECUTOR_ROLE(), safe), "executor");
        require(t.hasRole(t.CANCELLER_ROLE(), councilSafe), "council canceller");
        require(t.hasRole(t.DEFAULT_ADMIN_ROLE(), address(t)), "not self-administered");
        require(!t.hasRole(t.DEFAULT_ADMIN_ROLE(), msg.sender), "deployer kept admin");
        require(!t.hasRole(t.PROPOSER_ROLE(), msg.sender), "deployer can propose");
        require(!t.hasRole(t.CANCELLER_ROLE(), msg.sender), "deployer can cancel");
        require(!t.hasRole(t.EXECUTOR_ROLE(), address(0)), "open executor");
    }
}
