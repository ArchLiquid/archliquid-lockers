// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

/// @dev ABI-compatible representation of Uniswap V4's PoolKey. Currency is a
///      user-defined value type over address, so it is represented as address
///      at the ABI boundary.
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

/// @dev Minimal PositionManager surface used by the locker and indexer. The
///      packed PositionInfo value is deliberately opaque: pool identity and
///      liquidity are obtained through the manager's public views.
interface IUniswapV4PositionManager {
    function poolManager() external view returns (address);
    function ownerOf(uint256 tokenId) external view returns (address);
    function subscriber(uint256 tokenId) external view returns (address);
    function approve(address operator, uint256 tokenId) external;
    function safeTransferFrom(address from, address to, uint256 tokenId) external;
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128 liquidity);
    function getPoolAndPositionInfo(uint256 tokenId)
        external
        view
        returns (PoolKey memory poolKey, uint256 positionInfo);
}
