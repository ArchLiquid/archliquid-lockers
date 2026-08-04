// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ArchTreasury} from "@archliquid/core/ArchTreasury.sol";
import {ArchV4PositionLocker} from "../src/ArchV4PositionLocker.sol";
import {PoolKey} from "../src/interfaces/IUniswapV4.sol";
import {MockERC20, MockV4PoolManager, MockV4PositionManager} from "./mocks/Mocks.sol";

contract ArchV4PositionLockerTest is Test {
    uint256 private constant FEE = 0.02 ether;
    uint128 private constant LIQUIDITY = 1_000_000;

    ArchTreasury private treasury;
    ArchV4PositionLocker private locker;
    MockV4PoolManager private poolManager;
    MockV4PositionManager private positionManager;
    MockERC20 private currencyA;
    MockERC20 private currencyB;

    address private alice = makeAddr("alice");
    address private bob = makeAddr("bob");
    address private subscriber = makeAddr("subscriber");
    uint256 private tokenId;

    function setUp() public {
        treasury = new ArchTreasury(address(this));
        poolManager = new MockV4PoolManager();
        positionManager = new MockV4PositionManager(address(poolManager));
        currencyA = new MockERC20("Currency A", "A");
        currencyB = new MockERC20("Currency B", "B");
        locker = new ArchV4PositionLocker(FEE, payable(address(treasury)), positionManager, address(this));

        tokenId = positionManager.mintPosition(alice, _poolKey(address(0)), LIQUIDITY, subscriber);
        vm.prank(alice);
        positionManager.approve(address(locker), tokenId);
        vm.deal(alice, 10 ether);
    }

    function _poolKey(address hook) private view returns (PoolKey memory key) {
        (address currency0, address currency1) = address(currencyA) < address(currencyB)
            ? (address(currencyA), address(currencyB))
            : (address(currencyB), address(currencyA));
        key = PoolKey({currency0: currency0, currency1: currency1, fee: 3000, tickSpacing: 60, hooks: hook});
    }

    function _lock() private returns (uint256 id) {
        vm.prank(alice);
        id = locker.lock{value: FEE}(tokenId, uint64(block.timestamp + 30 days), alice);
    }

    function test_constructorPinsCanonicalManagers() public view {
        assertEq(address(locker.POSITION_MANAGER()), address(positionManager));
        assertEq(locker.POOL_MANAGER(), address(poolManager));
    }

    function test_constructorRejectsPoolManagerWithoutCode() public {
        MockV4PositionManager badManager = new MockV4PositionManager(address(0xBEEF));
        vm.expectRevert("locker: invalid pool manager");
        new ArchV4PositionLocker(FEE, payable(address(treasury)), badManager, address(this));
    }

    function test_lockCustodiesPositionForMinimumDuration() public {
        uint256 id = _lock();
        ArchV4PositionLocker.Lock memory created = locker.getLock(id);

        assertEq(address(treasury).balance, FEE);
        assertEq(positionManager.ownerOf(tokenId), address(locker));
        assertEq(created.tokenId, tokenId);
        assertEq(created.owner, alice);
        assertEq(created.removedSubscriber, subscriber);
        assertEq(positionManager.subscriber(tokenId), address(0));
    }

    function test_lockRejectsUnapprovedHook() public {
        address hook = makeAddr("hook");
        uint256 hookedId = positionManager.mintPosition(alice, _poolKey(hook), LIQUIDITY, address(0));
        vm.prank(alice);
        positionManager.approve(address(locker), hookedId);

        vm.prank(alice);
        vm.expectRevert("locker: hook not approved");
        locker.lock{value: FEE}(hookedId, uint64(block.timestamp + 30 days), alice);
        assertEq(positionManager.ownerOf(hookedId), alice);
        assertEq(address(treasury).balance, 0);
    }

    function test_lockAcceptsExplicitlyApprovedHook() public {
        address hook = makeAddr("hook");
        locker.setApprovedHook(hook, true);
        uint256 hookedId = positionManager.mintPosition(alice, _poolKey(hook), LIQUIDITY, address(0));
        vm.prank(alice);
        positionManager.approve(address(locker), hookedId);

        vm.prank(alice);
        uint256 id = locker.lock{value: FEE}(hookedId, uint64(block.timestamp + 30 days), alice);
        assertEq(locker.getLock(id).hooks, hook);
        assertEq(positionManager.ownerOf(hookedId), address(locker));
    }

    function test_hookPolicyIsOwnerControlled() public {
        vm.prank(alice);
        vm.expectRevert();
        locker.setApprovedHook(makeAddr("hook"), true);
    }

    function test_unsolicitedSafeTransferIsRejected() public {
        vm.prank(alice);
        vm.expectRevert("locker: unexpected nft");
        positionManager.safeTransferFrom(alice, address(locker), tokenId);
        assertEq(positionManager.ownerOf(tokenId), alice);
    }

    function test_collectFeesUsesFixedActionsAndPreservesLiquidity() public {
        uint256 id = _lock();
        ArchV4PositionLocker.Lock memory created = locker.getLock(id);
        MockERC20(created.currency0).mint(address(positionManager), 12e18);
        MockERC20(created.currency1).mint(address(positionManager), 34e18);
        positionManager.setFees(tokenId, 12e18, 34e18);
        bytes memory hookData = hex"aabbcc";

        vm.prank(alice);
        locker.collectFees(id, bob, hookData);

        assertEq(MockERC20(created.currency0).balanceOf(bob), 12e18);
        assertEq(MockERC20(created.currency1).balanceOf(bob), 34e18);
        assertEq(positionManager.getPositionLiquidity(tokenId), LIQUIDITY);
        assertEq(positionManager.ownerOf(tokenId), address(locker));
        assertEq(positionManager.lastHookDataHash(), keccak256(hookData));
    }

    function test_collectFeesRejectsPrincipalMutationAndRollsBack() public {
        uint256 id = _lock();
        positionManager.setMutatePrincipalOnCollect(true);

        vm.prank(alice);
        vm.expectRevert("locker: principal changed");
        locker.collectFees(id, bob, "");
        assertEq(positionManager.getPositionLiquidity(tokenId), LIQUIDITY);
    }

    function test_collectFeesOnlyLockOwner() public {
        uint256 id = _lock();
        vm.prank(bob);
        vm.expectRevert("locker: not lock owner");
        locker.collectFees(id, bob, "");
    }

    function test_collectFeesRejectsZeroRecipient() public {
        uint256 id = _lock();
        vm.prank(alice);
        vm.expectRevert("locker: zero recipient");
        locker.collectFees(id, address(0), "");
    }

    function test_withdrawBeforeUnlockReverts() public {
        uint256 id = _lock();
        vm.prank(alice);
        vm.expectRevert("locker: still locked");
        locker.withdraw(id);
    }

    function test_withdrawAfterUnlockReturnsPosition() public {
        uint256 id = _lock();
        vm.warp(block.timestamp + 30 days);
        vm.prank(alice);
        locker.withdraw(id);
        assertEq(positionManager.ownerOf(tokenId), alice);
    }

    function test_withdrawOnlyLockOwnerAndOnlyOnce() public {
        uint256 id = _lock();
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob);
        vm.expectRevert("locker: not lock owner");
        locker.withdraw(id);

        vm.startPrank(alice);
        locker.withdraw(id);
        vm.expectRevert("locker: already withdrawn");
        locker.withdraw(id);
        vm.stopPrank();
    }

    function test_relockCanOnlyExtend() public {
        uint256 id = _lock();
        uint64 current = locker.getLock(id).unlockTime;
        vm.prank(alice);
        vm.expectRevert("locker: can only extend");
        locker.relock(id, current);

        vm.prank(alice);
        locker.relock(id, current + 1 days);
        assertEq(locker.getLock(id).unlockTime, current + 1 days);
    }

    function test_transferLockOwnershipMovesUserAuthority() public {
        uint256 id = _lock();
        vm.prank(alice);
        locker.transferLockOwnership(id, bob);
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob);
        locker.withdraw(id);
        assertEq(positionManager.ownerOf(tokenId), bob);
    }

    function test_feeExemptPaysNoFee() public {
        locker.setFeeExempt(alice, true);
        vm.prank(alice);
        locker.lock(tokenId, uint64(block.timestamp + 30 days), alice);
        assertEq(address(treasury).balance, 0);
    }

    function test_ownerCannotWithdrawUserPosition() public {
        uint256 id = _lock();
        vm.expectRevert("locker: not lock owner");
        locker.withdraw(id);
    }
}
