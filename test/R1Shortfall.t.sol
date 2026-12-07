// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import { Test, console2 } from "forge-std/Test.sol";

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IWM {
    function nextLockedNonce(address) external view returns (uint256);
    function nextUnusedNonce(address) external view returns (uint256);
    function unlockedWithdrawalsCount(address) external view returns (uint256);
    function withdrawalRequests(bytes32) external view returns (uint256, uint256, uint256);
    function getRequestId(address, uint256) external pure returns (bytes32);
    function completeWithdrawalForUser(address, address, string calldata) external;
    function unlockQueue(address, uint256, uint256, uint256, uint256, uint256) external returns (uint256, uint256);
    function sweepRemainingAssets(address) external returns (uint256);
    function initiateWithdrawal(address, uint256, string calldata) external;
    function paused() external view returns (bool);
    function unpause() external;
}

interface IOracle {
    function rsETHPrice() external view returns (uint256);
    function highestRsethPrice() external view returns (uint256);
    function updateRSETHPrice() external;
    function setPricePercentageLimit(uint256) external;
    function paused() external view returns (bool);
    function unpause() external;
}

interface IPool {
    function nodeDelegatorQueue(uint256) external view returns (address);
    function transferAssetToLRTUnstakingVault(address, uint256) external;
    function transferAssetToNodeDelegator(uint256, address, uint256) external;
    function isNodeDelegator(address) external view returns (uint256);
    function getNodeDelegatorQueue() external view returns (address[] memory);
    function maxNodeDelegatorLimit() external view returns (uint256);
    function updateMaxNodeDelegatorLimit(uint256) external;
    function addNodeDelegatorContractToQueue(address[] calldata) external;
    function removeNodeDelegatorContractFromQueue(address) external;
    function paused() external view returns (bool);
    function unpause() external;
}

interface IAccessControlMin {
    function hasRole(bytes32, address) external view returns (bool);
}

