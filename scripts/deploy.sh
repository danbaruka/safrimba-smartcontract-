#!/bin/bash

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# ─────────────────────────────────────────────────────────────────────────────
# Modes
# ─────────────────────────────────────────────────────────────────────────────
# 1) Fresh deploy (new code id, existing contracts untouched — only the
#    frontend env is updated so new instances use the new code id)
#       ./deploy.sh [testnet|mainnet] [key_name] [admin_address]
#
# 2) Migrate ONE contract (build + upload + migrate that address, OR migrate
#    to an already-uploaded code id):
#       ./deploy.sh migrate [testnet|mainnet] <contract_address> [code_id] [key_name]
# ─────────────────────────────────────────────────────────────────────────────
MIGRATE_MODE=false
CONTRACT_TO_MIGRATE=""
USE_EXISTING_CODE_ID=""
MIGRATE_KEY_NAME=""

if [[ "${1:-}" == "migrate" ]]; then
    MIGRATE_MODE=true
    shift
    if [[ -z "${1:-}" || -z "${2:-}" ]]; then
        echo -e "${RED}Error: migrate requires network and contract address${NC}"
        echo "Usage: $0 migrate [testnet|mainnet] <contract_address> [code_id] [key_name]"
        echo "  contract_address: e.g. addr_safro1xumzh893lfa7ak5qvpwmnle5m5xp47t3suwwa9s0ydqa8d8s5faqv2jn6s"
        echo "  code_id: optional - if provided, skip build/upload and migrate to this code ID"
        echo "  key_name: optional - key that is the contract admin (default: mywallet)"
        echo ""
        echo "Note: Only the contract admin can migrate. Check admin with:"
        echo "  safrochaind query wasm contract <contract_address> --node <rpc>"
        exit 1
    fi
    NETWORK="$1"
    CONTRACT_TO_MIGRATE="$2"
    USE_EXISTING_CODE_ID="${3:-}"
    MIGRATE_KEY_NAME="${4:-}"
fi

# Default values
NETWORK="${NETWORK:-${1:-testnet}}"
if [[ "$MIGRATE_MODE" == "true" ]]; then
    # Migrate: $1=network, $2=contract_address, $3=code_id, $4=key_name
    KEY_NAME="${MIGRATE_KEY_NAME:-mywallet}"
    ADMIN_ADDRESS="addr_safro1f8a9m8r5dq046qvmm9h5eryk0fn0u7tqu6v6sn"
else
    # Normal deploy: $1=network, $2=key_name, $3=admin_address
    KEY_NAME="${2:-mywallet}"
    ADMIN_ADDRESS="${3:-addr_safro1f8a9m8r5dq046qvmm9h5eryk0fn0u7tqu6v6sn}"
fi
PLATFORM_FEE_PERCENT="${4:-100}"  # 1% in basis points
PLATFORM_ADDRESS="${5:-$ADMIN_ADDRESS}"

# Keyring backend selection. cosmos-sdk defaults to `os` (macOS Keychain)
# which is fragile — corrupted entries or a missing passphrase cause every
# `safrochaind keys|tx` call to exit silently. Honor an explicit env override
# so users on a clean `test`/`file` keyring don't have to babysit Keychain.
#
#   KEYRING_BACKEND=test ./scripts/deploy.sh testnet
#   KEYRING_BACKEND=file ./scripts/deploy.sh testnet
#   KEYRING_DIR=/path/to/keyring KEYRING_BACKEND=test ./scripts/deploy.sh mainnet <key_name>
#
# Every safrochaind call below threads `$KEYRING_OPTS` so the choice is honored
# at both `keys show` time AND `tx wasm store` time (the historic skew between
# the two is what made the script appear to "hang" at step 3).
KEYRING_BACKEND="${KEYRING_BACKEND:-os}"
KEYRING_DIR="${KEYRING_DIR:-}"
KEYRING_OPTS="--keyring-backend $KEYRING_BACKEND"
if [[ -n "$KEYRING_DIR" ]]; then
    KEYRING_OPTS="$KEYRING_OPTS --keyring-dir $KEYRING_DIR"
fi

# Validate network
if [[ "$NETWORK" != "testnet" && "$NETWORK" != "mainnet" ]]; then
    echo -e "${RED}Error: Network must be 'testnet' or 'mainnet'${NC}"
    echo "Usage:"
    echo "  $0 [testnet|mainnet] [key_name] [admin_address]                # fresh deploy (new code id)"
    echo "  $0 migrate [testnet|mainnet] <contract_address> [code_id]      # migrate ONE contract"
    exit 1
fi

# Paths
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTRACT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CHAIN_CONFIG="$CONTRACT_DIR/chain/$NETWORK/safrochain.json"
# Frontend checkout whose chain config (and .env.local) step 4/5 update.
FRONTEND_DIR="${FRONTEND_DIR:-$CONTRACT_DIR/../safrimba-frontend}"
WASM_FILE="$CONTRACT_DIR/target/wasm32-unknown-unknown/release/safrimba_contract.wasm"
OPTIMIZED_WASM="$CONTRACT_DIR/artifacts/safrimba_contract.wasm"

# Check if chain config exists
if [[ ! -f "$CHAIN_CONFIG" ]]; then
    echo -e "${RED}Error: Chain config not found at $CHAIN_CONFIG${NC}"
    exit 1
fi

# Extract chain info from config
CHAIN_ID=$(jq -r '.chainId' "$CHAIN_CONFIG")
RPC_URL=$(jq -r '.rpc' "$CHAIN_CONFIG")
REST_URL=$(jq -r '.rest' "$CHAIN_CONFIG")
DENOM=$(jq -r '.feeCurrencies[0].coinMinimalDenom' "$CHAIN_CONFIG")

# Check for alternative denominations (usaf might be used on testnet)
ALT_DENOM="usaf"

