# Liquidation service: phase 0

Phase 0 sets up the on-chain side of the liquidation service: solid-backend #2507 and solid-management-portal #299.

The service proposes each liquidation to a **Liquidation Safe**, one per chain, and two owners sign it there. For that to work, each cash core needs its own liquidator whose `settlementTreasury` is that Safe. The liquidators live today pay the treasury EOA `0x6c40…`, so the service refuses them.

After phase 0, this is where the money goes:

| Leg | From → to |
|---|---|
| Repay float | Liquidation Safe → liquidator (one transfer per call, in the batch) |
| Repayment | liquidator → core → core treasury `0x6c40…` (fixed in the core) |
| Seized collateral | core → liquidator → Liquidation Safe (same transaction) |
| Float left over | swept back to the Liquidation Safe at the end of the batch |

So **the float has to be topped up again from `0x6c40…` after each liquidation**. The seized collateral waits in the Safe to be sold, by hand until phase 3.

## Addresses (read from the chain, Dec 21 2026)

| Core | Core | Authority | Who signs role changes |
|---|---|---|---|
| Fuse v2 | `0xa98f2D4b79A465B265F68F745f5048BC369DA999` | `0x058CA721e21492ad72979f9Fb52410f6DA588800` | Safe `0xBA308f2919aa20fbD58fc7406451077fe32F1F29`, at once |
| Base v2 | `0x47A5e832E1178726dd13AdD762774A704878AD98` | `0x306D7a1c938A6fe5464b02982357d745E5464aa2` | Safe `0x5Eb1864D49ba5CeACc79CA861C20FcB922b5Eff3`, at once |
| Base v3 | `0x29F22817537f45244fB78ac48aC50d20E21C2Df6` | `0x38e358f09480C5c946f736219AD5e5CD9cc28C74` | timelock `0x57980e69DF51f6e8f98374A0Cd4f037a122C179D` (48 h); its proposer and executor is the same Safe `0x5Eb1…` |

The scripts read every one of these back from the chain and stop if anything has moved.

## Steps

### 1. Keys (two new EOAs; keep both in Vault, never on a laptop)

- **Proposer** → `LIQUIDATION_PROPOSER_PRIVATE_KEY`. It signs proposals off-chain and is never an owner, so its signature never counts. It needs **no gas and no funds**.
- **Keeper** → `LIQUIDATION_KEEPER_PRIVATE_KEY`. It sends `pokeHealth`, which starts and resets the 24-hour grace clocks. It needs **no role**.
  - Gas: about **0.005 ETH on Base** and **20 FUSE on Fuse**. A poke is one small transaction per loan that crosses 1.0.

Neither may be the deployer `0x3B69…` (which also relays solver transactions) or a spender key.

### 2. The Liquidation Safes (one per chain)

- **Base:** create a 2-of-3 Safe on app.safe.global. **Fuse:** create one on safe.fuse.io.
- Owners are people, not service keys. They must not be the deployer, the treasury EOA or the proposer. The scripts check this.
- Every owner who will press *Execute* needs gas in their own wallet. A batch with a few liquidations costs well under $1 on either chain.
- **Add the proposer as a delegate (a "proposer")** on each Safe:
  - **Base:** Safe{Wallet} → Settings → Setup → Proposers → Add, signed by one owner.
  - **Fuse: still unconfirmed.** It isn't known whether `gateway.safe.fuse.io` accepts a delegate's proposal. Add the proposer the same way on safe.fuse.io, then check it before going on: in step 8, propose the smallest loan and confirm it shows in the queue. If the gateway refuses delegates, Fuse needs another plan before it goes live.

### 3. Deploy the liquidators (one EOA, a little gas)

Do a dry run first (no `--broadcast`), then deploy:

```sh
LIQUIDATION_SAFE=<Fuse Liquidation Safe> forge script \
  script/spend-module/liquidation/DeployLiquidationLiquidators.s.sol \
  --rpc-url fuse --broadcast --account <keystore> --slow -vvv

LIQUIDATION_SAFE=<Base Liquidation Safe> forge script \
  script/spend-module/liquidation/DeployLiquidationLiquidators.s.sol \
  --rpc-url base --broadcast --account <keystore> --slow -vvv
```

- Fuse deploys one liquidator and Base deploys two (v2 and v3). Gas is a few FUSE and under 0.001 ETH.
- Each liquidator is owned by its core's owner and uses the core's authority, so the deployer keeps nothing.
- Writes `deployments/addresses/<Fuse|Base>/LiquidationPhase0.json`. Commit it.
- Verify the contracts as for the original liquidators. Their constructor arguments are (owner, authority, core, Liquidation Safe).
- If the deployer is `0x3B69…`, **pause the solver first** and never `--resume` after a nonce race.

### 4. Build the role batches (no broadcast)

```sh
LIQUIDATION_SAFE=<Fuse Liquidation Safe> forge script script/spend-module/liquidation/LiquidationPhase0Roles.s.sol --rpc-url fuse
LIQUIDATION_SAFE=<Base Liquidation Safe> forge script script/spend-module/liquidation/LiquidationPhase0Roles.s.sol --rpc-url base
```

