// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ArchLiquidityLocker} from "../src/ArchLiquidityLocker.sol";
import {IUniswapV2Factory, IUniswapV2Pair} from "../src/interfaces/IUniswapV2.sol";
import {IUniswapV4PositionManager, PoolKey} from "../src/interfaces/IUniswapV4.sol";

interface IRobinhoodV2RouterState {
    function factory() external view returns (address);
    function WETH() external view returns (address);
}

interface IRobinhoodV4StateView {
    function getSlot0(bytes32 poolId)
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
}

/// @dev Opt-in checks against the current Robinhood Chain mainnet liquidity
///      deployments. Run with RH_MAINNET_RPC_URL set to an archive-capable RPC.
contract RobinhoodLiquidityForkTest is Test {
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;

    address internal constant V2_FACTORY = 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f;
    address internal constant V2_ROUTER = 0x89e5DB8B5aA49aA85AC63f691524311AEB649eba;
    address internal constant V2_WETH_USDG_PAIR = 0x8803c117ccae7B5146297876c2A25DF135141C4d;

    address internal constant V4_POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant V4_POSITION_MANAGER = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;
    address internal constant V4_QUOTER = 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94;
    address internal constant V4_STATE_VIEW = 0xF3334192D15450CdD385c8B70e03f9A6bD9E673b;
    address internal constant V4_UNIVERSAL_ROUTER = 0x8876789976dEcBfCbBbe364623C63652db8C0904;

    bool internal forkEnabled;

    function setUp() public {
        string memory rpc = vm.envOr("RH_MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forkEnabled = true;
    }

    function test_v2FactoryRouterAndLivePair() public view {
        if (!forkEnabled) return;

        assertGt(V2_FACTORY.code.length, 0);
        assertGt(V2_ROUTER.code.length, 0);
        assertEq(IRobinhoodV2RouterState(V2_ROUTER).factory(), V2_FACTORY);
        assertEq(IRobinhoodV2RouterState(V2_ROUTER).WETH(), WETH);
        assertGt(IUniswapV2Factory(V2_FACTORY).allPairsLength(), 29_000);

        address pair = IUniswapV2Factory(V2_FACTORY).getPair(WETH, USDG);
        assertEq(pair, V2_WETH_USDG_PAIR);
        assertEq(IUniswapV2Pair(pair).factory(), V2_FACTORY);
        assertEq(IUniswapV2Pair(pair).token0(), WETH);
        assertEq(IUniswapV2Pair(pair).token1(), USDG);
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pair).getReserves();
        assertGt(reserve0, 0);
        assertGt(reserve1, 0);
        assertGt(IUniswapV2Pair(pair).totalSupply(), 0);
    }

    function test_v2LockerAcceptsTheCanonicalPair() public {
        if (!forkEnabled) return;

        ArchLiquidityLocker locker =
            new ArchLiquidityLocker(0, payable(address(0xBEEF)), IUniswapV2Factory(V2_FACTORY), address(this));
        deal(V2_WETH_USDG_PAIR, address(this), 1e12);
        IERC20(V2_WETH_USDG_PAIR).approve(address(locker), 1e12);

        uint256 lockId = locker.lock(IERC20(V2_WETH_USDG_PAIR), 1e12, uint64(block.timestamp + 30 days), address(this));

        assertEq(locker.getLock(lockId).token, V2_WETH_USDG_PAIR);
        assertEq(locker.getLock(lockId).amount, 1e12);
        assertEq(IERC20(V2_WETH_USDG_PAIR).balanceOf(address(locker)), 1e12);
    }

    function test_v4DeploymentAndLivePositionState() public view {
        if (!forkEnabled) return;

        assertGt(V4_POOL_MANAGER.code.length, 0);
        assertGt(V4_POSITION_MANAGER.code.length, 0);
        assertGt(V4_QUOTER.code.length, 0);
        assertGt(V4_STATE_VIEW.code.length, 0);
        assertGt(V4_UNIVERSAL_ROUTER.code.length, 0);

        IUniswapV4PositionManager manager = IUniswapV4PositionManager(V4_POSITION_MANAGER);
        assertEq(manager.poolManager(), V4_POOL_MANAGER);
        assertGt(manager.nextTokenId(), 0);

        (uint256 tokenId, PoolKey memory key, uint128 liquidity) = _latestLivePosition(manager);
        assertNotEq(manager.ownerOf(tokenId), address(0));
        assertNotEq(key.currency0, key.currency1);
        assertGt(liquidity, 0);

        bytes32 poolId = keccak256(abi.encode(key));
        (uint160 sqrtPriceX96,,,) = IRobinhoodV4StateView(V4_STATE_VIEW).getSlot0(poolId);
        assertGt(sqrtPriceX96, 0);
    }

    function _latestLivePosition(IUniswapV4PositionManager manager)
        internal
        view
        returns (uint256 tokenId, PoolKey memory key, uint128 liquidity)
    {
        uint256 nextId = manager.nextTokenId();
        uint256 attempts = nextId > 64 ? 64 : nextId;

        for (uint256 offset = 1; offset <= attempts; ++offset) {
            uint256 candidate = nextId - offset;
            try manager.ownerOf(candidate) returns (address currentOwner) {
                if (currentOwner == address(0)) continue;
                try manager.getPositionLiquidity(candidate) returns (uint128 candidateLiquidity) {
                    if (candidateLiquidity == 0) continue;
                    (PoolKey memory candidateKey,) = manager.getPoolAndPositionInfo(candidate);
                    return (candidate, candidateKey, candidateLiquidity);
                } catch {}
            } catch {}
        }

        revert("fork: no live V4 position near head");
    }
}