echo -e "${GREEN}=== Safrimba Contract Deployment ===${NC}"
echo -e "Network: ${YELLOW}$NETWORK${NC}"
echo -e "Chain ID: ${YELLOW}$CHAIN_ID${NC}"
echo -e "RPC URL: ${YELLOW}$RPC_URL${NC}"
echo -e "Key Name: ${YELLOW}$KEY_NAME${NC}"
echo -e "Admin Address: ${YELLOW}$ADMIN_ADDRESS${NC}"
echo ""

# Check if safrochaind is installed
if ! command -v safrochaind &> /dev/null; then
    echo -e "${RED}Error: safrochaind command not found. Please install safrochaind.${NC}"
    exit 1
fi

# Check if jq is installed
if ! command -v jq &> /dev/null; then
    echo -e "${RED}Error: jq command not found. Please install jq (brew install jq or apt-get install jq).${NC}"
    exit 1
fi

echo -e "Keyring backend: ${YELLOW}$KEYRING_BACKEND${NC}"

# Resolve key from the chosen keyring backend. `safrochaind tx` REQUIRES a
# signing key in the keyring — passing `--from <bech32-address>` does not
# sign anything (the SDK ignores it for tx purposes), which is why the
# previous "use address directly" branch silently failed at upload time.
# We bail out early with explicit remediation instead.
KEY_SHOW_OUTPUT=$(safrochaind keys show "$KEY_NAME" $KEYRING_OPTS -a 2>&1)
KEY_SHOW_EXIT=$?
if [[ $KEY_SHOW_EXIT -ne 0 || -z "$KEY_SHOW_OUTPUT" || ! "$KEY_SHOW_OUTPUT" =~ ^addr_safro ]]; then
    echo -e "${RED}Error: Key '$KEY_NAME' not usable in keyring backend '$KEYRING_BACKEND'.${NC}"
    echo -e "${YELLOW}safrochaind keys show output:${NC}"
    echo "$KEY_SHOW_OUTPUT" | sed 's/^/  /'
    echo ""
    echo -e "${YELLOW}Fix options:${NC}"
    echo -e "  1. Use a different backend (recommended on macOS if Keychain is wedged):"
    echo -e "       ${GREEN}KEYRING_BACKEND=test ./scripts/deploy.sh $NETWORK${NC}"
    echo -e "       ${GREEN}KEYRING_BACKEND=file ./scripts/deploy.sh $NETWORK${NC}"
    echo -e "  2. List which keys you actually have in that backend:"
    echo -e "       ${GREEN}safrochaind keys list --keyring-backend $KEYRING_BACKEND${NC}"
    echo -e "  3. Import the deployment key (if you have its mnemonic):"
    echo -e "       ${GREEN}safrochaind keys add $KEY_NAME --recover --keyring-backend $KEYRING_BACKEND${NC}"
    echo -e "  4. Override the key name if it lives under a different alias:"
    echo -e "       ${GREEN}./scripts/deploy.sh $NETWORK <existing_key_name>${NC}"
    exit 1
fi
KEY_ADDRESS="$KEY_SHOW_OUTPUT"
echo -e "Key Address: ${YELLOW}$KEY_ADDRESS${NC}"

# Sanity: the resolved key must match the admin address baked into deployment-testnet.json
# (otherwise the migrate-mode step would fail later because the admin signer differs).
if [[ "$KEY_ADDRESS" != "$ADMIN_ADDRESS" ]]; then
    echo -e "${YELLOW}Warning: Resolved key address differs from configured ADMIN_ADDRESS.${NC}"
    echo -e "  ${YELLOW}Key '$KEY_NAME' → $KEY_ADDRESS${NC}"
    echo -e "  ${YELLOW}ADMIN_ADDRESS    → $ADMIN_ADDRESS${NC}"
    echo -e "  ${YELLOW}Uploads still work, but any future 'migrate' against contracts admin-locked to $ADMIN_ADDRESS will fail.${NC}"
fi

# Check account balance
echo -e "\n${GREEN}Checking account balance...${NC}"
ALL_BALANCES_JSON=$(safrochaind query bank balances "$KEY_ADDRESS" --node "$RPC_URL" --output json 2>/dev/null || echo '{"balances":[]}')

# Try to get balance in the expected denomination
BALANCE=$(echo "$ALL_BALANCES_JSON" | jq -r ".balances[] | select(.denom == \"$DENOM\") | .amount" || echo "0")
ACTUAL_DENOM="$DENOM"

# If no balance in expected denom, check for alternative (usaf)
if [[ -z "$BALANCE" || "$BALANCE" == "null" || "$BALANCE" == "0" ]]; then
    ALT_BALANCE=$(echo "$ALL_BALANCES_JSON" | jq -r ".balances[] | select(.denom == \"$ALT_DENOM\") | .amount" || echo "0")
    if [[ -n "$ALT_BALANCE" && "$ALT_BALANCE" != "null" && "$ALT_BALANCE" != "0" ]]; then
        BALANCE="$ALT_BALANCE"
        ACTUAL_DENOM="$ALT_DENOM"
        echo -e "${YELLOW}Note: Using $ALT_DENOM denomination (found balance in $ALT_DENOM, not $DENOM)${NC}"
        # Update DENOM to use the actual denomination found
        DENOM="$ALT_DENOM"
    fi
fi

if [[ -z "$BALANCE" || "$BALANCE" == "null" ]]; then
    BALANCE="0"
fi

echo -e "Current balance: ${YELLOW}${BALANCE}${ACTUAL_DENOM}${NC}"

# Show all balances for reference
ALL_BALANCES=$(echo "$ALL_BALANCES_JSON" | jq -r '.balances[] | "\(.amount)\(.denom)"' 2>/dev/null || echo "")
if [[ -n "$ALL_BALANCES" ]]; then
    echo -e "All balances:"
    echo "$ALL_BALANCES" | while read -r bal; do
        echo -e "  ${YELLOW}$bal${NC}"
    done
fi

# Determine fee denomination - chain might require "saf" even if account has "usaf"
# Check what the chain config says
FEE_DENOM=$(jq -r '.feeCurrencies[0].coinMinimalDenom' "$CHAIN_CONFIG")

