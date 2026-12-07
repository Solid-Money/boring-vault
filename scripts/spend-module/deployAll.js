/**
 * Runs the whole spend-module deployment in order, in one process.
 *
 * Each step is idempotent-ish but not transactional: a failure part-way leaves the earlier
 * steps deployed and recorded in deployments/addresses/<Network>/SpendModule.json. Rerun
 * the individual step that failed rather than this script, or the already-deployed
 * contracts will be deployed a second time.
 *
 * Steps 00-06 need the deployer to be the owner/admin. Step 08 hands everything over, and
 * step 07 then verifies the final state. If 07 fails, fix the deployment through the new
 * owner; the earlier steps each assert their own result before the handover runs.
 */

const { execFileSync } = require('child_process')
const { network } = require('hardhat')
const { getConfig } = require('./config')

const STEPS = [
  '00_deploySolidPriceProvider',
  '01_configurePriceFeeds',
  '02_deployCashAuthority',
  '03_deploySolidCashModule',
  '04_deploySolidCashLens',
  '05_configureCashRoles',
  '06_configureCashModule',
  // 08 before 07: 07 checks the post-handover state (configured owner holds the module, the
  // authority and the provider admin roles), so run before 08 it fails whenever the deployer
  // is not config.owner and the handover would never be reached.
  '08_handOverOwnership',
  '07_verifyDeployment',
]

async function main() {
  // Fail before any gas is spent if the config is incomplete.
  const config = getConfig(network.name)
  for (const field of ['owner', 'spender', 'guardian', 'settlementTreasury']) {
    if (!config[field] || /^0x0{40}$/i.test(config[field])) {
      throw new Error(`config.${field} is unset — fill scripts/spend-module/config.js first`)
    }
  }

  console.log(`Deploying the Solid card spend module to ${network.name}.`)
  console.log(`settlementTreasury: ${config.settlementTreasury} (IMMUTABLE once step 03 runs)\n`)

  for (const step of STEPS) {
    // Each step calls process.exit on completion, so run it out of process.
    console.log(`\n>>> ${step}`)
    execFileSync(
      'npx',
      ['hardhat', 'run', `scripts/spend-module/${step}.js`, '--network', network.name],
      { stdio: 'inherit' }
    )
  }

  console.log('\nDone. Handover complete and the post-handover state verified.')
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error)
    process.exit(1)
  })