For each batch, the script:
- simulates it as the signers will run it, executing the v3 part after warping past the 48 hours;
- checks the three facts the service's readiness check reads: the core accepts the liquidator, the Safe may call `liquidate`, and on v3 the Safe may call `sweep`;
- calls `liquidate` from the Safe with no float, to prove it gets past auth and stops at the float check.

It writes three batch files to `deployments/safe-batches/`:

| File | Signed by | When |
|---|---|---|
| `fuse-cash-liquidation-phase0-roles.json` | Fuse owner Safe `0xBA30…` | any time; effective at once |
| `base-cash-liquidation-phase0-roles.json` | Base owner Safe `0x5Eb1…` | any time; Base v2 roles at once, Base v3 roles scheduled |
| `base-cash-v3-liquidation-phase0-roles-execute.json` | Base owner Safe `0x5Eb1…` | **48 h after** the one above executed |

Each core gets these grants on its own authority:
- `setUserRole(liquidator, 4)`
- `setRoleCapability(5, liquidator, liquidate)`
- `setUserRole(Liquidation Safe, 5)`
- on v3 only, also `setRoleCapability(5, liquidator, sweep)`

**Sign the Base batch first.** The 48-hour wait is the longest step. During it, the council Safe can cancel the scheduled v3 change.

The old liquidators and the hot EOAs keep their roles for now. Revoke role 5 from `0x3B69…` (both v2 cores) and `0xA270…` (v3) only once a first liquidation through the Safe has worked.

### 5. Fund the float

Send the repay token to each Liquidation Safe:
- **Fuse:** USDC.e `0xc6Bc407706B7140EE8Eef2f86F9504651b63e7f9`
- **Base:** USDC `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`

A plan needs its repayment plus 0.1% plus $1 per call. The page's Safe card shows the largest liquidatable plan on each chain and warns when the float is smaller. Total debt on Dec 15 was about $7.5k (Fuse v2), $8.1k (Base v2) and $69 (Base v3), so a few thousand per chain covers a typical loan.

The source is the treasury EOA `0x6c40…`, which is also where every repayment lands.

### 6. Backend config (solid-backend `helm/values/prod.yaml`)

Create the Vault entries **before** adding the names: an ExternalSecret with a missing key fails to sync, and the whole secret goes with it.

- `fuseio/solid-backend/admins-service`: `ADMIN_LIQUIDATION_SECRET`
- `fuseio/solid-backend/solver-service`:
  - `ADMIN_LIQUIDATION_SECRET`, the same value as in admins-service
  - `LIQUIDATION_PROPOSER_PRIVATE_KEY`
  - `LIQUIDATION_KEEPER_PRIVATE_KEY`
- optional, `fuseio/solid-backend/notifications-service`: `NOTIFICATIONS_SLACK_LIQUIDATION_WEBHOOK`. Without it, alerts go to the urgent webhook.

Then the following goes in `prod.yaml`.

`admins-service.externalSecret.secretKey`:

```yaml
      - ADMIN_LIQUIDATION_SECRET # the same value in admins-service and solver-service; signs the Liquidations page's TCP calls
```

`solver-service.externalSecret.secretKey`:

```yaml
      - ADMIN_LIQUIDATION_SECRET # the same value in admins-service and solver-service
      - LIQUIDATION_PROPOSER_PRIVATE_KEY # a delegate on both Liquidation Safes; no funds, no gas
      - LIQUIDATION_KEEPER_PRIVATE_KEY # gas only; sends pokeHealth
```

`solver-service.configMap`, replacing the phase 0 comment:

```yaml
    LIQUIDATION_SAFE_FUSE: "<Fuse Liquidation Safe>"
    LIQUIDATION_SAFE_BASE: "<Base Liquidation Safe>"
    LIQUIDATION_LIQUIDATOR_FUSE_V2: "<from deployments/addresses/Fuse/LiquidationPhase0.json>"
    LIQUIDATION_LIQUIDATOR_BASE_V2: "<from deployments/addresses/Base/LiquidationPhase0.json>"
    LIQUIDATION_LIQUIDATOR_BASE_V3: "<from deployments/addresses/Base/LiquidationPhase0.json>"
    LIQUIDATION_ENABLED: "false" # step 8 turns it on
```

Deploy, then open Treasury → Liquidations. Every core should say **"Liquidator ready"**. Until the v3 batch has executed, Base v3 lists what is missing, which is expected.

### 7. Before switching on

Decide whether users are told before their loan is liquidated. User notifications aren't built yet.

Turning the service on starts the keeper, and **the 24-hour grace clock then starts for every loan already under 1.0.**

### 8. Switch on and do a first run

1. Set `LIQUIDATION_ENABLED: "true"` and deploy.
2. On the page, propose the smallest liquidatable loan.
3. Two owners sign it in the Safe app. On safe.fuse.io, expect a warning about a **delegatecall to MultiSendCallOnly 1.5.0** (`0xA83c336B20401Af773B6219BA5027174338D1836`). That is the batch, and it is expected.
4. Execute, then check:
   - the page marks the proposal executed, with what was repaid and seized;
   - the collateral is in the Liquidation Safe;
   - the leftover float came back.
5. Top the float up again from `0x6c40…`.