# If account has usaf but chain expects saf, we might need to check conversion
# For now, use the denomination the account actually has for balance check
# But we'll use FEE_DENOM for actual transactions
if [[ "$ACTUAL_DENOM" != "$FEE_DENOM" ]]; then
    echo -e "${YELLOW}Note: Account has ${ACTUAL_DENOM} but chain expects ${FEE_DENOM} for fees${NC}"
    echo -e "${YELLOW}Will attempt to use ${ACTUAL_DENOM} for fees${NC}"
    # Use the actual denomination for fees if account has it
    FEE_DENOM="$ACTUAL_DENOM"
fi

# Calculate required balance (upload only, no instantiation)
# Based on actual gas estimates: upload ~2.8M gas
# With gas price 0.025usaf: (2.8M * 0.025) + buffer = ~100K usaf
# Using conservative estimate
REQUIRED_BALANCE=100000  # ~100K usaf for upload transaction with buffer

if (( BALANCE < REQUIRED_BALANCE )); then
    echo -e "\n${RED}Error: Insufficient balance${NC}"
    echo -e "Required: ${YELLOW}${REQUIRED_BALANCE}${ACTUAL_DENOM}${NC}"
    echo -e "Current: ${YELLOW}${BALANCE}${ACTUAL_DENOM}${NC}"
    echo -e "\nPlease fund your account with at least ${YELLOW}${REQUIRED_BALANCE}${ACTUAL_DENOM}${NC}"
    echo -e "Account address: ${YELLOW}$KEY_ADDRESS${NC}"
    exit 1
fi

# Update DENOM to use fee denomination for transactions
DENOM="$FEE_DENOM"
echo -e "Using denomination for fees: ${YELLOW}${DENOM}${NC}"

# --- MIGRATE MODE with existing code ID: skip build/upload ---
if [[ "$MIGRATE_MODE" == "true" && -n "$USE_EXISTING_CODE_ID" ]]; then
    CODE_ID="$USE_EXISTING_CODE_ID"
    echo -e "\n${GREEN}=== Migrate Mode (using existing code ID $CODE_ID) ===${NC}"
    echo -e "Contract to migrate: ${YELLOW}$CONTRACT_TO_MIGRATE${NC}"
    echo -e "New code ID: ${YELLOW}$CODE_ID${NC}"
    echo -e "Network: ${YELLOW}$NETWORK${NC}"
    SKIP_BUILD_UPLOAD=true
else
    SKIP_BUILD_UPLOAD=false
fi

# Build contract (skip in migrate mode with existing code ID)
if [[ "$SKIP_BUILD_UPLOAD" != "true" ]]; then
echo -e "\n${GREEN}[1/4] Building contract...${NC}"
cd "$CONTRACT_DIR"
echo "Building WASM file with reference-types disabled..."
make build

# Optimize contract (REQUIRED to remove reference-types)
echo -e "\n${GREEN}[2/4] Optimizing contract (required to remove reference-types)...${NC}"
cd "$CONTRACT_DIR"
mkdir -p artifacts

# Always optimize to ensure reference-types are removed
# IMPORTANT: Safrochain's wasmvm (v0.54.0) does NOT support bulk memory operations
# We must use the CosmWasm optimizer (Docker) which properly handles this
# The CosmWasm optimizer will optimize without enabling bulk memory
# Use wasm-opt directly (preferred: faster, no Docker, handles modern Rust editions)
# Install on macOS: brew install binaryen
# Install on Ubuntu: apt-get install binaryen
if command -v wasm-opt &> /dev/null; then
    echo -e "${YELLOW}Warning: Using wasm-opt instead of CosmWasm optimizer${NC}"
    echo -e "${YELLOW}Note: Safrochain's wasmvm v0.54.0 does NOT support bulk memory${NC}"
    echo -e "${YELLOW}Lowering memory.copy/memory.fill operations to regular memory ops...${NC}"
    
    # Create temporary file for intermediate step
    TEMP_WASM="$CONTRACT_DIR/temp_optimized.wasm"
    
    # Step 1: Enable bulk memory temporarily to allow wasm-opt to process the file
    # Then lower bulk memory operations to regular operations
    # --enable-bulk-memory: needed to read the file (it contains bulk memory ops)
    # --llvm-memory-copy-fill-lowering: converts memory.copy/memory.fill to regular ops and disables bulk-memory
    echo "Step 1: Lowering bulk memory operations..."
    if wasm-opt --enable-bulk-memory --llvm-memory-copy-fill-lowering \
        "$WASM_FILE" \
        -o "$TEMP_WASM" 2>&1; then
        echo -e "${GREEN}Step 1 successful: Bulk memory operations lowered${NC}"
        
        # Step 2: Optimize and remove reference-types
        echo "Step 2: Optimizing and removing reference-types..."
        if wasm-opt -Os --strip-debug --strip-producers --disable-reference-types \
            "$TEMP_WASM" \
            -o "$OPTIMIZED_WASM" 2>&1; then
            echo -e "${GREEN}wasm-opt optimization successful${NC}"
            echo -e "${GREEN}Bulk memory operations lowered to regular memory operations${NC}"
            rm -f "$TEMP_WASM"
            OPTIMIZE_SUCCESS=true
        else
            echo -e "${RED}Error: Step 2 (optimization) failed${NC}"
            rm -f "$TEMP_WASM"
            OPTIMIZE_SUCCESS=false
        fi
    else
        echo -e "${RED}Error: Step 1 (bulk memory lowering) failed${NC}"
        rm -f "$TEMP_WASM"
        OPTIMIZE_SUCCESS=false
    fi
else
    echo -e "${RED}Error: No optimizer found${NC}"
    echo -e "${RED}Reference-types must be removed for the contract to work on chain${NC}"
    echo -e "${RED}For Safrochain (wasmvm v0.54.0), Docker with cosmwasm/optimizer is REQUIRED${NC}"
    echo -e "\nPlease install Docker:"
    echo -e "  - Docker: https://docs.docker.com/get-docker/"
    exit 1
fi

