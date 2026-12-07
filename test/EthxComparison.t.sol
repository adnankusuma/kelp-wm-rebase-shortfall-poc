// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import { Test, console2 } from "forge-std/Test.sol";

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IWM {
    function nextLockedNonce(address) external view returns (uint256);
    function nextUnusedNonce(address) external view returns (uint256);
    function unlockedWithdrawalsCount(address) external view returns (uint256);
    function withdrawalRequests(bytes32) external view returns (uint256, uint256, uint256);
    function getRequestId(address, uint256) external pure returns (bytes32);
    function completeWithdrawalForUser(address, address, string calldata) external;
}

/// @notice R-1 comparison cell: the ETHx leg runs the identical fixed-claim
/// completion code path as the stETH leg, but ETHx does not rebase, so the
/// WithdrawalManager's ETHx balance cannot shrink between unlock and
/// completion. Census shows balance == sum of fixed payouts exactly (zero
/// buffer, zero shortfall). A hypothetical 5% balance shrink (which ETHx
/// cannot undergo) reproduces the identical tail-freeze, isolating the
/// defect to fixed claims meeting a shrinking balance.
contract EthxComparisonTest is Test {
    address constant WM = 0x62De59c08eB5dAE4b7E6F7a8cAd3006d6965ec16;
    address constant ETHX = 0xA35b1B31Ce002FBF2058D22F30f95D405200A15b;
    address constant OPERATOR_ADDR = 0xF2099c4783921f44Ac988B67e743DAeFd4A00efd;
    address constant SINK = address(0xdead);
    uint256 constant FORK_BLOCK = 26575248;

    IWM wm = IWM(WM);
    IERC20Min ethx = IERC20Min(ETHX);

    mapping(uint256 => address) userOfNonce;
    uint256[] nonces;
    uint256[] payouts;
    uint256 totalPayouts;
    uint256 wmBalance;

    function setUp() public {
        vm.createSelectFork("https://ethereum-rpc.publicnode.com", FORK_BLOCK);
        string memory ujson = vm.readFile("data/ethx_nonce_user.json");
        string[] memory keys = vm.parseJsonKeys(ujson, "$");
        for (uint256 i = 0; i < keys.length; i++) {
            userOfNonce[vm.parseUint(keys[i])] = vm.parseJsonAddress(ujson, string.concat(".", keys[i]));
        }
        string memory json = vm.readFile("data/ethx_unlocked.json");
        uint256[] memory ns = vm.parseJsonUintArray(json, ".nonces");
        uint256[] memory ps = vm.parseJsonUintArray(json, ".payouts");
        wmBalance = ethx.balanceOf(WM);
        vm.pauseGasMetering();
        for (uint256 i = 0; i < ns.length; i++) {
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(ETHX, ns[i]));
            require(expected == ps[i], "ETHx payout mismatch vs census");
            nonces.push(ns[i]);
            payouts.push(expected);
            totalPayouts += expected;
        }
        vm.resumeGasMetering();
        require(nonces.length == wm.unlockedWithdrawalsCount(ETHX), "ETHx census count != counter");
    }

    function _completeInOrder() internal returns (uint256 done, uint256 firstRevert, uint256 paid) {
        firstRevert = type(uint256).max;
        vm.pauseGasMetering();
        for (uint256 i = 0; i < nonces.length; i++) {
            uint256 n = nonces[i];
            address user = userOfNonce[n];
            if (user == address(0)) continue;
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(ETHX, n));
            if (expected == 0) continue;
            uint256 balBefore = ethx.balanceOf(user);
            vm.prank(OPERATOR_ADDR);
            try wm.completeWithdrawalForUser(ETHX, user, "") {
                done++;
                paid += ethx.balanceOf(user) - balBefore;
            } catch {
                firstRevert = n;
                break;
            }
        }
        vm.resumeGasMetering();
    }

    function _remainingClaims() internal returns (uint256 sum, uint256 count) {
        vm.pauseGasMetering();
        for (uint256 i = 0; i < nonces.length; i++) {
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(ETHX, nonces[i]));
            if (expected > 0) {
                sum += expected;
                count++;
            }
        }
        vm.resumeGasMetering();
    }

    function test_ethx_census_zeroBuffer() public {
        console2.log("ETHx WM balance B:", wmBalance);
        console2.log("ETHx sum unlocked payouts P:", totalPayouts);
        console2.log("ETHx B-P:", wmBalance - totalPayouts);
        console2.log("ETHx unlocked count:", nonces.length);
        console2.log("ETHx counter:", wm.unlockedWithdrawalsCount(ETHX));
        console2.log("ETHx nextLocked:", wm.nextLockedNonce(ETHX));
        console2.log("ETHx nextUnused:", wm.nextUnusedNonce(ETHX));
        assertEq(wmBalance, totalPayouts, "ETHx: balance must equal fixed payouts exactly (non-rebasing)");
        assertEq(nonces.length, wm.unlockedWithdrawalsCount(ETHX), "count != counter");
    }

    function test_ethx_allComplete_zeroBuffer() public {
        (uint256 done, uint256 firstRevert, uint256 paid) = _completeInOrder();
        (uint256 remSum, uint256 remCount) = _remainingClaims();
        console2.log("ETHx complete-all: done", done);
        console2.log("ETHx complete-all: firstRevert", firstRevert);
        console2.log("ETHx complete-all: paid", paid);
        console2.log("ETHx complete-all: remaining claims", remSum);
        console2.log("ETHx complete-all: remaining count", remCount);
        console2.log("ETHx complete-all: final WM balance", ethx.balanceOf(WM));
        assertEq(firstRevert, type(uint256).max, "no ETHx completion may revert");
        assertEq(remCount, 0, "all ETHx claims must complete");
        assertEq(paid, totalPayouts, "paid must equal sum of fixed payouts");
        assertEq(ethx.balanceOf(WM), 0, "zero buffer: balance drains to exactly zero");
    }

    function test_ethx_hypotheticalShrink_sameDefect() public {
        // Hypothetical: remove 5% of the WM ETHx balance, simulating a
        // balance shrink that ETHx (non-rebasing) cannot undergo. The same
        // fixed-claim code path must then freeze the tail identically.
        uint256 shrink = (wmBalance * 500) / 10_000;
        vm.prank(WM);
        ethx.transfer(SINK, shrink);
        console2.log("ETHx hypothetical shrink (5%):", shrink);
        console2.log("ETHx balance after shrink:", ethx.balanceOf(WM));
        (uint256 done, uint256 firstRevert,) = _completeInOrder();
        (uint256 remSum, uint256 remCount) = _remainingClaims();
        uint256 bal = ethx.balanceOf(WM);
        console2.log("ETHx shrink: done", done);
        console2.log("ETHx shrink: firstRevertNonce", firstRevert);
        console2.log("ETHx shrink: WM balance", bal);
        console2.log("ETHx shrink: remaining claims", remSum);
        console2.log("ETHx shrink: remaining count", remCount);
        console2.log("ETHx shrink: shortfall", remSum - bal);
        assertTrue(firstRevert != type(uint256).max, "tail must revert under hypothetical shrink");
        assertEq(remSum - bal, shrink, "shortfall must equal the shrink exactly (B==P before)");
    }
}
