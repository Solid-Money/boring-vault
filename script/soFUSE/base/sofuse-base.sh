#!/usr/bin/env bash
# soFUSE on Base: decoder, deploy, handover, Safe batches and checks.
#
#   bash script/soFUSE/base/sofuse-base.sh predict                      decoder address for this build (both chains)
#   bash script/soFUSE/base/sofuse-base.sh decoder fuse|base [--broadcast]   CREATE2 decoder deploy
#   bash script/soFUSE/base/sofuse-base.sh deploy  [--broadcast]        Base: the whole stack, roles, Fuse pathway
#   bash script/soFUSE/base/sofuse-base.sh handover [--broadcast]       Base delegate + ownership -> Base Safe
#   bash script/soFUSE/base/sofuse-base.sh batches                      the three Safe batches (needs the roots)
#   bash script/soFUSE/base/sofuse-base.sh check                        read-only checks on both chains
#   bash script/soFUSE/base/sofuse-base.sh ready                        check, plus the gate for the Base batch
#
# check and ready exit non-zero when any check fails. check accepts state the batches have yet to set
# (deployer still owner, Fuse unpeered); ready does not, and also wants the Base rate within
# SOFUSE_RATE_TOLERANCE_BPS (default 2) of the Fuse rate.
#
# Without --broadcast every step is a simulation against live state. Order:
#   predict -> backend decoder address + roots -> decoder fuse/base -> deploy -> check -> handover
#   -> batches -> Safes execute 0x0370, then 0xBA30 -> backend updates the Base rate -> ready
#   -> Safe 0x5Eb1 executes the Base batch right after -> check
#
# `batches` needs the strategist roots the backend builds (solid-backend `scripts/sofuse-base-roots.ts`):
#   SOFUSE_FUSE_ROOT=0x... SOFUSE_BASE_ROOT=0x... bash script/soFUSE/base/sofuse-base.sh batches
#
# Needs PRIVATE_KEY (deployer 0x3B69), FUSE_RPC_URL and BASE_RPC_URL in .env. The deployer also relays
# prod solves: pause flash-solver-service and send nothing else from it during a --broadcast.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$REPO"
# RPC URLs already in the environment win over .env (a fork rehearsal points them at anvil).
PRE_BASE=${BASE_RPC_URL:-}; PRE_FUSE=${FUSE_RPC_URL:-}
set -a; source .env; set +a
BASE_RPC_URL=${PRE_BASE:-$BASE_RPC_URL}; FUSE_RPC_URL=${PRE_FUSE:-$FUSE_RPC_URL}

DIR=script/soFUSE/base
RECORD=${SOFUSE_RECORD:-deployments/addresses/Base/soFUSE.json}
BATCHES=${SOFUSE_BATCHES:-deployments/safe-batches}

BASE_EID=30184; GAS_LIMIT=300000
EP=0x1a44076050125825900e736c501f859c50fE728c
STRATEGIST=0x6f3334EC6355eD6f70100Cd1Cd6736505cd0F9b5
BASE_SAFE=0x5Eb1864D49ba5CeACc79CA861C20FcB922b5Eff3
BASE_FUSE=0x01facC69EC7360640AA5898E852326752801674A
FUSE_SAFE=0xBA308f2919aa20fbD58fc7406451077fe32F1F29
FUSE_DELEGATE_SAFE=0x03709784c96aeaAa9Dd38Df14A23e996681b2C66
FUSE_AUTHORITY=0xA00e9c5002D8904b36DE3a5Ca7f0555e9ACd24B6
FUSE_TELLER=0x4Aa13c96d45FDF14731acEF8F6a2DBf17D6BD53c
FUSE_ACCOUNTANT=0xb29B5F760d38587f7F4C896C458B9EEB5CAd9C0C
FUSE_MANAGER=0xde292D873bacb930c1C626E23D6A8f379f7eFDb4
FUSE_SEND_LIB=0x2762409Baa1804D94D8c0bCFF8400B78Bf915D5B
FUSE_RECEIVE_LIB=0xB12514e226E50844E4655696c92c0c36B8A53141
FUSE_EXECUTOR=0xc905E74BEb8229E258c3C6E5bC0D6Cc54C534688
FUSE_DVN_A=0x795F8325aF292Ff6E58249361d1954893BE15Aff
FUSE_DVN_B=0x809CDE2AfcF8627312E87a6a7bbFFaB3F8F347c7
BASE_SEND_LIB=0xB5320B0B3a13cC860893E2Bd79FCd7e13484Dda2
BASE_RECEIVE_LIB=0xc70AB6f32772f59fBfc23889Caf4Ba3376C84bAf
BASE_EXECUTOR=0x2CCA08ae69E0C44b18a57Ab2A87644234dAebaE4
BASE_DVN_A=0x9e059a54699a285714207b43B055483E78FAac25
BASE_DVN_B=0xcd37CA043f8479064e10635020c65FfC005d36f6
FUSE_EID=30138
SOLVER_SAFE=0xE33934Cc9C0cdDBc54d0d4B77FEDC3167E800E06
RATE_UPDATER=0xBE7cDa9d1F046e90A898d01F686f4176b0d8b33F
DEPLOYER=0x3B694d634981Ace4B64a27c48bffe19f1447779B