# Verify optimized WASM exists
if [[ "$OPTIMIZE_SUCCESS" != "true" || ! -f "$OPTIMIZED_WASM" ]]; then
    echo -e "${RED}Error: Failed to create optimized WASM file${NC}"
    echo -e "${RED}Optimization is required to remove reference-types${NC}"
    exit 1
fi

WASM_SIZE=$(du -h "$OPTIMIZED_WASM" | cut -f1)
echo -e "WASM file size: ${YELLOW}$WASM_SIZE${NC}"

# wasmd's static validation (e.g. at most 100 locals per function) would
# otherwise only show up when the upload is simulated.
if ! python3 "$SCRIPT_DIR/check_wasm_limits.py" "$OPTIMIZED_WASM"; then
    echo -e "${RED}Error: the optimized wasm breaks the chain's static validation limits${NC}"
    exit 1
fi
echo -e "sha256: ${YELLOW}$(shasum -a 256 "$OPTIMIZED_WASM" | cut -d' ' -f1)${NC}"

# Upload contract
echo -e "\n${GREEN}[3/4] Uploading contract to chain...${NC}"
echo -e "This may take a minute. Please wait...${NC}"

# Test RPC connection first
echo -e "${YELLOW}Testing RPC connection...${NC}"
if ! safrochaind query bank balances "$KEY_ADDRESS" --node "$RPC_URL" --output json >/dev/null 2>&1; then
    echo -e "${RED}Error: Cannot connect to RPC endpoint${NC}"
    echo -e "${YELLOW}RPC URL: $RPC_URL${NC}"
    echo -e "${YELLOW}Please check:${NC}"
    echo -e "  1. RPC endpoint is accessible"
    echo -e "  2. Network connection is working"
    echo -e "  3. Chain ID is correct: $CHAIN_ID"
    exit 1
fi
echo -e "${GREEN}RPC connection OK${NC}"

# Gas price: the "average" step of the chain config (testnet 0.025, mainnet
# 0.075 usaf). Mainnet nodes refuse anything below 0.05 usaf, so a fixed
# testnet price would bounce there. Override with GAS_PRICE=<amount><denom>.
GAS_PRICE_AMOUNT=$(jq -r '.feeCurrencies[0].gasPriceStep.average // .gasPriceStep.average // 0.025' "$CHAIN_CONFIG")
GAS_PRICE="${GAS_PRICE:-${GAS_PRICE_AMOUNT}${DENOM}}"

# Upload in three explicit steps. The one-shot online path (`tx wasm store -y`)
# can sign with account number 0 against Safrochain's public nodes, which
# reject it: "signature verification failed; please verify account number (0)".
# So: generate (gas simulated online), sign OFFLINE with the account number and
# sequence read from the chain, then broadcast the signed bytes.
UPLOAD_TIMEOUT=""
if command -v gtimeout &> /dev/null; then
    UPLOAD_TIMEOUT="gtimeout 120"
elif command -v timeout &> /dev/null; then
    UPLOAD_TIMEOUT="timeout 120"
fi
STORE_TMP="$(mktemp -d)"
ACCOUNT_JSON=$(safrochaind query auth account "$KEY_ADDRESS" --node "$RPC_URL" --output json 2>/dev/null || true)
ACCOUNT_NUMBER=$(echo "$ACCOUNT_JSON" | jq -r '.account.value.account_number // .account.account_number // empty' 2>/dev/null)
ACCOUNT_SEQUENCE=$(echo "$ACCOUNT_JSON" | jq -r '.account.value.sequence // .account.sequence // "0"' 2>/dev/null)
if [[ -z "$ACCOUNT_NUMBER" ]]; then
    echo -e "${RED}Error: could not read the account number of $KEY_ADDRESS on $RPC_URL${NC}"
    exit 1
fi
echo -e "Account: number ${YELLOW}$ACCOUNT_NUMBER${NC}, sequence ${YELLOW}$ACCOUNT_SEQUENCE${NC}"
echo -e "Generating store tx (gas auto x1.4, $GAS_PRICE)..."
if ! $UPLOAD_TIMEOUT safrochaind tx wasm store "$OPTIMIZED_WASM" \
        --from "$KEY_NAME" \
        $KEYRING_OPTS \
        --chain-id "$CHAIN_ID" \
        --node "$RPC_URL" \
        --gas auto \
        --gas-adjustment 1.4 \
        --gas-prices "$GAS_PRICE" \
        --generate-only \
        --output json > "$STORE_TMP/unsigned.json" 2> "$STORE_TMP/generate.err"; then
    echo -e "${RED}Error generating the store transaction:${NC}"
    cat "$STORE_TMP/generate.err"
    exit 1
fi
echo -e "Signing offline (account number $ACCOUNT_NUMBER, sequence $ACCOUNT_SEQUENCE, sign mode direct)..."
if ! $UPLOAD_TIMEOUT safrochaind tx sign "$STORE_TMP/unsigned.json" \
        --from "$KEY_NAME" \
        $KEYRING_OPTS \
        --chain-id "$CHAIN_ID" \
        --offline \
        --account-number "$ACCOUNT_NUMBER" \
        --sequence "$ACCOUNT_SEQUENCE" \
        --sign-mode direct \
        --output-document "$STORE_TMP/signed.json" < /dev/null 2> "$STORE_TMP/sign.err"; then
    echo -e "${RED}Error signing the store transaction:${NC}"
    cat "$STORE_TMP/sign.err"
    exit 1
fi
echo -e "Broadcasting..."
UPLOAD_OUTPUT=$($UPLOAD_TIMEOUT safrochaind tx broadcast "$STORE_TMP/signed.json" \
    --node "$RPC_URL" \
    --broadcast-mode sync \
    --output json 2>&1)
UPLOAD_EXIT_CODE=$?
rm -rf "$STORE_TMP"
if [[ $UPLOAD_EXIT_CODE -eq 124 ]]; then
    echo -e "${RED}Error: broadcast timed out${NC}"
    echo -e "${YELLOW}The transaction may still be processing. Check manually with:${NC}"
    echo -e "  ${YELLOW}safrochaind query wasm list-code --node $RPC_URL --limit 5${NC}"
    exit 1
