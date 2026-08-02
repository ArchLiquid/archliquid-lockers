# ArchLiquid Lockers

Non-custodial time locks for ERC-20 liquidity tokens and Uniswap V3 position
NFTs.

> **Status:** Testnet preview. These contracts have not been audited by an
> external security firm. Review the source and run the test suite before
> interacting with a deployment.

## What is included

| Contract | Asset type | Operations while locked |
|---|---|---|
| [`ArchLiquidityLocker`](src/ArchLiquidityLocker.sol) | Any ERC-20, including fungible LP tokens | Extend the unlock time or transfer lock ownership. |
| [`ArchV3PositionLocker`](src/ArchV3PositionLocker.sol) | Uniswap V3 position-manager NFT | Collect accrued fees, extend the unlock time, or transfer lock ownership. |

Both contracts enforce a minimum initial duration of 30 days. A lock can be
extended but never shortened, and there is no administrator function that can
withdraw locked assets.

## Lifecycle

```text
approve asset ──> create lock ──> inspect getLock(id)
                                      │
                     ┌────────────────┼────────────────┐
                     v                v                v
               extend time     transfer owner   collect V3 fees
                     └────────────────┬────────────────┘
                                      v
                            withdraw after unlock
```

Each locker charges an immutable flat `FEE` forwarded to its immutable
`TREASURY`. Selected protocol factories can waive this creation fee for their
child contracts; fee exemption never grants access to a lock.

## Install and build

```bash
git clone --recurse-submodules https://github.com/ArchLiquid/archliquid-lockers.git
cd archliquid-lockers
forge build
forge test
forge build --sizes
```

The project compiles with Solidity 0.8.30, Paris EVM, optimizer enabled with
200 runs, and IR compilation. Exact settings and remappings are recorded in
[`foundry.toml`](foundry.toml).

## Lock an ERC-20

The caller approves the locker, pays its exact fee, and chooses the address
that owns the lock. The returned identifier is the canonical handle for future
operations.

```solidity
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ArchLiquidityLocker} from "@archliquid/lockers/ArchLiquidityLocker.sol";

uint64 unlockTime = uint64(block.timestamp + 180 days);

IERC20(lpToken).approve(address(locker), amount);
uint256 lockId = locker.lock{value: locker.FEE()}(
    IERC20(lpToken),
    amount,
    unlockTime,
    lockOwner
);

ArchLiquidityLocker.Lock memory position = locker.getLock(lockId);
```

The contract records the balance actually received. This prevents a
fee-on-transfer token from creating a lock record larger than the deposited
balance.

After maturity, the current lock owner withdraws once:

```solidity
locker.withdraw(lockId);
```

Before withdrawal, that owner may extend or transfer the lock:

```solidity
locker.relock(lockId, uint64(block.timestamp + 365 days));
locker.transferLockOwnership(lockId, newOwner);
```

## Lock a Uniswap V3 position

```solidity
import {INonfungiblePositionManager} from
    "@archliquid/core/interfaces/IUniswapV3.sol";
import {ArchV3PositionLocker} from
    "@archliquid/lockers/ArchV3PositionLocker.sol";

INonfungiblePositionManager manager =
    INonfungiblePositionManager(positionManager);

manager.approve(address(v3Locker), tokenId);
uint256 lockId = v3Locker.lock{value: v3Locker.FEE()}(
    manager,
    tokenId,
    uint64(block.timestamp + 180 days),
    lockOwner
);
```

The V3 principal remains in the NFT while the lock owner collects trading
fees directly to a selected recipient:

```solidity
v3Locker.collectFees(lockId, feeRecipient);
```

`collectFees` requests the maximum owed token0 and token1 fees from the
position manager. It does not decrease liquidity or release the NFT.

## Administrative surface

The OpenZeppelin `Ownable2Step` owner can:

- mark an address as a trusted factory with `setFactory`; and
- set or clear a creation-fee exemption with `setFeeExempt`.

A trusted factory can set fee exemption for a child it deploys. Neither role
can change `FEE`, change `TREASURY`, shorten a lock, replace its owner, collect
its fees, or withdraw its asset.

## Important rules

- Non-exempt callers must send exactly `FEE`; exempt callers must send zero.
- `unlockTime` must be at least `block.timestamp + 30 days` when a lock is
  created.
- Only the current lock owner can withdraw, extend, transfer ownership, or—in
  the V3 locker—collect fees.
- Relocking requires a strictly later timestamp.
- A withdrawn lock cannot be reused.
- The V3 locker uses the supplied position manager for ownership and transfer
  checks; applications should use a reviewed manager deployment.

## Dependency pins

| Dependency | Commit |
|---|---|
| ArchLiquid Core | `b1f0bec05bdee32cdcb3dfa74310f2f5476760be` |
| Foundry standard library | `c179529c064588ede54a0661ec3cc98219460d07` |
| OpenZeppelin Contracts | `5fd1781b1454fd1ef8e722282f86f9293cacf256` |

## Tests

The local suite covers ERC-20 fee handling, minimum duration,
fee-on-transfer accounting, withdrawal permissions, early-withdrawal
rejection, extend-only relocking, ownership transfer, and the absence of an
owner withdrawal path. V3 position locking is also exercised by the pinned
Token and Launchpad suites that compose this module.

```bash
forge fmt --check
forge test -vv
forge build --sizes
```

## Related repositories

- [Core](https://github.com/ArchLiquid/archliquid-core)
- [Token](https://github.com/ArchLiquid/archliquid-token)
- [Launchpad](https://github.com/ArchLiquid/archliquid-launchpad)
- [Integration contracts](https://github.com/ArchLiquid/archliquid-contracts)

## Security

Read [SECURITY.md](SECURITY.md) before reporting a vulnerability. Use GitHub's
private vulnerability reporting flow; do not publish exploit details in an
issue.

## License

Copyright (c) 2026 ArchLiquid. This repository is public source, not open
source. No permission to use, copy, modify, compile, deploy, or distribute the
materials is granted without prior written approval. See [LICENSE](LICENSE).
Files marked `LicenseRef-ArchLiquid-Proprietary` are governed by that license.
