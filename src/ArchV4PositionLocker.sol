// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {IUniswapV4PositionManager, PoolKey} from "./interfaces/IUniswapV4.sol";

/// @title ArchV4PositionLocker
/// @notice Time-locks positions from one canonical Uniswap V4 PositionManager.
///         Hookless pools are accepted by default; hooked pools require an
///         explicit hook approval. Fees can be collected while locked through
///         a fixed zero-liquidity decrease followed by TAKE_PAIR, and the call
///         reverts unless the position liquidity is unchanged.
contract ArchV4PositionLocker is Ownable2Step, ReentrancyGuard, IERC721Receiver {
    uint8 private constant DECREASE_LIQUIDITY = 0x01;
    uint8 private constant TAKE_PAIR = 0x11;

    struct Lock {
        uint256 tokenId;
        address owner;
        address currency0;
        address currency1;
        address hooks;
        address removedSubscriber;
        uint64 unlockTime;
        bool withdrawn;
    }

    uint256 public immutable FEE;
    address payable public immutable TREASURY;
    IUniswapV4PositionManager public immutable POSITION_MANAGER;
    address public immutable POOL_MANAGER;
    uint64 public constant MIN_DURATION = 30 days;

    Lock[] private _locks;
    mapping(address => bool) public approvedHooks;
    mapping(address => bool) public feeExempt;
    mapping(address => bool) public isFactory;

    bool private _receiving;
    uint256 private _receivingTokenId;

    event Locked(
        uint256 indexed id,
        uint256 indexed tokenId,
        address indexed owner,
        address currency0,
        address currency1,
        address hooks,
        address removedSubscriber,
        uint64 unlockTime
    );
    event Withdrawn(uint256 indexed id, address indexed to, uint256 indexed tokenId);
    event Relocked(uint256 indexed id, uint64 newUnlockTime);
    event LockOwnershipTransferred(uint256 indexed id, address indexed from, address indexed to);
    event FeesCollected(uint256 indexed id, address indexed to, uint128 preservedLiquidity);
    event HookApprovalSet(address indexed hook, bool approved);
    event FeeExemptSet(address indexed account, bool exempt);
    event FactorySet(address indexed factory, bool enabled);

    constructor(uint256 fee, address payable treasury, IUniswapV4PositionManager positionManager, address initialOwner)
        Ownable(initialOwner)
    {
        require(treasury != address(0), "locker: zero treasury");
        require(
            address(positionManager) != address(0) && address(positionManager).code.length > 0,
            "locker: invalid manager"
        );
        address poolManager = positionManager.poolManager();
        require(poolManager != address(0) && poolManager.code.length > 0, "locker: invalid pool manager");

        FEE = fee;
        TREASURY = treasury;
        POSITION_MANAGER = positionManager;
        POOL_MANAGER = poolManager;
    }

    function lockCount() external view returns (uint256) {
        return _locks.length;
    }

    function getLock(uint256 id) external view returns (Lock memory) {
        return _locks[id];
    }

    function setApprovedHook(address hook, bool approved) external onlyOwner {
        require(hook != address(0), "locker: zero hook");
        approvedHooks[hook] = approved;
        emit HookApprovalSet(hook, approved);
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

    function lock(uint256 tokenId, uint64 unlockTime, address lockOwner)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        require(lockOwner != address(0), "locker: zero owner");
        require(unlockTime >= block.timestamp + MIN_DURATION, "locker: below min duration");

        (PoolKey memory key,) = POSITION_MANAGER.getPoolAndPositionInfo(tokenId);
        require(key.currency0 != key.currency1, "locker: invalid pool");
        require(key.hooks == address(0) || approvedHooks[key.hooks], "locker: hook not approved");
        _collectFee();

        address previousSubscriber = POSITION_MANAGER.subscriber(tokenId);
        _receiving = true;
        _receivingTokenId = tokenId;
        POSITION_MANAGER.safeTransferFrom(msg.sender, address(this), tokenId);
        _receiving = false;
        require(POSITION_MANAGER.ownerOf(tokenId) == address(this), "locker: not received");
        require(POSITION_MANAGER.subscriber(tokenId) == address(0), "locker: subscriber remains");

        id = _locks.length;
        _locks.push(
            Lock({
                tokenId: tokenId,
                owner: lockOwner,
                currency0: key.currency0,
                currency1: key.currency1,
                hooks: key.hooks,
                removedSubscriber: previousSubscriber,
                unlockTime: unlockTime,
                withdrawn: false
            })
        );
        emit Locked(id, tokenId, lockOwner, key.currency0, key.currency1, key.hooks, previousSubscriber, unlockTime);
    }

    function withdraw(uint256 id) external nonReentrant {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner, "locker: not lock owner");
        require(!l.withdrawn, "locker: already withdrawn");
        require(block.timestamp >= l.unlockTime, "locker: still locked");

        l.withdrawn = true;
        POSITION_MANAGER.safeTransferFrom(address(this), l.owner, l.tokenId);
        emit Withdrawn(id, l.owner, l.tokenId);
    }

    /// @notice Collects accrued fees without reducing principal. `hookData` is
    ///         passed only to the pool's hook callback; the action sequence and
    ///         zero-liquidity amount cannot be changed by the caller.
    function collectFees(uint256 id, address recipient, bytes calldata hookData) external nonReentrant {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner, "locker: not lock owner");
        require(!l.withdrawn, "locker: already withdrawn");
        require(recipient != address(0), "locker: zero recipient");

        uint128 liquidityBefore = POSITION_MANAGER.getPositionLiquidity(l.tokenId);
        bytes memory actions = abi.encodePacked(DECREASE_LIQUIDITY, TAKE_PAIR);
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(l.tokenId, uint256(0), uint128(0), uint128(0), hookData);
        params[1] = abi.encode(l.currency0, l.currency1, recipient);

        POSITION_MANAGER.modifyLiquidities(abi.encode(actions, params), block.timestamp);

        uint128 liquidityAfter = POSITION_MANAGER.getPositionLiquidity(l.tokenId);
        require(liquidityAfter == liquidityBefore, "locker: principal changed");
        require(POSITION_MANAGER.ownerOf(l.tokenId) == address(this), "locker: position escaped");
        emit FeesCollected(id, recipient, liquidityAfter);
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

    function onERC721Received(address operator, address, uint256 tokenId, bytes calldata)
        external
        view
        returns (bytes4)
    {
        require(msg.sender == address(POSITION_MANAGER), "locker: wrong manager");
        require(_receiving && operator == address(this) && tokenId == _receivingTokenId, "locker: unexpected nft");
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