fi
if echo "$UPLOAD_OUTPUT" | jq -e '.code != 0' >/dev/null 2>&1; then
    echo -e "${RED}Error: the chain rejected the store transaction:${NC}"
    echo "$UPLOAD_OUTPUT" | jq -r '.raw_log' 2>/dev/null || echo "$UPLOAD_OUTPUT"
    exit 1
fi

# Always show the output for debugging
echo "Transaction output:"
echo "$UPLOAD_OUTPUT"
echo ""

# Check if output is empty (command might have failed silently)
if [[ -z "$UPLOAD_OUTPUT" || "$UPLOAD_OUTPUT" == "" ]]; then
    echo -e "${RED}Error: No output from transaction command${NC}"
    echo -e "${YELLOW}This might indicate:${NC}"
    echo -e "  - Network connection issue"
    echo -e "  - RPC endpoint not responding"
    echo -e "  - Key not found or incorrect"
    echo -e "  - Command is hanging"
    echo ""
    # Never re-broadcast here: a silent first attempt may still land on chain,
    # and a second upload would create a duplicate code id.
    echo -e "${YELLOW}Check whether a code was stored before retrying:${NC}"
    echo -e "  ${YELLOW}safrochaind query wasm list-code --node $RPC_URL --reverse --limit 3${NC}"
    echo -e "${YELLOW}Please run the deployment manually or check the script.${NC}"
    exit 1
fi

if [[ $UPLOAD_EXIT_CODE -ne 0 ]]; then
    echo -e "${RED}Error uploading contract (exit code: $UPLOAD_EXIT_CODE)${NC}"
    
    # Check for specific error types
    if echo "$UPLOAD_OUTPUT" | grep -qi "insufficient"; then
        echo -e "${YELLOW}Insufficient balance or fees error detected${NC}"
    fi
    if echo "$UPLOAD_OUTPUT" | grep -qi "connection\|timeout\|refused"; then
        echo -e "${YELLOW}Connection error - check RPC endpoint${NC}"
        echo -e "${YELLOW}RPC URL: $RPC_URL${NC}"
    fi
    if echo "$UPLOAD_OUTPUT" | grep -qi "key not found\|no such key"; then
        echo -e "${YELLOW}Key '$KEY_NAME' not found in keyring${NC}"
        echo -e "${YELLOW}Available keys:${NC}"
        safrochaind keys list $KEYRING_OPTS 2>/dev/null || echo "  (Could not list keys)"
    fi
    if echo "$UPLOAD_OUTPUT" | grep -qi "account.*not found"; then
        echo -e "${YELLOW}Account not found. Please fund your account first.${NC}"
        echo -e "${YELLOW}Account address: $KEY_ADDRESS${NC}"
    fi
    
    echo ""
    echo "Full error output:"
    echo "$UPLOAD_OUTPUT"
    exit 1
fi

# Check if output contains error messages even if exit code is 0
if echo "$UPLOAD_OUTPUT" | grep -qi "error\|failed\|denied"; then
    echo -e "${YELLOW}Warning: Output contains error messages${NC}"
    echo "$UPLOAD_OUTPUT" | grep -i "error\|failed\|denied" || true
fi

# Extract JSON from output (may contain "gas estimate" line before JSON)
# Try to find JSON line (starts with { and ends with })
UPLOAD_TX=$(echo "$UPLOAD_OUTPUT" | grep -E '^\{.*\}$' | tail -1)

# If no JSON found, try each line with jq to find valid JSON
if [[ -z "$UPLOAD_TX" ]]; then
    while IFS= read -r line; do
        if echo "$line" | jq -e . >/dev/null 2>&1; then
            UPLOAD_TX="$line"
            break
        fi
    done <<< "$UPLOAD_OUTPUT"
fi

# Extract transaction hash from JSON
TX_HASH=""
if [[ -n "$UPLOAD_TX" ]]; then
    TX_HASH=$(echo "$UPLOAD_TX" | jq -r '.txhash // empty' 2>/dev/null)
fi

# Fallback: extract from raw output using grep
if [[ -z "$TX_HASH" || "$TX_HASH" == "null" ]]; then
    TX_HASH=$(echo "$UPLOAD_OUTPUT" | grep -oE '"txhash":\s*"[^"]+"' | sed -E 's/"txhash":\s*"([^"]+)"/\1/' | head -1)
fi

# Final fallback: extract any hex string that looks like a tx hash
if [[ -z "$TX_HASH" || "$TX_HASH" == "null" ]]; then
    TX_HASH=$(echo "$UPLOAD_OUTPUT" | grep -oE '[A-F0-9]{64}' | head -1)
fi

if [[ -z "$TX_HASH" || "$TX_HASH" == "null" ]]; then
    echo -e "${RED}Error: Could not extract transaction hash${NC}"
    echo "Transaction output:"
    echo "$UPLOAD_OUTPUT"
    exit 1
fi

echo -e "Transaction hash: ${YELLOW}$TX_HASH${NC}"
echo "Waiting for transaction to be included in block..."
echo -e "${YELLOW}This may take 10-30 seconds. Please wait...${NC}"

# Wait a bit for transaction to be included
sleep 5

