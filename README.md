# ArchLiquid Lockers

Time-locked custody contracts for Uniswap V2 LP tokens and Uniswap V3/V4
position NFTs.

> **Status:** Robinhood Chain testnet release. These contracts have not received
> an external security audit and must not be treated as production-mainnet
> infrastructure.

## Robinhood Chain testnet

| Position family | Locker | Canonical dependency |
|---|---|---|
| Uniswap V2 | [`0xb92D…8Def`](https://explorer.testnet.chain.robinhood.com/address/0xb92D2c218bBb51C0F21fc12a6141596EafD98Def) | Factory [`0x3d51…1446`](https://explorer.testnet.chain.robinhood.com/address/0x3d51588C41586Bc391A989156fBE6a7ceEd51446) |
| Uniswap V3 | [`0x39EE…e184`](https://explorer.testnet.chain.robinhood.com/address/0x39EE9827730ECd96d62B081f86A18578455ae184) | PositionManager [`0xcA3a…5979`](https://explorer.testnet.chain.robinhood.com/address/0xcA3aD15c6A3c978FD7471bd35cf592c21c995979) |
| Uniswap V4 | [`0x8A1b…2b98`](https://explorer.testnet.chain.robinhood.com/address/0x8A1bC51e25b8799a5da57ff55f0262A405Ed2b98) | PositionManager [`0x58da…fA7`](https://explorer.testnet.chain.robinhood.com/address/0x58daec3116aae6D93017bAAea7749052E8a04fA7) |

The V2 and V4 addresses are bound to signed module release
`robinhood-testnet-amm-2026-08-04-r1`. Applications should still verify the
connected chain, deployed bytecode, and immutable manager or factory before
enabling a transaction.

## Contracts

| Contract | Position type | Canonical-deployment control | Operations while locked |
|---|---|---|---|
| [`ArchLiquidityLocker`](src/ArchLiquidityLocker.sol) | Uniswap V2 ERC-20 LP token | Immutable V2 factory; the pair must resolve back through `factory.getPair(token0, token1)` | Extend the unlock time or transfer lock ownership |
| [`ArchV3PositionLocker`](src/ArchV3PositionLocker.sol) | Uniswap V3 position NFT | The manager is supplied per lock; integrations must restrict it to reviewed deployments | Collect accrued fees, extend the unlock time, or transfer lock ownership |
| [`ArchV4PositionLocker`](src/ArchV4PositionLocker.sol) | Uniswap V4 position NFT | Immutable PositionManager and its immutable PoolManager; hooked pools require explicit approval | Collect accrued fees without reducing liquidity, extend the unlock time, or transfer lock ownership |

Every locker enforces a 30-day minimum initial duration. A lock may be extended
but never shortened. The contract owner cannot withdraw a user's position or
change the immutable creation fee and treasury.

## Security model

The lock owner, protocol administrator, and upstream Uniswap deployment have
different powers:

```text
position owner ── approves and creates lock ──> locker custody
       │                                         │
       │                                         ├── withdraw only after unlock
       ├── extend unlock time                    ├── V3/V4 fee collection
       └── transfer lock ownership               └── no administrator withdrawal

administrator ── fee exemptions / V4 hook approvals only
```

The guarantees are deliberately narrow:

- the current lock owner is the only address that can withdraw, extend, or
  transfer a lock;
- withdrawal fails until the recorded unlock time and succeeds only once;
- administrator privileges do not include a rescue path for locked assets;
- non-exempt callers must send exactly `FEE`, while exempt callers must send
  zero; and
- fees are forwarded immediately to the immutable `TREASURY`.

## Uniswap V2: canonical pair validation

V2 LP positions are ERC-20 tokens, so accepting an arbitrary token would let a
look-alike asset be presented as an official pool. The V2 locker pins one
factory in its constructor and verifies all three identity links before it
accepts a deposit:

```solidity
pair.factory() == address(FACTORY)
FACTORY.getPair(pair.token0(), pair.token1()) == address(pair)
pair.token0() != pair.token1()
```

Deploy the locker with a reviewed factory:

```solidity
ArchLiquidityLocker v2Locker = new ArchLiquidityLocker(
    0.02 ether,
    payable(treasury),
    IUniswapV2Factory(canonicalFactory),
    owner
);
```

Then approve and lock the LP balance:

```solidity
IERC20(pair).approve(address(v2Locker), amount);

uint256 lockId = v2Locker.lock{value: v2Locker.FEE()}(
    IERC20(pair),
    amount,
    uint64(block.timestamp + 180 days),
    lockOwner
);
```

The amount recorded by the lock is the balance actually received, not a
caller-provided accounting value.

## Uniswap V3 positions

The V3 locker holds the position NFT while leaving fee collection available to
the lock owner:

```solidity
INonfungiblePositionManager manager =
    INonfungiblePositionManager(reviewedPositionManager);

manager.approve(address(v3Locker), tokenId);
uint256 lockId = v3Locker.lock{value: v3Locker.FEE()}(
    manager,
    tokenId,
    uint64(block.timestamp + 180 days),
    lockOwner
);

v3Locker.collectFees(lockId, feeRecipient);
```

`collectFees` calls the V3 manager's `collect` function with maximum
`amount0Max` and `amount1Max`. It does not call
`decreaseLiquidity`. Because the manager is supplied by the caller, a public
application must allow only reviewed PositionManager deployments.

## Uniswap V4 positions

V4 fee collection is not the V3 `collect` flow. The dedicated locker builds a
fixed two-action request:

1. `DECREASE_LIQUIDITY` with a liquidity delta of zero; and
2. `TAKE_PAIR` to send the accrued currencies to the selected recipient.

The locker compares `getPositionLiquidity(tokenId)` before and after the
request and reverts the transaction if principal changed.

```solidity
IUniswapV4PositionManager manager =
    IUniswapV4PositionManager(reviewedPositionManager);

ArchV4PositionLocker v4Locker = new ArchV4PositionLocker(
    0.02 ether,
    payable(treasury),
    manager,
    owner
);

manager.approve(address(v4Locker), tokenId);
uint256 lockId = v4Locker.lock{value: v4Locker.FEE()}(
    tokenId,
    uint64(block.timestamp + 180 days),
    lockOwner
);

v4Locker.collectFees(lockId, feeRecipient, hookData);
```

Hookless pools are accepted by default. A position whose `PoolKey.hooks` is
nonzero is rejected unless the contract owner has explicitly enabled that
hook. Transferring a V4 position clears any existing PositionManager
subscriber; the lock records the removed subscriber address for visibility but
does not restore it automatically.

Before integrating another deployment, confirm the exact PositionManager
bytecode and PoolManager association for the target network, review every
approved hook, and run the fork suite against the intended chain.

## Lock lifecycle

```solidity
// Read the authoritative lock record.
ArchLiquidityLocker.Lock memory position = v2Locker.getLock(lockId);

// Time can move only forward.
v2Locker.relock(lockId, uint64(block.timestamp + 365 days));

// User authority can be reassigned before maturity.
v2Locker.transferLockOwnership(lockId, newOwner);

// Only the current owner can withdraw after the recorded time.
v2Locker.withdraw(lockId);
```

## Administrative surface

The OpenZeppelin `Ownable2Step` owner may:

- mark an address as a trusted factory with `setFactory`;
- set or clear creation-fee exemptions; and
- approve or revoke a nonzero V4 hook on the V4 locker.

A trusted factory may set fee exemptions for its child contracts. These roles
cannot replace the treasury, raise the fee, shorten a lock, replace its user
owner, collect its fees, or withdraw its position.

## Build and test

```bash
git clone --recurse-submodules https://github.com/ArchLiquid/archliquid-lockers.git
cd archliquid-lockers

forge fmt --check
forge test -vv
forge build --sizes
```

The project uses Solidity 0.8.30, Paris EVM, optimizer runs set to 200, and IR
compilation. Exact settings and remappings are in
[`foundry.toml`](foundry.toml).

The local tests cover:

- V2 factory and pair identity checks, including fake-token and foreign-factory
  rejection;
- fee forwarding and exemption behavior;
- minimum duration, early-withdrawal rejection, one-time withdrawal,
  extend-only relocking, and ownership transfer;
- unsolicited V4 NFT transfer rejection;
- hookless, rejected-hook, and explicitly approved-hook paths;
- subscriber removal visibility; and
- fixed V4 fee actions with post-call liquidity and custody invariants.

## Upstream references

- [Uniswap V2 deployment addresses](https://docs.uniswap.org/contracts/v2/reference/smart-contracts/v2-deployments)
- [Uniswap V3 NonfungiblePositionManager](https://docs.uniswap.org/contracts/v3/reference/periphery/NonfungiblePositionManager)
- [Uniswap V4 PositionManager guide](https://docs.uniswap.org/contracts/v4/guides/position-manager)
- [Uniswap V4 hooks](https://docs.uniswap.org/contracts/v4/concepts/hooks)
- [Uniswap V4 deployment addresses](https://docs.uniswap.org/contracts/v4/deployments)
- [Robinhood Chain documentation](https://docs.robinhood.com/crypto/robinhood-chain)

## Dependency pins

| Dependency | Commit |
|---|---|
| ArchLiquid Core | `b1f0bec05bdee32cdcb3dfa74310f2f5476760be` |
| Foundry standard library | `c179529c064588ede54a0661ec3cc98219460d07` |
| OpenZeppelin Contracts | `5fd1781b1454fd1ef8e722282f86f9293cacf256` |

## Related repositories

- [Core](https://github.com/ArchLiquid/archliquid-core)
- [Token](https://github.com/ArchLiquid/archliquid-token)
- [Launchpad](https://github.com/ArchLiquid/archliquid-launchpad)
- [Integration contracts](https://github.com/ArchLiquid/archliquid-contracts)

## Security

Read [SECURITY.md](SECURITY.md) before reporting a vulnerability. Use GitHub's
private vulnerability reporting flow and do not publish exploit details in an
issue.

## License

Copyright (c) 2026 ArchLiquid. This repository is public source, not open
source. No permission to use, copy, modify, compile, deploy, or distribute the
materials is granted without prior written approval. See [LICENSE](LICENSE).
Files marked `LicenseRef-ArchLiquid-Proprietary` are governed by that license.
