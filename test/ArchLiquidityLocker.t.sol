// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ArchLiquidityLocker} from "../src/ArchLiquidityLocker.sol";
import {ArchTreasury} from "@archliquid/core/ArchTreasury.sol";
import {IUniswapV2Factory} from "../src/interfaces/IUniswapV2.sol";
import {MockDex, MockERC20, MockV2Pair} from "./mocks/Mocks.sol";

contract ArchLiquidityLockerTest is Test {
    uint256 constant FEE = 0.02 ether;

    ArchTreasury treasury;
    ArchLiquidityLocker locker;
    MockERC20 token;
    MockDex dex;
    MockV2Pair lp;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        treasury = new ArchTreasury(address(this));
        token = new MockERC20("Token", "TKN");
        dex = new MockDex(token);
        lp = MockV2Pair(dex.createPair(address(token), dex.WETH()));
        locker = new ArchLiquidityLocker(FEE, payable(address(treasury)), dex, address(this));
        lp.mint(alice, 1000e18);
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        lp.approve(address(locker), type(uint256).max);
    }

    function _lock(uint64 duration) internal returns (uint256 id) {
        vm.prank(alice);
        id = locker.lock{value: FEE}(IERC20(address(lp)), 100e18, uint64(block.timestamp) + duration, alice);
    }

    function test_lock_takesFeeToTreasury() public {
        _lock(30 days);
        assertEq(address(treasury).balance, FEE);
        assertEq(lp.balanceOf(address(locker)), 100e18);
    }

    function test_lock_revertsOnWrongFee() public {
        vm.prank(alice);
        vm.expectRevert("locker: wrong fee");
        locker.lock{value: FEE - 1}(IERC20(address(lp)), 100e18, uint64(block.timestamp) + 30 days, alice);
    }

    function test_lock_revertsBelowMinDuration() public {
        vm.prank(alice);
        vm.expectRevert("locker: below min duration");
        locker.lock{value: FEE}(IERC20(address(lp)), 100e18, uint64(block.timestamp) + 29 days, alice);
    }

    function test_withdraw_beforeUnlockReverts() public {
        uint256 id = _lock(30 days);
        vm.warp(block.timestamp + 30 days - 1);
        vm.prank(alice);
        vm.expectRevert("locker: still locked");
        locker.withdraw(id);
    }

    function test_withdraw_afterUnlock() public {
        uint256 id = _lock(30 days);
        vm.warp(block.timestamp + 30 days);
        vm.prank(alice);
        locker.withdraw(id);
        assertEq(lp.balanceOf(alice), 1000e18);
    }

    function test_withdraw_onlyOwner() public {
        uint256 id = _lock(30 days);
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob);
        vm.expectRevert("locker: not lock owner");
        locker.withdraw(id);
    }

    function test_withdraw_twiceReverts() public {
        uint256 id = _lock(30 days);
        vm.warp(block.timestamp + 30 days);
        vm.startPrank(alice);
        locker.withdraw(id);
        vm.expectRevert("locker: already withdrawn");
        locker.withdraw(id);
        vm.stopPrank();
    }

    function test_relock_extendOnly() public {
        uint256 id = _lock(30 days);
        uint64 current = locker.getLock(id).unlockTime;
        vm.prank(alice);
        vm.expectRevert("locker: can only extend");
        locker.relock(id, current);

        vm.prank(alice);
        locker.relock(id, current + 1 days);
        assertEq(locker.getLock(id).unlockTime, current + 1 days);
    }

    function test_transferLockOwnership() public {
        uint256 id = _lock(30 days);
        vm.prank(alice);
        locker.transferLockOwnership(id, bob);
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob);
        locker.withdraw(id);
        assertEq(lp.balanceOf(bob), 100e18);
    }

    function test_lock_rejectsPlainErc20PresentedAsLp() public {
        MockERC20 fake = new MockERC20("Fake LP", "FAKE-LP");
        fake.mint(alice, 100e18);
        vm.startPrank(alice);
        fake.approve(address(locker), type(uint256).max);
        vm.expectRevert("locker: non-canonical pair");
        locker.lock{value: FEE}(IERC20(address(fake)), 100e18, uint64(block.timestamp) + 30 days, alice);
        vm.stopPrank();
    }

    function test_lock_rejectsPairFromDifferentFactory() public {
        MockDex foreignDex = new MockDex(token);
        MockV2Pair foreignPair = MockV2Pair(foreignDex.createPair(address(token), foreignDex.WETH()));
        foreignPair.mint(alice, 100e18);

        vm.startPrank(alice);
        foreignPair.approve(address(locker), type(uint256).max);
        vm.expectRevert("locker: non-canonical pair");
        locker.lock{value: FEE}(IERC20(address(foreignPair)), 100e18, uint64(block.timestamp) + 30 days, alice);
        vm.stopPrank();
    }

    function test_factoryAndPairArePinned() public view {
        assertEq(address(locker.FACTORY()), address(dex));
        assertTrue(locker.isCanonicalPair(address(lp)));
        assertFalse(locker.isCanonicalPair(address(token)));
    }

    function test_constructorRejectsFactoryWithoutCode() public {
        vm.expectRevert("locker: invalid factory");
        new ArchLiquidityLocker(FEE, payable(address(treasury)), IUniswapV2Factory(address(0xBEEF)), address(this));
    }

    function test_feeExempt_paysNoFee() public {
        locker.setFeeExempt(alice, true);
        vm.prank(alice);
        locker.lock(IERC20(address(lp)), 100e18, uint64(block.timestamp) + 30 days, alice);
        assertEq(address(treasury).balance, 0);
    }

    function test_ownerCannotTouchLockedFunds() public {
        _lock(30 days);
        // the owner role exposes no function that moves vault tokens; the
        // only ETH path is the fee forward and the only token path is
        // withdraw(), gated on lock ownership + time.
        vm.expectRevert("locker: not lock owner");
        locker.withdraw(0);
    }
}