# Try multiple times to get the transaction result
CODE_ID=""
MAX_RETRIES=30
for i in $(seq 1 $MAX_RETRIES); do
    echo -e "Checking transaction status (attempt $i/$MAX_RETRIES)..."
    TX_RESULT=$(safrochaind query tx "$TX_HASH" --node "$RPC_URL" --output json 2>/dev/null)
    TX_QUERY_EXIT=$?
    
    if [[ $TX_QUERY_EXIT -eq 0 && -n "$TX_RESULT" && "$TX_RESULT" != "null" ]]; then
        # Check if transaction was successful (code 0)
        TX_CODE=$(echo "$TX_RESULT" | jq -r '.code' 2>/dev/null)
        
        if [[ "$TX_CODE" == "0" ]]; then
            echo -e "${GREEN}Transaction confirmed! Extracting code ID...${NC}"
            
            # Try to extract code ID from events - multiple methods
            # Method 1: Check top-level events array (CosmWasm stores code_id here)
            CODE_ID=$(echo "$TX_RESULT" | jq -r '.events[]? | select(.type == "store_code") | .attributes[]? | select(.key == "code_id") | .value' 2>/dev/null | head -1)
            
            # Method 2: Check top-level events for any code_id attribute
            if [[ -z "$CODE_ID" || "$CODE_ID" == "null" ]]; then
                CODE_ID=$(echo "$TX_RESULT" | jq -r '.events[]?.attributes[]? | select(.key == "code_id") | .value' 2>/dev/null | head -1)
            fi
            
            # Method 3: Check logs events (fallback)
            if [[ -z "$CODE_ID" || "$CODE_ID" == "null" ]]; then
                CODE_ID=$(echo "$TX_RESULT" | jq -r '.logs[0].events[]? | select(.type == "store_code") | .attributes[]? | select(.key == "code_id") | .value' 2>/dev/null | head -1)
            fi
            
            # Method 4: Search all logs for store_code
            if [[ -z "$CODE_ID" || "$CODE_ID" == "null" ]]; then
                CODE_ID=$(echo "$TX_RESULT" | jq -r '.logs[].events[]? | select(.type == "store_code") | .attributes[]? | select(.key == "code_id") | .value' 2>/dev/null | head -1)
            fi
            
            # Method 5: Search for code_id in any log event
            if [[ -z "$CODE_ID" || "$CODE_ID" == "null" ]]; then
                CODE_ID=$(echo "$TX_RESULT" | jq -r '.logs[].events[]?.attributes[]? | select(.key == "code_id") | .value' 2>/dev/null | head -1)
            fi
            
            if [[ -n "$CODE_ID" && "$CODE_ID" != "null" && "$CODE_ID" != "" ]]; then
                echo -e "${GREEN}Code ID found: $CODE_ID${NC}"
                break
            else
                echo -e "${YELLOW}Transaction confirmed but code ID not found yet. Checking events...${NC}"
                # Debug: show event types
                echo "$TX_RESULT" | jq -r '.logs[].events[]?.type' 2>/dev/null | sort -u | head -5
            fi
        elif [[ "$TX_CODE" != "null" && "$TX_CODE" != "" ]]; then
            echo -e "${RED}Transaction failed with code: $TX_CODE${NC}"
            RAW_LOG=$(echo "$TX_RESULT" | jq -r '.raw_log' 2>/dev/null)
            if [[ -n "$RAW_LOG" && "$RAW_LOG" != "null" ]]; then
                echo -e "${RED}Error: $RAW_LOG${NC}"
            fi
            echo "Transaction result:"
            echo "$TX_RESULT" | jq '.' 2>/dev/null || echo "$TX_RESULT"
            exit 1
        fi
    elif [[ $TX_QUERY_EXIT -ne 0 ]]; then
        # Transaction not found yet - this is normal, just wait
        if [[ $i -eq 1 ]]; then
            echo -e "${YELLOW}Transaction not yet included in block. Waiting...${NC}"
        fi
    fi
    
    if [[ $i -lt $MAX_RETRIES ]]; then
        sleep 3
    fi
done

if [[ -z "$CODE_ID" || "$CODE_ID" == "null" ]]; then
    echo -e "${YELLOW}Warning: Could not extract code ID from transaction${NC}"
    echo -e "Transaction hash: ${YELLOW}$TX_HASH${NC}"
    echo -e "\nPlease check the transaction manually:"
    echo -e "  ${YELLOW}safrochaind query tx $TX_HASH --node $RPC_URL${NC}"
    echo ""
    echo "You can also check on the explorer:"
    echo -e "  ${YELLOW}https://explorer.testnet.safrochain.com/safrochain/tx/$TX_HASH${NC}"
    echo ""
    echo "Last transaction query result:"
    if [[ -n "$TX_RESULT" && "$TX_RESULT" != "null" ]]; then
        echo "$TX_RESULT" | jq '.' 2>/dev/null || echo "$TX_RESULT"
        echo ""
        echo "Event types found:"
        echo "$TX_RESULT" | jq -r '.logs[].events[]?.type' 2>/dev/null | sort -u
        echo ""
        echo "All attributes with 'code' in the key:"
        echo "$TX_RESULT" | jq -r '.logs[].events[]?.attributes[]? | select(.key | contains("code")) | "\(.key): \(.value)"' 2>/dev/null
    else
        echo "Transaction not found in block yet. It may still be pending."
    fi
    exit 1
fi

echo -e "Code ID: ${GREEN}$CODE_ID${NC}"

fi
# End of SKIP_BUILD_UPLOAD block

# Ensure GAS_PRICE is set (needed for migrate when we skipped build/upload)
if [[ -z "${GAS_PRICE:-}" ]]; then
    GAS_PRICE="$(jq -r '.feeCurrencies[0].gasPriceStep.average // .gasPriceStep.average // 0.025' "$CHAIN_CONFIG")${DENOM}"
fi

