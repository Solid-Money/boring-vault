---
description: Build and test Solidity contracts using Foundry
allowed-tools: Bash, Read, Glob, Grep
---

Build and run tests for the Boring Vault contracts.

Every command passes `--skip script/POC`: `script/POC/Deploy/DeployAuthorityAndAuthorizeAddress.s.sol` is broken (undeclared `IBoringVault`), and without the skip the compile fails before any test runs.

Commands:
- Build: `forge build --skip script/POC`
- Test all: `forge test --skip script/POC`
- Test verbose: `forge test --skip script/POC -vvv`
- Test specific file: `forge test --skip script/POC --match-path test/<file>.t.sol`
- Test specific function: `forge test --skip script/POC --match-test <testName>`
- Gas report: `forge test --skip script/POC --gas-report`

If tests fail, analyze the error output and report:
1. Which test(s) failed
2. The revert reason or assertion failure
3. Suggested fix

If the user specifies a target, run only the relevant tests. Otherwise, run the full suite.

Target (optional): $ARGUMENTS