die() { echo "STOPPED: $*" >&2; exit 1; }
rec() { python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$RECORD" "$1"; }
mode() { [ "${1:-}" = "--broadcast" ] && echo "--broadcast --slow" || echo ""; }
lower() { echo "$1" | tr 'A-F' 'a-f'; }
same() { [ "$(lower "$1")" = "$(lower "$2")" ]; }

forge_run() {  # forge_run <script> <rpc> [--broadcast]
  local flags; flags=$(mode "${3:-}")
  [ -n "$flags" ] || echo "(simulation: nothing is sent; add --broadcast to send)"
  # shellcheck disable=SC2086
  forge script "$DIR/$1" --rpc-url "$2" --private-key "$PRIVATE_KEY" $flags
}

# write_batch <file> <chainId> <safe> <name> <to> <data> <description> [<to> <data> <description> ...]
write_batch() {
  python3 -I - "$BATCHES/$1" "$@" <<'EOF'
import json, sys, time
path, _, chain, safe, name, *calls = sys.argv[1:]
calls = [calls[i:i + 3] for i in range(0, len(calls), 3)]
batch = {
    "version": "1.0",
    "chainId": chain,
    "createdAt": int(time.time() * 1000),
    "meta": {
        "name": name,
        "description": f"{len(calls)} call(s) from {safe}: " + "; ".join(d for _, _, d in calls),
        "txBuilderVersion": "1.16.5",
    },
    "transactions": [
        {"to": to, "value": "0", "data": data, "contractMethod": None, "contractInputsValues": None}
        for to, data, _ in calls
    ],
}
with open(path, "w") as f:
    json.dump(batch, f, indent=2)
    f.write("\n")
print("wrote", path, f"({len(calls)} calls)")
EOF
}

# ULN config bytes, as SoFuseBaseConfig._uln encodes them (two required DVNs, sorted).
uln_config() {  # uln_config <confirmations> <dvnLow> <dvnHigh>
  cast abi-encode 'f((uint64,uint8,uint8,uint8,address[],address[]))' "($1,2,0,0,[$2,$3],[])"
}
executor_config() { cast abi-encode 'f((uint32,address))' "(10000,$1)"; }

case "${1:-}" in
  predict)
    PREDICT_ONLY=1 forge script $DIR/DeploySoFuseDecoder.s.sol --rpc-url "$BASE_RPC_URL"
    ;;

  decoder)
    case "${2:-}" in fuse) RPC=$FUSE_RPC_URL ;; base) RPC=$BASE_RPC_URL ;; *) die "decoder fuse|base" ;; esac
    forge_run DeploySoFuseDecoder.s.sol "$RPC" "${3:-}"
    ;;

  deploy)
    RATE=$(cast call -r "$FUSE_RPC_URL" $FUSE_ACCOUNTANT 'getRate()(uint256)' | awk '{print $1}')
    echo "Fuse soFUSE rate: $RATE"
    if [ "${2:-}" != "--broadcast" ]; then
      # A simulation writes its record to .dryrun/ (forge may only touch the repo), never the real one.
      mkdir -p .dryrun; export SOFUSE_RECORD=.dryrun/soFUSE-$(date +%s).json
    fi
    SOFUSE_START_RATE=$RATE forge_run DeploySoFuseBase.s.sol "$BASE_RPC_URL" "${2:-}"
    ;;

  handover)
    forge_run HandoverSoFuseBase.s.sol "$BASE_RPC_URL" "${2:-}"
    ;;

  batches)
    FUSE_ROOT=${SOFUSE_FUSE_ROOT:-}; BASE_ROOT=${SOFUSE_BASE_ROOT:-}
    [[ $FUSE_ROOT =~ ^0x[0-9a-fA-F]{64}$ ]] || die "set SOFUSE_FUSE_ROOT (the new Fuse strategist root)"
    [[ $BASE_ROOT =~ ^0x[0-9a-fA-F]{64}$ ]] || die "set SOFUSE_BASE_ROOT (the Base strategist root)"
    AUTH=$(rec RolesAuthority); TELLER=$(rec LayerZeroTeller); MGR=$(rec Manager)
    [ "$(cast code -r "$BASE_RPC_URL" "$TELLER")" != "0x" ] || die "no code at the recorded Base teller $TELLER"
    for a in $AUTH $TELLER $MGR; do
      same "$(cast call -r "$BASE_RPC_URL" $a 'owner()(address)')" $BASE_SAFE || die "$a is not owned by the Base Safe: run handover first"
    done
    same "$(cast call -r "$FUSE_RPC_URL" $EP 'delegates(address)(address)' $FUSE_TELLER)" $FUSE_DELEGATE_SAFE \
      || die "the Fuse teller's LayerZero delegate is no longer $FUSE_DELEGATE_SAFE"
    same "$(cast call -r "$FUSE_RPC_URL" $EP 'getSendLibrary(address,uint32)(address)' $FUSE_TELLER $BASE_EID)" $FUSE_SEND_LIB \
      || die "unexpected Fuse send library"

    # 1. Fuse, from the teller's LayerZero delegate 0x0370: the Fuse side of the Base pathway.
    #    Runs first: until it does, Fuse -> Base runs on LayerZero's dead-DVN default.
    SEND=$(cast calldata 'setConfig(address,address,(uint32,uint32,bytes)[])' $FUSE_TELLER $FUSE_SEND_LIB \
      "[($BASE_EID,2,$(uln_config 5 $FUSE_DVN_A $FUSE_DVN_B)),($BASE_EID,1,$(executor_config $FUSE_EXECUTOR))]")
    RECV=$(cast calldata 'setConfig(address,address,(uint32,uint32,bytes)[])' $FUSE_TELLER $FUSE_RECEIVE_LIB \
      "[($BASE_EID,2,$(uln_config 10 $FUSE_DVN_A $FUSE_DVN_B))]")
    write_batch fuse-sofuse-base-pathway-config.json 122 $FUSE_DELEGATE_SAFE "soFUSE Fuse: Base pathway DVN/executor config" \
      $EP "$SEND" "endpoint.setConfig(soFUSE teller, sendLib, Base ULN 5 conf + executor)" \
      $EP "$RECV" "endpoint.setConfig(soFUSE teller, receiveLib, Base ULN 10 conf)"

    # 2. Fuse, from the owner Safe 0xBA30: peer the Base teller, open share bridging, and the new
    #    strategist root (the Voltage leaves plus the FUSE token bridge to Base).
    write_batch fuse-sofuse-add-base.json 122 $FUSE_SAFE "soFUSE Fuse: peer Base, public bridge, new strategist root" \
      $FUSE_TELLER "$(cast calldata 'addChain(uint32,bool,bool,address,uint128)' $BASE_EID true true "$TELLER" $GAS_LIMIT)" \
        "teller.addChain($BASE_EID,true,true,$TELLER,$GAS_LIMIT)" \
      $FUSE_AUTHORITY "$(cast calldata 'setPublicCapability(address,bytes4,bool)' $FUSE_TELLER 0x05921740 true)" \
        "authority.setPublicCapability(teller,bridge,true)" \
      $FUSE_MANAGER "$(cast calldata 'setManageRoot(address,bytes32)' $STRATEGIST "$FUSE_ROOT")" \
        "manager.setManageRoot(strategist,$FUSE_ROOT)"

    # 3. Base, from the Base Safe 0x5Eb1: the strategist root, then deposits on (Base FUSE only).
    write_batch base-sofuse-root-and-deposits.json 8453 $BASE_SAFE "soFUSE Base: strategist root, deposits on" \
      $MGR "$(cast calldata 'setManageRoot(address,bytes32)' $STRATEGIST "$BASE_ROOT")" \
        "manager.setManageRoot(strategist,$BASE_ROOT)" \
      $TELLER "$(cast calldata 'updateAssetData(address,bool,bool,uint16)' $BASE_FUSE true true 0)" \
        "teller.updateAssetData(FUSE,true,true,0)" \
      $AUTH "$(cast calldata 'setPublicCapability(address,bytes4,bool)' $TELLER 0x0efe6a8b true)" \
        "authority.setPublicCapability(teller,deposit,true)"
    ;;

  check|ready)
    MODE=$1
    AUTH=$(rec RolesAuthority); VAULT=$(rec BoringVault); ACC=$(rec Accountant); TELLER=$(rec LayerZeroTeller)
    MGR=$(rec Manager); QUEUE=$(rec BoringQueue); SOLVER=$(rec BoringSolver)
    B=$BASE_RPC_URL; F=$FUSE_RPC_URL
    TOL=${SOFUSE_RATE_TOLERANCE_BPS:-2}
    # Failures go to a file, so helpers called inside $(...) can record them.
    FAILS=$(mktemp); trap 'rm -f "$FAILS"' EXIT
    fail() { echo "$*" >> "$FAILS"; }
    # One line per result, without cast's "[1e18]" annotations. An error or an empty result is a failure.
    c() {
      local out
      out=$(cast call -r "$@" 2>/dev/null | sed 's/ \[[^]]*\]$//' | paste -sd' ' -) || out=""
      [ -n "$out" ] || { fail "no result: cast call $*"; out=EMPTY; }
      echo "$out"
    }
    # is <got> <want> [label]: label (default ok) when equal, else WRONG and a failure.
    is() { if same "$1" "$2"; then echo "${3:-ok}"; else fail "$1, want $2"; echo "$1 WRONG (want $2)"; fi; }
    # later <got> <want> <what sets it>: ok when equal; otherwise pending under check, a failure under ready.
    later() {
      if same "$1" "$2"; then echo ok
      elif [ "$MODE" = ready ]; then fail "$1, want $2 ($3)"; echo "$1 NOT READY (want $2 after $3)"
      else echo "$1 (pending: $3)"; fi
    }
    # owned <got>: the Base Safe; the deployer only under check (handover pending).
    owned() {
      if same "$1" $BASE_SAFE; then echo "$1 (Base Safe)"
      elif [ "$MODE" = check ] && same "$1" $DEPLOYER; then echo "$1 (deployer: handover pending)"
      else fail "$1, want the Base Safe"; echo "$1 WRONG (want the Base Safe)"; fi
    }
    hascode() { local code; code=$(cast code -r "$1" "$2" 2>/dev/null) || code=""; [ -n "$code" ] && [ "$code" != "0x" ]; }
    cfg() { c "$1" $EP 'getConfig(address,address,uint32,uint32)(bytes)' "$2" "$3" "$4" "$5"; }
    # Decoded, so got and want compare and print as readable tuples.
    ulnd() { cast abi-decode --input 'x((uint64,uint8,uint8,uint8,address[],address[]))' "$1" 2>/dev/null || echo "$1"; }
    exed() { cast abi-decode --input 'x((uint32,address))' "$1" 2>/dev/null || echo "$1"; }
    peer() { echo "0x000000000000000000000000${1#0x}"; }
    role() { c $B $AUTH 'doesUserHaveRole(address,uint8)(bool)' "$1" "$2"; }
    can() { c $B $AUTH 'canCall(address,address,bytes4)(bool)' "$1" "$2" "$3"; }
    pub() { c $B $AUTH 'isCapabilityPublic(address,bytes4)(bool)' "$1" "$2"; }

    echo "=== Base ($RECORD)"
    for x in AUTH VAULT ACC TELLER MGR QUEUE SOLVER; do
      a=${!x}
      if ! hascode $B "$a"; then fail "no code at $x $a"; echo "$x $a NO CODE"; continue; fi
      line="$x $a owner $(owned "$(c $B "$a" 'owner()(address)')")"
      [ "$x" = AUTH ] || line="$line, authority $(is "$(c $B "$a" 'authority()(address)')" "$AUTH")"
      echo "$line"
    done
    echo "vault: name $(is "$(c $B $VAULT 'name()(string)')" '"Solid Fuse"') symbol $(is "$(c $B $VAULT 'symbol()(string)')" '"soFUSE"') decimals $(is "$(c $B $VAULT 'decimals()(uint8)')" 18) hook $(is "$(c $B $VAULT 'hook()(address)')" "$TELLER" teller), supply $(c $B $VAULT 'totalSupply()(uint256)')"
    echo "accountant: base $(is "$(c $B $ACC 'base()(address)')" $BASE_FUSE 'Base FUSE')"
    echo "teller enter $(is "$(can $TELLER $VAULT 0x39d6ba32)" true) exit $(is "$(can $TELLER $VAULT 0x18457e61)" true); manager manage $(is "$(can $MGR $VAULT 0xf6e715d0)" true)"
    echo "strategist role $(is "$(role $STRATEGIST 7)" true) manage $(is "$(can $STRATEGIST $MGR 0x244b0f6a)" true); root $(c $B $MGR 'manageRoot(address)(bytes32)' $STRATEGIST) (set by the Base batch)"
    echo "rate updater updateExchangeRate $(is "$(can $RATE_UPDATER $ACC 0x3458113d)" true)"
    echo "public: bridge $(is "$(pub $TELLER 0x05921740)" true) request $(is "$(pub $QUEUE 0x6bb3b476)" true) cancelById $(is "$(pub $QUEUE 0x08bf866e)" true); deposit $(pub $TELLER 0x0efe6a8b) (true once the Base batch runs)"
    echo "deployer can enter vault $(is "$(can $DEPLOYER $VAULT 0x39d6ba32)" false)"
    echo "FUSE asset $(c $B $TELLER 'assetData(address)(bool,bool,uint16)' $BASE_FUSE) (true true 0 once the Base batch runs); ETH asset $(is "$(c $B $TELLER 'assetData(address)(bool,bool,uint16)' 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE)" 'false false 0')"
    echo "queue FUSE $(is "$(c $B $QUEUE 'withdrawAssets(address)(bool,uint24,uint24,uint16,uint16,uint96)' $BASE_FUSE)" 'true 1 200000 1 100 0')"
    echo "solver -> queue.solve $(is "$(can $SOLVER $QUEUE 0x412638dc)" true) teller.bulkWithdraw $(is "$(can $SOLVER $TELLER 0x3e64ce99)" true); queue -> solver.boringSolve $(is "$(can $QUEUE $SOLVER 0x67aa0416)" true)"
    echo "solver Safe $SOLVER_SAFE -> boringRedeemSolve $(is "$(can $SOLVER_SAFE $SOLVER 0x5ff8a71f)" true) cancelUserWithdraws $(is "$(can $SOLVER_SAFE $QUEUE 0x9fff7e2a)" true)"
    echo "teller delegate $(owned "$(c $B $EP 'delegates(address)(address)' $TELLER)"), shareLockPeriod $(c $B $TELLER 'shareLockPeriod()(uint64)')"
    echo "teller -> Fuse: chain $(is "$(c $B $TELLER 'idToChains(uint32)(bool,bool,uint128)' $FUSE_EID)" 'true true 300000') peer $(is "$(c $B $TELLER 'peers(uint32)(bytes32)' $FUSE_EID)" "$(peer $FUSE_TELLER)" 'Fuse teller')"
    # The config only binds if these are the libraries the teller actually uses.
    echo "   libraries in use: send $(is "$(c $B $EP 'getSendLibrary(address,uint32)(address)' $TELLER $FUSE_EID)" $BASE_SEND_LIB) receive $(is "$(c $B $EP 'getReceiveLibrary(address,uint32)(address,bool)' $TELLER $FUSE_EID | awk '{print $1}')" $BASE_RECEIVE_LIB)"
    echo "   send ULN $(is "$(ulnd "$(cfg $B $TELLER $BASE_SEND_LIB $FUSE_EID 2)")" "$(ulnd "$(uln_config 10 $BASE_DVN_A $BASE_DVN_B)")") executor $(is "$(exed "$(cfg $B $TELLER $BASE_SEND_LIB $FUSE_EID 1)")" "$(exed "$(executor_config $BASE_EXECUTOR)")") receive ULN $(is "$(ulnd "$(cfg $B $TELLER $BASE_RECEIVE_LIB $FUSE_EID 2)")" "$(ulnd "$(uln_config 5 $BASE_DVN_A $BASE_DVN_B)")")"
    echo "vault FUSE $(c $B $BASE_FUSE 'balanceOf(address)(uint256)' $VAULT) ETH $(cast balance -r $B $VAULT)"

    echo "=== Fuse soFUSE teller $FUSE_TELLER"
    echo "-> Base: chain $(later "$(c $F $FUSE_TELLER 'idToChains(uint32)(bool,bool,uint128)' $BASE_EID)" "true true $GAS_LIMIT" 0xBA30) peer $(later "$(c $F $FUSE_TELLER 'peers(uint32)(bytes32)' $BASE_EID)" "$(peer "$TELLER")" 0xBA30)"
    echo "   libraries in use: send $(is "$(c $F $EP 'getSendLibrary(address,uint32)(address)' $FUSE_TELLER $BASE_EID)" $FUSE_SEND_LIB) receive $(is "$(c $F $EP 'getReceiveLibrary(address,uint32)(address,bool)' $FUSE_TELLER $BASE_EID | awk '{print $1}')" $FUSE_RECEIVE_LIB)"
    echo "   send ULN $(later "$(ulnd "$(cfg $F $FUSE_TELLER $FUSE_SEND_LIB $BASE_EID 2)")" "$(ulnd "$(uln_config 5 $FUSE_DVN_A $FUSE_DVN_B)")" 0x0370) executor $(later "$(exed "$(cfg $F $FUSE_TELLER $FUSE_SEND_LIB $BASE_EID 1)")" "$(exed "$(executor_config $FUSE_EXECUTOR)")" 0x0370) receive ULN $(later "$(ulnd "$(cfg $F $FUSE_TELLER $FUSE_RECEIVE_LIB $BASE_EID 2)")" "$(ulnd "$(uln_config 10 $FUSE_DVN_A $FUSE_DVN_B)")" 0x0370)"
    echo "   delegate $(is "$(c $F $EP 'delegates(address)(address)' $FUSE_TELLER)" $FUSE_DELEGATE_SAFE) bridge public $(later "$(c $F $FUSE_AUTHORITY 'isCapabilityPublic(address,bytes4)(bool)' $FUSE_TELLER 0x05921740)" true 0xBA30)"
    echo "   strategist root $(c $F $FUSE_MANAGER 'manageRoot(address)(bytes32)' $STRATEGIST)"

    # Base deposits mint at the Base rate and the shares redeem on Fuse at the Fuse rate, so the two
    # must agree when deposits open. getRateSafe also reverts while the Base accountant is paused.
    BR=$(c $B $ACC 'getRateSafe()(uint256)'); FR=$(c $F $FUSE_ACCOUNTANT 'getRateSafe()(uint256)')
    GAP=$(python3 -I -c 'import sys
try: b, f = int(sys.argv[1]), int(sys.argv[2]); print(abs(b - f) * 10000 / f)
except ValueError: print("")' "$BR" "$FR")
    if [ -z "$GAP" ]; then
      fail "no rate to compare"; RATE="rate unreadable"
    elif python3 -I -c 'import sys; sys.exit(float(sys.argv[1]) > float(sys.argv[2]))' "$GAP" "$TOL"; then
      RATE="ok"
    elif [ "$MODE" = ready ]; then
      fail "Base rate is ${GAP} bps from Fuse"; RATE="NOT READY (the backend must update the Base rate)"
    else
      RATE="(outside ${TOL} bps: update the Base rate before the Base batch)"
    fi
    echo "=== rates: Base $BR, Fuse $FR, gap $GAP bps $RATE"

    N=$(wc -l < "$FAILS" | tr -d ' ')
    if [ "$N" -ne 0 ]; then echo; echo "$MODE FAILED: $N check(s)"; cat "$FAILS"; exit 1; fi
    echo; echo "$MODE passed"
    [ "$MODE" = check ] || echo "Ready for the Base Safe batch: execute it now, before the rates drift apart."
    ;;

  *)
    sed -n '2,25p' "$0"; exit 1 ;;
esac