# --- MIGRATE: upgrade existing contract to new code ---
if [[ "$MIGRATE_MODE" == "true" && -n "$CONTRACT_TO_MIGRATE" ]]; then
    echo -e "\n${GREEN}=== Migrating contract to new code ===${NC}"
    echo -e "Contract: ${YELLOW}$CONTRACT_TO_MIGRATE${NC}"
    echo -e "New code ID: ${YELLOW}$CODE_ID${NC}"
    echo -e "Running: safrochaind tx wasm migrate $CONTRACT_TO_MIGRATE $CODE_ID '{}' --from $KEY_NAME $KEYRING_OPTS --chain-id $CHAIN_ID --node $RPC_URL --gas auto --gas-adjustment 1.4 --gas-prices $GAS_PRICE -y"
    echo ""

    MIGRATE_OUTPUT=$(safrochaind tx wasm migrate "$CONTRACT_TO_MIGRATE" "$CODE_ID" '{}' \
        --from "$KEY_NAME" \
        $KEYRING_OPTS \
        --chain-id "$CHAIN_ID" \
        --node "$RPC_URL" \
        --gas auto \
        --gas-adjustment 1.4 \
        --gas-prices "$GAS_PRICE" \
        -y \
        --output json 2>&1)
    MIGRATE_EXIT=$?
    
    echo "$MIGRATE_OUTPUT"
    
    if [[ $MIGRATE_EXIT -ne 0 ]] || echo "$MIGRATE_OUTPUT" | grep -qi "unauthorized"; then
        echo -e "\n${RED}Migration failed.${NC}"
        if echo "$MIGRATE_OUTPUT" | grep -qi "unauthorized"; then
            echo -e "${YELLOW}Only the contract admin can migrate. Check who the admin is:${NC}"
            echo -e "  safrochaind query wasm contract $CONTRACT_TO_MIGRATE --node $RPC_URL"
            echo -e "${YELLOW}Then run migrate with the key that matches the admin address.${NC}"
            echo -e "  $0 migrate $NETWORK $CONTRACT_TO_MIGRATE $CODE_ID <admin_key_name>"
        fi
        exit 1
    fi
    
    MIGRATE_TXHASH=$(echo "$MIGRATE_OUTPUT" | grep -E '^\{.*\}$' | tail -1 | jq -r '.txhash // empty' 2>/dev/null)
    if [[ -z "$MIGRATE_TXHASH" ]]; then
        MIGRATE_TXHASH=$(echo "$MIGRATE_OUTPUT" | grep -oE '[A-F0-9]{64}' | head -1)
    fi
    
    if [[ -n "$MIGRATE_TXHASH" ]]; then
        echo -e "\n${GREEN}Migration submitted! TX: $MIGRATE_TXHASH${NC}"
        echo -e "${YELLOW}Waiting for confirmation...${NC}"
        sleep 5
        for i in $(seq 1 15); do
            TX_RESULT=$(safrochaind query tx "$MIGRATE_TXHASH" --node "$RPC_URL" --output json 2>/dev/null)
            if [[ -n "$TX_RESULT" ]]; then
                TX_CODE=$(echo "$TX_RESULT" | jq -r '.code' 2>/dev/null)
                if [[ "$TX_CODE" == "0" ]]; then
                    echo -e "${GREEN}Migration successful!${NC}"
                    break
                else
                    echo -e "${RED}Migration failed: ${TX_RESULT}${NC}"
                    exit 1
                fi
            fi
            sleep 2
        done
    else
        echo -e "${RED}Could not extract migration tx hash${NC}"
        exit 1
    fi
    
    echo -e "\n${GREEN}=== Migrate Summary ===${NC}"
    echo -e "Contract: ${YELLOW}$CONTRACT_TO_MIGRATE${NC}"
    echo -e "Migrated to code ID: ${GREEN}$CODE_ID${NC}"
    echo -e "TX: ${YELLOW}$MIGRATE_TXHASH${NC}"
    
    # Still update frontend config so new circles use this code
    if [[ "$SKIP_BUILD_UPLOAD" == "true" ]]; then
        echo -e "\n${YELLOW}Note: Frontend config not updated (used existing code ID). Update codeId manually if needed.${NC}"
    else
        # Fall through to config update below
        :
    fi
fi

# If the user supplied an existing code ID and only asked to migrate, exit
# without touching the frontend config (codeId already reflects whatever they
# explicitly chose).
if [[ "$MIGRATE_MODE" == "true" && "$SKIP_BUILD_UPLOAD" == "true" ]]; then
    echo -e "\n${GREEN}Done.${NC}"
    exit 0
fi

# Note: Contract instantiation will be done by the frontend
# Each user's circle will create a new instance of the smart contract
echo -e "\n${YELLOW}Note: Contract will be instantiated by the frontend.${NC}"
echo -e "${YELLOW}Each circle will create a new unique contract instance.${NC}"

# Update codeId in chain config file
echo -e "\n${GREEN}[4/5] Updating codeId in chain config file...${NC}"
FRONTEND_CHAIN_CONFIG="$FRONTEND_DIR/chain/$NETWORK/safrochain.json"
if [[ -f "$FRONTEND_CHAIN_CONFIG" ]]; then
    # Create backup
    cp "$FRONTEND_CHAIN_CONFIG" "$FRONTEND_CHAIN_CONFIG.bak"
    # Update codeId and the API generation of that code (the create form and the
    # UI read `codeApiVersion`: without it a v5 code id is treated as v4).
    API_VERSION=$(grep -E 'CONTRACT_API_VERSION: u8 = [0-9]+' "$CONTRACT_DIR/src/contract.rs" | grep -oE '[0-9]+;' | tr -d ';')
    API_VERSION="${API_VERSION:-5}"
    jq ".codeId = $CODE_ID | .codeApiVersion = $API_VERSION" "$FRONTEND_CHAIN_CONFIG" > "$FRONTEND_CHAIN_CONFIG.tmp" && mv "$FRONTEND_CHAIN_CONFIG.tmp" "$FRONTEND_CHAIN_CONFIG"
    echo -e "${GREEN}Updated codeId in: ${YELLOW}$FRONTEND_CHAIN_CONFIG${NC}"
    echo -e "  ${GREEN}codeId: ${YELLOW}$CODE_ID${NC}  codeApiVersion: ${YELLOW}$API_VERSION${NC}"
else
    echo -e "${YELLOW}Warning: Frontend chain config not found at $FRONTEND_CHAIN_CONFIG${NC}"
    echo -e "${YELLOW}Please update codeId manually in the chain config file.${NC}"
fi

# Save to .env file in frontend
echo -e "\n${GREEN}[5/5] Saving contract CODE ID to frontend .env file...${NC}"
ENV_FILE="$FRONTEND_DIR/.env"
ENV_LOCAL_FILE="$FRONTEND_DIR/.env.local"