/// @notice R-1 PoC: post-unlock negative rebase (Lido slash) leaves fixed stETH
/// payout claims exceeding LRTWithdrawalManager's shrunken balance; tail
/// completions revert (FCFS race), and no in-protocol function restores
/// completability. Fork simulation: the balance effect of a negative rebase
/// is simulated by transferring stETH out of each Kelp holder (Lido pooled
/// total is irrelevant to Kelp accounting, which reads balances). Role grants
/// are in-fork storage writes used only to execute operator/admin paths.
contract R1ShortfallTest is Test {
    address constant WM = 0x62De59c08eB5dAE4b7E6F7a8cAd3006d6965ec16;
    address constant STETH = 0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84;
    address constant POOL = 0x036676389e48133B63a802f8635AD39E752D375D;
    address constant ORACLE = 0x349A73444b1a310BAe67ef67973022020d70020d;
    address constant VAULT = 0xc66830E2667bc740c0BED9A71F18B14B8c8184bA;
    address constant CONVERTER = 0x598dbcb99711E5577fF76ef4577417197B939Dfa;
    address constant STETH_STRATEGY = 0x93c4b944D05dfe6df7645A86cd2206016c51564D;
    address constant CONFIG = 0x947Cb49334e6571ccBFEF1f1f1178d8469D65ec7;
    address constant RSETH = 0xA1290d69c65A6Fe4DF752f95823fae25cB99e5A7;
    address constant SINK = address(0xdead);
    uint256 constant FORK_BLOCK = 26575248;

    bytes32 constant MANAGER = keccak256("MANAGER");
    bytes32 constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 constant ASSET_TRANSFER_ROLE = keccak256("ASSET_TRANSFER_ROLE");
    bytes32 constant DEFAULT_ADMIN_ROLE = bytes32(0);

    // Live role holders, verified via hasRole on 7 Dec 2026 (RoleGranted
    // logs via Blockscout + live hasRole reads). Pranked in-fork to execute
    // operator/manager/admin paths as the real holders would.
    address constant ADMIN_ADDR = 0xb3696a817D01C8623E66D156B6798291fa10a46d;
    address constant MANAGER_ADDR = 0xCbcdd778AA25476F203814214dD3E9b9c46829A1;
    address constant OPERATOR_ADDR = 0xF2099c4783921f44Ac988B67e743DAeFd4A00efd;
    address constant ASSET_TRANSFER_ADDR = 0x4E24A7E8B276b8ed42124C9e09C811f3eDC98c62;

    IWM wm = IWM(WM);
    IERC20Min steth = IERC20Min(STETH);
    IOracle oracle = IOracle(ORACLE);
    IPool pool = IPool(POOL);

    mapping(uint256 => address) userOfNonce;
    uint256[] unlockedNonces;
    uint256[] unlockedPayouts;
    uint256 totalPayouts; // P
    uint256 wmBalance; // B

    function setUp() public {
        vm.createSelectFork("https://ethereum-rpc.publicnode.com", FORK_BLOCK);
        _loadUsers();
        _census();
        _verifyRoles();
    }

    // ---------- helpers ----------

    function _loadUsers() internal {
        string memory json = vm.readFile("data/nonce_user.json");
        string[] memory keys = vm.parseJsonKeys(json, "$");
        for (uint256 i = 0; i < keys.length; i++) {
            uint256 nonce = vm.parseUint(keys[i]);
            userOfNonce[nonce] = vm.parseJsonAddress(json, string.concat(".", keys[i]));
        }
        console2.log("user map entries:", keys.length);
    }

    function _census() internal {
        // Unlocked set fetched off-chain via Multicall3 (data/unlocked.json),
        // verified on-fork against the live counter, balance, and every
        // payout value.
        string memory json = vm.readFile("data/unlocked.json");
        uint256[] memory nonces = vm.parseJsonUintArray(json, ".nonces");
        uint256[] memory payouts = vm.parseJsonUintArray(json, ".payouts");
        wmBalance = steth.balanceOf(WM);
        totalPayouts = 0;
        delete unlockedNonces;
        delete unlockedPayouts;
        vm.pauseGasMetering();
        for (uint256 i = 0; i < nonces.length; i++) {
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(STETH, nonces[i]));
            require(expected == payouts[i], "payout mismatch vs off-chain census");
            unlockedNonces.push(nonces[i]);
            unlockedPayouts.push(expected);
            totalPayouts += expected;
        }
        vm.resumeGasMetering();
        require(unlockedNonces.length == wm.unlockedWithdrawalsCount(STETH), "census count != counter");
    }

    function _censusFresh() internal {
        // After in-test unlocks: rescan only the tail range plus prior set.
        vm.pauseGasMetering();
        uint256 nextLocked = wm.nextLockedNonce(STETH);
        uint256 startNonce = unlockedNonces.length == 0 ? 0 : unlockedNonces[unlockedNonces.length - 1] + 1;
        for (uint256 n = startNonce; n < nextLocked; n++) {
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(STETH, n));
            if (expected > 0) {
                unlockedNonces.push(n);
                unlockedPayouts.push(expected);
                totalPayouts += expected;
            }
        }
        wmBalance = steth.balanceOf(WM);
        vm.resumeGasMetering();
    }

    function _verifyRoles() internal view {
        require(IAccessControlMin(CONFIG).hasRole(DEFAULT_ADMIN_ROLE, ADMIN_ADDR), "admin holder mismatch");
        require(IAccessControlMin(CONFIG).hasRole(MANAGER, MANAGER_ADDR), "manager holder mismatch");
        require(IAccessControlMin(CONFIG).hasRole(OPERATOR_ROLE, OPERATOR_ADDR), "operator holder mismatch");
        require(
            IAccessControlMin(CONFIG).hasRole(ASSET_TRANSFER_ROLE, ASSET_TRANSFER_ADDR), "asset-transfer holder mismatch"
        );
    }

    function _holders() internal view returns (address[] memory hs) {
        address[] memory tmp = new address[](16);
        uint256 c = 0;
        tmp[c++] = POOL;
        tmp[c++] = WM;
        tmp[c++] = VAULT;
        tmp[c++] = CONVERTER;
        tmp[c++] = STETH_STRATEGY; // strategy-held stETH rebases too
        for (uint256 i = 0; i < 12; i++) {
            try pool.nodeDelegatorQueue(i) returns (address ndc) {
                tmp[c++] = ndc;
            } catch {
                break;
            }
        }
        hs = new address[](c);
        for (uint256 i = 0; i < c; i++) hs[i] = tmp[i];
    }

    /// @dev Simulate a negative rebase of fraction fBps/10000 on every Kelp
    /// stETH holder by transferring f of each balance out to a sink.
    function _shrinkAll(uint256 fBps) internal {
        address[] memory hs = _holders();
        for (uint256 i = 0; i < hs.length; i++) {
            uint256 bal = steth.balanceOf(hs[i]);
            uint256 amt = (bal * fBps) / 10_000;
            if (amt > 0) {
                vm.prank(hs[i]);
                steth.transfer(SINK, amt);
            }
        }
    }

    /// @dev Complete unlocked withdrawals in nonce order (per-user oldest
    /// first is enforced by the contract). Returns (completedCount,
    /// firstRevertNonce or type(uint256).max, paidOut).
    function _completeInOrder() internal returns (uint256 done, uint256 firstRevert, uint256 paid) {
        firstRevert = type(uint256).max;
        vm.pauseGasMetering();
        for (uint256 i = 0; i < unlockedNonces.length; i++) {
            uint256 n = unlockedNonces[i];
            address user = userOfNonce[n];
            if (user == address(0)) continue;
            // Skip requests already completed (deleted on-chain).
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(STETH, n));
            if (expected == 0) continue; // unmappable legacy nonce: claim remains
            uint256 balBefore = steth.balanceOf(user);
            vm.prank(OPERATOR_ADDR);
            try wm.completeWithdrawalForUser(STETH, user, "") {
                done++;
                paid += steth.balanceOf(user) - balBefore;
            } catch {
                firstRevert = n;
                break;
            }
        }
        vm.resumeGasMetering();
    }

    function _remainingClaims() internal returns (uint256 sum, uint256 count) {
        // Scan only the known unlocked set (281 nonces); completed requests
        // are deleted on-chain, so expected == 0 marks them done.
        vm.pauseGasMetering();
        for (uint256 i = 0; i < unlockedNonces.length; i++) {
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(STETH, unlockedNonces[i]));
            if (expected > 0) {
                sum += expected;
                count++;
            }
        }
        vm.resumeGasMetering();
    }

    // ---------- tests ----------

    function test_census() public {
        uint256 counter = wm.unlockedWithdrawalsCount(STETH);
        uint256 surplus = wmBalance - totalPayouts;
        uint256 unmappable = 0;
        for (uint256 i = 0; i < unlockedNonces.length; i++) {
            if (userOfNonce[unlockedNonces[i]] == address(0)) unmappable++;
        }
        console2.log("WM stETH balance B:", wmBalance);
        console2.log("sum unlocked payouts P:", totalPayouts);
        console2.log("surplus S = B-P:", surplus);
        console2.log("f* (bps) = S/B:", (surplus * 10_000) / wmBalance);
        console2.log("unlocked found:", unlockedNonces.length);
        console2.log("counter:", counter);
        console2.log("unmappable unlocked nonces:", unmappable);
        console2.log("nonce min:", unlockedNonces[0]);
        console2.log("nonce max:", unlockedNonces[unlockedNonces.length - 1]);
        assertEq(unlockedNonces.length, counter, "census count != counter");
        assertGt(wmBalance, totalPayouts, "today: balance must cover payouts");
    }

    function test_control_smallSlash_allComplete() public {
        // f = 1% < f* (~3.17% today): every completion must succeed.
        _shrinkAll(100);
        oracle.updateRSETHPrice();
        assertFalse(wm.paused(), "1% slash must not pause WM");
        (uint256 done, uint256 firstRevert,) = _completeInOrder();
        (uint256 remSum, uint256 remCount) = _remainingClaims();
        console2.log("control: completed", done);
        console2.log("control: firstRevert", firstRevert);
        console2.log("control: remaining claims", remSum);
        console2.log("control: remaining count", remCount);
        console2.log("control: WM balance", steth.balanceOf(WM));
        assertEq(firstRevert, type(uint256).max, "no completion may revert at f=1% today");
        assertGe(steth.balanceOf(WM), remSum, "balance covers remaining claims");
    }

    function test_shortfall_todayState_f5_pauseThenFreeze() public {
        uint256 priceBefore = oracle.rsETHPrice();
        _shrinkAll(500); // f = 5% > f*
        oracle.updateRSETHPrice(); // downside breaker: pauses, price frozen
        assertTrue(wm.paused(), "5% slash must pause WM via breaker");
        assertEq(oracle.rsETHPrice(), priceBefore, "price frozen during pause");

        // Admin recovery: unpause oracle, disable limit, update, unpause WM+pool.
        vm.startPrank(ADMIN_ADDR);
        oracle.unpause();
        oracle.setPricePercentageLimit(0);
        vm.stopPrank();
        oracle.updateRSETHPrice();
        uint256 priceAfter = oracle.rsETHPrice();
        console2.log("price before:", priceBefore);
        console2.log("price after:", priceAfter);
        assertLt(priceAfter, priceBefore, "price must fall to fair after recovery");
        vm.startPrank(ADMIN_ADDR);
        wm.unpause();
        pool.unpause();
        vm.stopPrank();

        (uint256 done, uint256 firstRevert,) = _completeInOrder();
        (uint256 remSum, uint256 remCount) = _remainingClaims();
        uint256 bal = steth.balanceOf(WM);
        console2.log("f5: completed", done);
        console2.log("f5: firstRevertNonce", firstRevert);
        console2.log("f5: WM balance", bal);
        console2.log("f5: remaining claims", remSum);
        console2.log("f5: remaining count", remCount);
        console2.log("f5: shortfall", remSum - bal);
        assertTrue(firstRevert != type(uint256).max, "tail completion must revert");
        assertGt(remSum, bal, "shortfall must exist");

        // No in-protocol recovery: sweep blocked while unlocked exist.
        vm.prank(MANAGER_ADDR);
        vm.expectRevert();
        wm.sweepRemainingAssets(STETH);

        // Donation (external, discretionary) restores completability.
        uint256 shortfall = remSum - bal;
        vm.prank(POOL);
        steth.transfer(WM, shortfall + 1 ether);
        (uint256 done2, uint256 firstRevert2,) = _completeInOrder();
        console2.log("f5 post-donation: completed", done2);
        console2.log("f5 post-donation: firstRevert", firstRevert2);
        assertEq(firstRevert2, type(uint256).max, "donation must restore completions");
    }

    function test_shortfall_steadyState_f1_noPause() public {
        // Simulate steady state: operator funds vault from DepositPool and
        // unlocks a fresh batch, diluting the legacy surplus ratio.
        address user = makeAddr("freshWithdrawer");
        deal(RSETH, user, 5_000 ether);
        vm.startPrank(user);
        IERC20Min(RSETH).approve(WM, type(uint256).max);
        for (uint256 i = 0; i < 10; i++) {
            wm.initiateWithdrawal(STETH, 500 ether, "");
        }
        vm.stopPrank();

        uint256 firstFreshNonce = wm.nextUnusedNonce(STETH) - 10;
        for (uint256 i = 0; i < 10; i++) {
            userOfNonce[firstFreshNonce + i] = user;
        }
        vm.prank(ASSET_TRANSFER_ADDR);
        pool.transferAssetToLRTUnstakingVault(STETH, 13_000 ether);
        vm.prank(OPERATOR_ADDR);
        (uint256 burned, uint256 unlockedAmt) =
            wm.unlockQueue(STETH, type(uint256).max, 0, 0, type(uint256).max, type(uint256).max);
        console2.log("steady: burned", burned);
        console2.log("steady: unlockedAmt", unlockedAmt);

        _censusFresh(); // refresh B, P with fresh batch included
        uint256 surplus = wmBalance - totalPayouts;
        uint256 fStarBps = (surplus * 10_000) / wmBalance;
        console2.log("steady: B", wmBalance);
        console2.log("steady: P", totalPayouts);
        console2.log("steady: S", surplus);
        console2.log("steady: f* bps", fStarBps);
        assertLt(fStarBps, 100, "steady-state f* must be < 1%");

        // f = 1%: below the ~2.33% pause threshold, above steady-state f*.
        _shrinkAll(100);
        oracle.updateRSETHPrice();
        assertFalse(wm.paused(), "1% slash must not pause WM");

        (uint256 done, uint256 firstRevert,) = _completeInOrder();
        (uint256 remSum, uint256 remCount) = _remainingClaims();
        uint256 bal = steth.balanceOf(WM);
        console2.log("steady f1: completed", done);
        console2.log("steady f1: firstRevertNonce", firstRevert);
        console2.log("steady f1: WM balance", bal);
        console2.log("steady f1: remaining claims", remSum);
        console2.log("steady f1: remaining count", remCount);
        if (remSum > bal) console2.log("steady f1: shortfall", remSum - bal);
        assertTrue(firstRevert != type(uint256).max, "tail completion must revert at f=1% steady state");
        assertGt(remSum, bal, "shortfall must exist");

        vm.prank(MANAGER_ADDR);
        vm.expectRevert();
        wm.sweepRemainingAssets(STETH);

        uint256 shortfall = remSum - bal;
        vm.prank(POOL);
        steth.transfer(WM, shortfall + 1 ether);
        (, uint256 firstRevert2,) = _completeInOrder();
        assertEq(firstRevert2, type(uint256).max, "donation must restore completions");
    }

    /// @dev Current shortfall: remaining fixed claims minus WM balance.
    function _shortfall() internal returns (uint256) {
        (uint256 remSum,) = _remainingClaims();
        uint256 bal = steth.balanceOf(WM);
        require(remSum > bal, "no shortfall");
        return remSum - bal;
    }

    /// @dev True if completing the oldest still-frozen mapped request reverts.
    function _frozenCompletionReverts() internal returns (bool) {
        address user;
        vm.pauseGasMetering();
        for (uint256 i = 0; i < unlockedNonces.length; i++) {
            (, uint256 expected,) = wm.withdrawalRequests(wm.getRequestId(STETH, unlockedNonces[i]));
            if (expected > 0 && userOfNonce[unlockedNonces[i]] != address(0)) {
                user = userOfNonce[unlockedNonces[i]];
                break;
            }
        }
        vm.resumeGasMetering();
        if (user == address(0)) return false;
        vm.prank(OPERATOR_ADDR);
        try wm.completeWithdrawalForUser(STETH, user, "") {
            return false;
        } catch {
            return true;
        }
    }

    /// @dev Reach the f=5% shortfall state; returns the shortfall.
    function _reachF5Shortfall() internal returns (uint256 shortfall0) {
        _shrinkAll(500);
        oracle.updateRSETHPrice();
        assertTrue(wm.paused(), "5% slash must pause WM via breaker");
        vm.startPrank(ADMIN_ADDR);
        oracle.unpause();
        oracle.setPricePercentageLimit(0);
        vm.stopPrank();
        oracle.updateRSETHPrice();
        vm.startPrank(ADMIN_ADDR);
        wm.unpause();
        pool.unpause();
        vm.stopPrank();

        (uint256 done, uint256 firstRevert,) = _completeInOrder();
        (uint256 remSum, uint256 remCount) = _remainingClaims();
        uint256 bal = steth.balanceOf(WM);
        shortfall0 = remSum - bal;
        console2.log("topup: completed", done);
        console2.log("topup: firstRevertNonce", firstRevert);
        console2.log("topup: frozen count", remCount);
        console2.log("topup: remaining claims", remSum);
        console2.log("topup: WM balance", bal);
        console2.log("topup: shortfall", shortfall0);
        assertTrue(firstRevert != type(uint256).max, "tail completion must revert");
        assertGt(remSum, bal, "shortfall must exist");
        assertApproxEqAbs(shortfall0, 14545610561621045835, 1e15, "shortfall matches f5 test (14.5456... stETH)");
        assertTrue(_frozenCompletionReverts(), "frozen completion reverts at shortfall state");
    }

    /// @dev (a) unlockQueue for the next locked batch.
    function _attemptUnlockQueue(uint256 shortfall0) internal {
        address freshUser = makeAddr("postShortfallWithdrawer");
        deal(RSETH, freshUser, 100 ether);
        vm.startPrank(freshUser);
        IERC20Min(RSETH).approve(WM, type(uint256).max);
        wm.initiateWithdrawal(STETH, 100 ether, "");
        vm.stopPrank();
        userOfNonce[wm.nextUnusedNonce(STETH) - 1] = freshUser;

        vm.prank(ASSET_TRANSFER_ADDR);
        pool.transferAssetToLRTUnstakingVault(STETH, 1_000 ether);

        uint256 balBefore = steth.balanceOf(WM);
        vm.prank(OPERATOR_ADDR);
        (uint256 burned, uint256 unlockedAmt) =
            wm.unlockQueue(STETH, type(uint256).max, 0, 0, type(uint256).max, type(uint256).max);
        uint256 balAfter = steth.balanceOf(WM);
        _censusFresh();
        console2.log("a: burned", burned);
        console2.log("a: unlockedAmt", unlockedAmt);
        console2.log("a: WM bal delta", balAfter - balBefore);
        console2.log("a: shortfall after unlock", _shortfall());
        assertGt(unlockedAmt, 0, "unlock must process the fresh batch");
        assertApproxEqAbs(balAfter - balBefore, unlockedAmt, 1e12, "unlock redeems exactly the newly unlocked sum");
        assertApproxEqAbs(_shortfall(), shortfall0, 1e12, "shortfall vs frozen four unchanged by unlockQueue");
        // The new redemption funds let the operator pay the frozen four, but
        // the deficit is conserved exactly: completing in nonce order still
        // hits a revert, now at the fresh batch's tail. unlockQueue shifts
        // who freezes; it does not reduce the shortfall by one wei.
        (uint256 doneA, uint256 firstRevertA,) = _completeInOrder();
        console2.log("a: completions after unlock", doneA);
        console2.log("a: firstRevertNonce after unlock", firstRevertA);
        console2.log("a: shortfall after completion pass", _shortfall());
        assertTrue(firstRevertA != type(uint256).max, "tail completion still reverts after unlockQueue");
        assertApproxEqAbs(_shortfall(), shortfall0, 1e12, "shortfall conserved through unlock + completions");
        assertTrue(_frozenCompletionReverts(), "frozen completion still reverts after unlockQueue");
    }

    /// @dev (b) DepositPool asset transfers: no wired path names WM.
    function _attemptDepositPoolTransfers(uint256 shortfall0) internal {
        assertEq(pool.isNodeDelegator(WM), 0, "WM is not a node delegator");
        address[] memory queue = pool.getNodeDelegatorQueue();
        for (uint256 i = 0; i < queue.length; i++) {
            assertTrue(queue[i] != WM, "WM not in NDC queue");
        }
        uint256 wmBal = steth.balanceOf(WM);
        uint256 vaultBal = steth.balanceOf(VAULT);
        vm.prank(ASSET_TRANSFER_ADDR);
        pool.transferAssetToLRTUnstakingVault(STETH, 100 ether);
        assertEq(steth.balanceOf(WM), wmBal, "vault transfer does not touch WM");
        assertApproxEqAbs(steth.balanceOf(VAULT) - vaultBal, 100 ether, 1e12, "vault received the transfer");

        uint256 ndc0Bal = steth.balanceOf(queue[0]);
        vm.prank(ASSET_TRANSFER_ADDR);
        pool.transferAssetToNodeDelegator(0, STETH, 100 ether);
        assertEq(steth.balanceOf(WM), wmBal, "NDC transfer does not touch WM");
        assertApproxEqAbs(steth.balanceOf(queue[0]) - ndc0Bal, 100 ether, 1e12, "NDC0 received the transfer");

        // Destination is index-based; an out-of-range index reverts and no
        // in-range index names WM (asserted above).
        vm.prank(ASSET_TRANSFER_ADDR);
        vm.expectRevert();
        pool.transferAssetToNodeDelegator(queue.length + 100, STETH, 1 ether);

        assertApproxEqAbs(_shortfall(), shortfall0, 1e12, "shortfall unchanged by DepositPool transfers");
        assertTrue(_frozenCompletionReverts(), "frozen completion still reverts after DepositPool transfers");
    }

    /// @dev Disclosure probe: the only DepositPool route to WM requires the
    /// admin to first add WM to the node-delegator queue. That is a
    /// discretionary privileged reconfiguration (admin queue edit +
    /// asset-transfer role), not a recovery path wired into the withdrawal
    /// mechanism. Demonstrate it mechanically with a partial amount.
    function _probeQueueCorruption(uint256 shortfall0) internal {
        address[] memory addWm = new address[](1);
        addWm[0] = WM;
        vm.startPrank(ADMIN_ADDR);
        if (pool.getNodeDelegatorQueue().length >= pool.maxNodeDelegatorLimit()) {
            pool.updateMaxNodeDelegatorLimit(pool.getNodeDelegatorQueue().length + 1);
        }
        pool.addNodeDelegatorContractToQueue(addWm);
        vm.stopPrank();
        uint256 wmIndex = pool.getNodeDelegatorQueue().length - 1;
        assertEq(pool.getNodeDelegatorQueue()[wmIndex], WM, "admin appended WM to NDC queue");
        uint256 wmBal = steth.balanceOf(WM);
        vm.prank(ASSET_TRANSFER_ADDR);
        pool.transferAssetToNodeDelegator(wmIndex, STETH, 1 ether);
        assertApproxEqAbs(steth.balanceOf(WM) - wmBal, 1 ether, 1e12, "queue-corruption route mechanically moves funds");
        uint256 shortfallC = _shortfall();
        console2.log("probe: shortfall after 1 ether privileged transfer", shortfallC);
        assertApproxEqAbs(shortfallC, shortfall0 - 1 ether, 1e12, "privileged transfer reduces shortfall only by its amount");
        (uint256 doneC, uint256 firstRevertC,) = _completeInOrder();
        console2.log("probe: completions after partial transfer", doneC);
        assertTrue(firstRevertC != type(uint256).max, "tail still frozen after partial privileged transfer");
        assertApproxEqAbs(_shortfall(), shortfallC, 1e12, "shortfall conserved through partial-transfer completions");
        // WM cannot even be removed cleanly: removal calls NDC interface
        // functions WM does not implement (and WM holds LST balance).
        vm.prank(ADMIN_ADDR);
        try pool.removeNodeDelegatorContractFromQueue(WM) {
            console2.log("probe: WM removed from queue");
        } catch {
            console2.log("probe: WM removal reverts (not a real NDC)");
        }
    }

    /// @notice P-R1-4: after the f=5% shortfall state (4 frozen requests,
    /// shortfall 14.545610561621045835 stETH), attempt every in-protocol
    /// recovery route as the live role holders and show the shortfall is
    /// unchanged by all of them; only a discretionary external transfer
    /// restores the frozen completions.
    function test_noInProtocolTopUp_afterShortfall() public {
        uint256 shortfall0 = _reachF5Shortfall();

        // (a) unlockQueue for the next locked batch
        _attemptUnlockQueue(shortfall0);

        // (b) DepositPool asset transfers
        _attemptDepositPoolTransfers(shortfall0);

        // (c) sweepRemainingAssets
        vm.prank(MANAGER_ADDR);
        vm.expectRevert(abi.encodeWithSignature("PendingWithdrawalsExist()"));
        wm.sweepRemainingAssets(STETH);
        assertTrue(_frozenCompletionReverts(), "frozen completion still reverts after sweep attempt");

        // disclosure probe (admin queue corruption)
        _probeQueueCorruption(shortfall0);

        // only a discretionary external transfer restores completions
        uint256 shortfallF = _shortfall();
        vm.prank(SINK);
        steth.transfer(WM, shortfallF + 1 ether);
        (uint256 doneF, uint256 firstRevertF,) = _completeInOrder();
        (uint256 remSumF, uint256 remCountF) = _remainingClaims();
        console2.log("final: completed", doneF);
        console2.log("final: remaining claims", remSumF);
        console2.log("final: remaining count", remCountF);
        assertEq(firstRevertF, type(uint256).max, "external transfer restores completions");
        assertGe(steth.balanceOf(WM), remSumF, "balance covers remaining claims after external transfer");
    }
}
