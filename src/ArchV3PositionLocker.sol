// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {INonfungiblePositionManager} from "@archliquid/core/interfaces/IUniswapV3.sol";

/// @title ArchV3PositionLocker
/// @notice Time-locked vaults for Uniswap V3 liquidity, which is held as an
///         ERC-721 position (NonfungiblePositionManager) rather than a fungible
///         LP token. The core guarantee mirrors the V2 locker: once locked, a
///         position cannot be withdrawn before its unlock time, and there is no
///         admin path to it. While locked, the lock owner may still collect the
///         position's accrued trading fees (principal stays locked). Extend-only
///         relock; ownership transfer supported.
contract ArchV3PositionLocker is Ownable2Step, ReentrancyGuard, IERC721Receiver {
    struct Lock {
        address manager; // the NonfungiblePositionManager
        uint256 tokenId; // the position NFT id
        address owner;
        uint64 unlockTime;
        bool withdrawn;
    }

    uint256 public immutable FEE;
    address payable public immutable TREASURY;
    uint64 public constant MIN_DURATION = 30 days;

    Lock[] private _locks;
    /// @dev Protocol factories (launchpad presales, token factory) lock inside
    ///      flows that already charged a fee.
    mapping(address => bool) public feeExempt;
    /// @dev Trusted factories may exempt the children they deploy.
    mapping(address => bool) public isFactory;

    event Locked(
        uint256 indexed id, address indexed manager, uint256 indexed tokenId, address owner, uint64 unlockTime
    );
    event Withdrawn(uint256 indexed id, address indexed to, uint256 tokenId);
    event Relocked(uint256 indexed id, uint64 newUnlockTime);
    event LockOwnershipTransferred(uint256 indexed id, address indexed from, address indexed to);
    event FeesCollected(uint256 indexed id, address indexed to);
    event FeeExemptSet(address indexed account, bool exempt);
    event FactorySet(address indexed factory, bool enabled);

    constructor(uint256 fee, address payable treasury, address initialOwner) Ownable(initialOwner) {
        require(treasury != address(0), "locker: zero treasury");
        FEE = fee;
        TREASURY = treasury;
    }

    function lockCount() external view returns (uint256) {
        return _locks.length;
    }

    function getLock(uint256 id) external view returns (Lock memory) {
        return _locks[id];
    }

    function setFactory(address factory, bool enabled) external onlyOwner {
        isFactory[factory] = enabled;
        emit FactorySet(factory, enabled);
    }

    function setFeeExempt(address account, bool exempt) external {
        require(msg.sender == owner() || isFactory[msg.sender], "locker: not authorized");
        feeExempt[account] = exempt;
        emit FeeExemptSet(account, exempt);
    }

    /// @notice Lock a V3 position NFT until `unlockTime`. The caller must have
    ///         approved this contract for `tokenId` on the manager.
    function lock(INonfungiblePositionManager manager, uint256 tokenId, uint64 unlockTime, address lockOwner)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        require(lockOwner != address(0), "locker: zero owner");
        require(unlockTime >= block.timestamp + MIN_DURATION, "locker: below min duration");
        _collectFee();

        manager.transferFrom(msg.sender, address(this), tokenId);
        require(manager.ownerOf(tokenId) == address(this), "locker: not received");

        id = _locks.length;
        _locks.push(
            Lock({
                manager: address(manager), tokenId: tokenId, owner: lockOwner, unlockTime: unlockTime, withdrawn: false
            })
        );
        emit Locked(id, address(manager), tokenId, lockOwner, unlockTime);
    }

    /// @notice Withdraw a matured position. Only the lock owner, after unlock.
    function withdraw(uint256 id) external nonReentrant {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner, "locker: not lock owner");
        require(!l.withdrawn, "locker: already withdrawn");
        require(block.timestamp >= l.unlockTime, "locker: still locked");

        l.withdrawn = true;
        INonfungiblePositionManager(l.manager).safeTransferFrom(address(this), l.owner, l.tokenId);
        emit Withdrawn(id, l.owner, l.tokenId);
    }

    /// @notice Collect the position's accrued trading fees while it stays locked.
    function collectFees(uint256 id, address recipient) external nonReentrant {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner, "locker: not lock owner");
        require(!l.withdrawn, "locker: already withdrawn");
        require(recipient != address(0), "locker: zero recipient");

        INonfungiblePositionManager(l.manager)
            .collect(
                INonfungiblePositionManager.CollectParams({
                tokenId: l.tokenId, recipient: recipient, amount0Max: type(uint128).max, amount1Max: type(uint128).max
            })
            );
        emit FeesCollected(id, recipient);
    }

    function relock(uint256 id, uint64 newUnlockTime) external {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner, "locker: not lock owner");
        require(!l.withdrawn, "locker: already withdrawn");
        require(newUnlockTime > l.unlockTime, "locker: can only extend");

        l.unlockTime = newUnlockTime;
        emit Relocked(id, newUnlockTime);
    }

    function transferLockOwnership(uint256 id, address newOwner) external {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner, "locker: not lock owner");
        require(!l.withdrawn, "locker: already withdrawn");
        require(newOwner != address(0), "locker: zero owner");

        l.owner = newOwner;
        emit LockOwnershipTransferred(id, msg.sender, newOwner);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }

    function _collectFee() private {
        if (feeExempt[msg.sender]) {
            require(msg.value == 0, "locker: exempt sends no fee");
            return;
        }
        require(msg.value == FEE, "locker: wrong fee");
        (bool ok,) = TREASURY.call{value: msg.value}("");
        require(ok, "locker: fee transfer failed");
    }
}