# Create .env.local file (Vite uses .env.local for local overrides)
# Store CODE ID (not contract address) - frontend will instantiate contracts
if [[ -f "$ENV_LOCAL_FILE" ]]; then
    # Update existing values
    if grep -q "VITE_SMARTCONTRACT_CODE_ID=" "$ENV_LOCAL_FILE"; then
        sed -i.bak "s|VITE_SMARTCONTRACT_CODE_ID=.*|VITE_SMARTCONTRACT_CODE_ID=$CODE_ID|" "$ENV_LOCAL_FILE"
    else
        echo "VITE_SMARTCONTRACT_CODE_ID=$CODE_ID" >> "$ENV_LOCAL_FILE"
    fi
    
    # Keep VITE_SMARTCONTRACT_ID for backward compatibility (also set to CODE_ID)
    if grep -q "VITE_SMARTCONTRACT_ID=" "$ENV_LOCAL_FILE"; then
        sed -i.bak "s|VITE_SMARTCONTRACT_ID=.*|VITE_SMARTCONTRACT_ID=$CODE_ID|" "$ENV_LOCAL_FILE"
    else
        echo "VITE_SMARTCONTRACT_ID=$CODE_ID" >> "$ENV_LOCAL_FILE"
    fi
    
    if grep -q "VITE_NETWORK=" "$ENV_LOCAL_FILE"; then
        sed -i.bak "s|VITE_NETWORK=.*|VITE_NETWORK=$NETWORK|" "$ENV_LOCAL_FILE"
    else
        echo "VITE_NETWORK=$NETWORK" >> "$ENV_LOCAL_FILE"
    fi
    
    if grep -q "VITE_CHAIN_ID=" "$ENV_LOCAL_FILE"; then
        sed -i.bak "s|VITE_CHAIN_ID=.*|VITE_CHAIN_ID=$CHAIN_ID|" "$ENV_LOCAL_FILE"
    else
        echo "VITE_CHAIN_ID=$CHAIN_ID" >> "$ENV_LOCAL_FILE"
    fi
    
    if grep -q "VITE_RPC_URL=" "$ENV_LOCAL_FILE"; then
        sed -i.bak "s|VITE_RPC_URL=.*|VITE_RPC_URL=$RPC_URL|" "$ENV_LOCAL_FILE"
    else
        echo "VITE_RPC_URL=$RPC_URL" >> "$ENV_LOCAL_FILE"
    fi
    
    if grep -q "VITE_REST_URL=" "$ENV_LOCAL_FILE"; then
        sed -i.bak "s|VITE_REST_URL=.*|VITE_REST_URL=$REST_URL|" "$ENV_LOCAL_FILE"
    else
        echo "VITE_REST_URL=$REST_URL" >> "$ENV_LOCAL_FILE"
    fi
    
    rm -f "$ENV_LOCAL_FILE.bak"
else
    # Create new file
    cat > "$ENV_LOCAL_FILE" <<EOF
# Safrimba Smart Contract Configuration
# Generated by deploy script on $(date)
# CODE ID will be used by frontend to instantiate new contract instances for each circle

VITE_SMARTCONTRACT_CODE_ID=$CODE_ID
VITE_SMARTCONTRACT_ID=$CODE_ID
VITE_NETWORK=$NETWORK
VITE_CHAIN_ID=$CHAIN_ID
VITE_RPC_URL=$RPC_URL
VITE_REST_URL=$REST_URL
EOF
fi

echo -e "Saved to: ${YELLOW}$ENV_LOCAL_FILE${NC}"

# Also save deployment info to contract directory
echo -e "\n${GREEN}Saving deployment info...${NC}"
DEPLOYMENT_INFO="$CONTRACT_DIR/deployment-$NETWORK.json"
CRATE_VERSION=$(grep -m1 '^version' "$CONTRACT_DIR/Cargo.toml" | cut -d'"' -f2)
WASM_SHA256=$( (shasum -a 256 "$OPTIMIZED_WASM" 2>/dev/null || sha256sum "$OPTIMIZED_WASM") | cut -d' ' -f1)
cat > "$DEPLOYMENT_INFO" <<EOF
{
  "network": "$NETWORK",
  "chainId": "$CHAIN_ID",
  "codeId": "$CODE_ID",
  "apiVersion": ${API_VERSION:-5},
  "contractVersion": "$CRATE_VERSION",
  "wasmSha256": "$WASM_SHA256",
  "adminAddress": "$ADMIN_ADDRESS",
  "platformFeePercent": $PLATFORM_FEE_PERCENT,
  "platformAddress": "$PLATFORM_ADDRESS",
  "deployedAt": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "wasmFile": "$(basename $OPTIMIZED_WASM)",
  "note": "Contract instances will be created by the frontend for each circle"
}
EOF

echo -e "Deployment info saved to: ${YELLOW}$DEPLOYMENT_INFO${NC}"

# Summary
echo -e "\n${GREEN}=== Deployment Summary ===${NC}"
echo -e "Network: ${YELLOW}$NETWORK${NC}"
echo -e "Code ID: ${GREEN}$CODE_ID${NC}"
echo -e "Admin Address: ${YELLOW}$ADMIN_ADDRESS${NC}"
echo -e "Platform Fee: ${YELLOW}$PLATFORM_FEE_PERCENT${NC} basis points (1% = 100)"
echo -e "\n${GREEN}Contract code uploaded successfully!${NC}"
echo -e "${YELLOW}Existing circles are NOT migrated. To upgrade one, run:${NC}"
echo -e "  ${YELLOW}./scripts/deploy.sh migrate $NETWORK <contract_address> $CODE_ID${NC}"
echo -e "Frontend .env file updated: ${YELLOW}$ENV_LOCAL_FILE${NC}"
echo -e "\n${YELLOW}Next (PLAN_V5 T11):${NC}"
echo -e "  - add ${GREEN}$CODE_ID${NC} to VITE_V5_CODE_IDS (frontend build) and SAFRIMBA_CODE_IDS (jobs/API env)"
echo -e "  - jobs unit: WORKER_ROLE=pulse (or all + PULSE_SIGNER=true); API: observer only"
echo -e "  - nginx -t && reload (stream, X-Forwarded-For, limits, CSP); then the T12 checklist"

