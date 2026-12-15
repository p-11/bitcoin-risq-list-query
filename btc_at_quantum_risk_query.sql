-- ============================================================================
-- QUERY OVERVIEW
-- ============================================================================
-- Purpose: Identify Bitcoin addresses with exposed public keys and their balances
-- Output: List of quantum-vulnerable addresses and their unspent balances
--
-- Performance Note: This query uses table partitioning on block_timestamp_month
-- to reduce the amount of data scanned and query costs.

-- ============================================================================
-- USAGE EXAMPLES AND CONFIGURATION
-- ============================================================================
-- USAGE SCENARIOS:
--
--   1. Initial Analysis (First 100k blocks):
--      SET cutoff_month = '2011-01-01', cutoff_block = 100000
--
--   2. Full Dataset Analysis (as of August 2025):
--      SET cutoff_month = '2025-12-12', cutoff_block = 950000
--
-- CONFIGURATION VARIABLES:
DECLARE cutoff_month DATE DEFAULT '2011-01-01';        -- Partition filter (adjust for time range)
DECLARE cutoff_block INT64 DEFAULT 100000;            -- Block number filter (set high for full dataset)

-- ============================================================================
-- OUTPUT TABLE CONFIGURATION
-- ============================================================================
-- Purpose: Define the destination table for query results
-- Note: Update the table reference below with your specific project and dataset
CREATE OR REPLACE TABLE `your-project.your_dataset.your_table_name` AS

-- ============================================================================
-- IDENTIFY ADDRESSES POTENTIALLY EXPOSED BY ADDRESS REUSE
-- ============================================================================
-- Purpose: Find addresses that use script types requiring pubkey revelation on spend
-- Details: 
--   - Includes address types: P2PKH, P2WPKH, P2SH, P2WSH.
--   - Only considers transactions up to specified cutoff block/month
-- Output: For each qualifying output:
--   - transaction_hash: Hash of the transaction containing the output
--   - index: Position of the output in the transaction (zero-based)
--   - address: The Bitcoin address associated with the output
WITH addresses_potentially_exposed_on_spend AS (
  SELECT
    transaction.hash AS transaction_hash,
    output_index AS index,
    output_address AS address
  FROM
    `bigquery-public-data.crypto_bitcoin.transactions` transaction
  CROSS JOIN
    UNNEST(transaction.outputs) AS output WITH OFFSET AS output_index
  CROSS JOIN
    UNNEST(output.addresses) AS output_address
  WHERE
    transaction.block_timestamp_month <= cutoff_month
    AND transaction.block_number <= cutoff_block
    AND output.type IN (
      'pubkeyhash',
      'witness_v0_keyhash',
      'witness_v0_scripthash',
      'witness_unknown',
      'scripthash'
    )
),

-- ============================================================================
-- IDENTIFY ALL SPENT OUTPUTS
-- ============================================================================
-- Purpose: Identify all spent outputs
-- Details:
--   - Links spending transactions to their corresponding outpoints
--   - Avoids UNNEST(input.addresses) so spent inputs with empty address arrays
--     are never dropped and spent multisig inputs do not duplicate join keys
--   - Maintains the same cutoff constraints for consistency
-- Output: For each spent output:
--   - spent_transaction_hash: Hash of the transaction being spent
--   - spent_output_index: Index of the output being spent
spent_outputs AS (
  SELECT DISTINCT
    input.spent_transaction_hash AS spent_transaction_hash,
    input.spent_output_index AS spent_output_index
  FROM
    `bigquery-public-data.crypto_bitcoin.transactions` transaction
  CROSS JOIN
    UNNEST(transaction.inputs) AS input
  WHERE
    transaction.block_timestamp_month <= cutoff_month
    AND transaction.block_number <= cutoff_block
    AND input.spent_transaction_hash IS NOT NULL
),

-- ============================================================================
-- IDENTIFY CONFIRMED ADDRESSES THAT EXPOSED THEIR PUBLIC KEY VIA SPENDING
-- ============================================================================
-- Purpose: Find all addresses that have definitely exposed their public keys
-- Details:
--   - Each Bitcoin address corresponds to exactly one public key
--   - Any spend from an address reveals its public key
--   - Once revealed, the public key is exposed for all outputs of that address
--   - Uses DISTINCT to eliminate duplicate address entries
-- Output: For each exposed address:
--   - address: The Bitcoin address that has revealed its public key through any spend
addresses_exposed_by_spend AS (
  SELECT DISTINCT
    potential.address
  FROM
    addresses_potentially_exposed_on_spend potential
  JOIN
    spent_outputs spent
  ON
    potential.transaction_hash = spent.spent_transaction_hash
    AND potential.index = spent.spent_output_index
),

-- ============================================================================
-- IDENTIFY ADDRESSES WITH PUBLIC KEYS IN OUTPUT SCRIPTS
-- ============================================================================
-- Purpose: Find addresses from scripts that expose public keys in the output (no spend needed)
-- Details:
--   - Includes three script types that expose keys immediately:
--     1. P2PK (Pay to Public Key)
--     2. P2MS (Bare Multi-Signature)
--     3. P2TR (Pay to Taproot)
--   - These addresses are quantum-vulnerable from the moment of creation
--   - Unnesting P2MS addresses here ensures any key exposed inside a bare multisig
--     is also flagged if it receives funds on a separate single-address output
--   - Uses same cutoff constraints as other sections
-- Output: For each output with exposed public key:
--   - address: The Bitcoin address derived from the exposed public key
--   - Note: For P2PK and P2MS, addresses are shown in P2PKH format since these
--     script types don't have their own address format.
addresses_exposed_by_script_type AS (
  SELECT DISTINCT
    output_address AS address
  FROM
    `bigquery-public-data.crypto_bitcoin.transactions` transaction
  CROSS JOIN
    UNNEST(transaction.outputs) AS output
  CROSS JOIN
    UNNEST(output.addresses) AS output_address
  WHERE
    transaction.block_timestamp_month <= cutoff_month
    AND transaction.block_number <= cutoff_block
    AND output.type IN (
      'pubkey',
      'multisig',
      'witness_v1_taproot'
    )
),

-- ============================================================================
-- COMBINE ALL EXPOSED ADDRESSES
-- ============================================================================
-- Purpose: Create a complete set of all addresses that have exposed public keys
-- Details:
--   - Combines addresses from both spend revelation and quantum-vulnerable script types
--   - Uses UNION DISTINCT to ensure each exposed address appears once
--   - Creates final reference list for balance calculation
-- Output: For each unique exposed address:
--   - address: The Bitcoin address that has exposed its public key (either through spending or script type)
quantum_vulnerable_addresses AS (
  SELECT address FROM addresses_exposed_by_spend
  UNION DISTINCT
  SELECT address FROM addresses_exposed_by_script_type
),

-- ============================================================================
-- IDENTIFY ALL UNSPENT OUTPUTS
-- ============================================================================
-- Purpose: Find all unspent transaction outputs (UTXOs) within our analysis window
-- Details:
--   - Kept at the UTXO level (one row per outpoint) prior to balance summation
--     so bare M-of-N multisig outputs are not duplicated N times across pubkeys
--   - Preserves each UTXO's actual locking script_type for accurate breakdowns
--   - Uses partitioned approach for better performance
-- Output: For each unspent transaction output:
--   - value: Amount of bitcoin in the output (in satoshis)
--   - script_type: Locking script type of this unspent output
--   - addresses: Array of addresses associated with this output
all_outputs AS (
  SELECT
    transaction.hash AS transaction_hash,
    output_index AS output_index,
    output.value,
    output.type AS script_type,
    output.addresses
  FROM
    `bigquery-public-data.crypto_bitcoin.transactions` transaction
  CROSS JOIN
    UNNEST(transaction.outputs) AS output WITH OFFSET AS output_index
  WHERE
    transaction.block_timestamp_month <= cutoff_month
    AND transaction.block_number <= cutoff_block
),

unspent_outputs AS (
  SELECT
    outputs.value,
    outputs.script_type,
    outputs.addresses
  FROM
    all_outputs outputs
  LEFT JOIN
    spent_outputs spent
    ON  outputs.transaction_hash = spent.spent_transaction_hash
    AND outputs.output_index = spent.spent_output_index
  WHERE
    spent.spent_transaction_hash IS NULL
),

-- ============================================================================
-- CALCULATE BALANCES FOR EXPOSED ADDRESSES
-- ============================================================================
-- Purpose: Sum the unspent balances for all exposed outputs without double-counting
-- Details:
--   - Single-address UTXOs are joined against the deduplicated exposed address set
--     and attributed to each UTXO's actual locking script_type (avoiding arbitrary
--     alphabetical tie-breaking when one key appears across P2PK/P2PKH/P2MS)
--   - Multi-address bare multisig (P2MS) UTXOs are inherently exposed and counted
--     exactly once per UTXO under a deterministic sorted composite identifier
--     ('multisig:<addr1>,<addr2>,...') rather than N times across unnested keys
-- Output: For each exposed address (or bare multisig keyset) and script type:
--   - address: The Bitcoin address or canonical bare-multisig keyset identifier
--   - balance: Total sum of unspent outputs (in satoshis)
--   - script_type: Locking script type of the unspent outputs
unspent_exposed_outputs AS (
  SELECT
    unspent.addresses[SAFE_OFFSET(0)] AS address,
    unspent.value,
    unspent.script_type
  FROM
    unspent_outputs AS unspent
  JOIN
    quantum_vulnerable_addresses AS qva
    ON unspent.addresses[SAFE_OFFSET(0)] = qva.address
  WHERE
    ARRAY_LENGTH(unspent.addresses) = 1

  UNION ALL

  SELECT
    CONCAT(
      'multisig:',
      ARRAY_TO_STRING(
        ARRAY(SELECT addr FROM UNNEST(unspent.addresses) AS addr ORDER BY addr),
        ','
      )
    ) AS address,
    unspent.value,
    unspent.script_type
  FROM
    unspent_outputs AS unspent
  WHERE
    ARRAY_LENGTH(unspent.addresses) > 1
    AND unspent.script_type = 'multisig'
),

quantum_vulnerable_addresses_with_metadata AS (
  SELECT
    address,
    SUM(value) AS balance,
    script_type
  FROM
    unspent_exposed_outputs
  GROUP BY
    address,
    script_type
)

-- ============================================================================
-- GENERATE FINAL RESULTS
-- ============================================================================
-- Purpose: Output addresses with exposed public keys that have non-zero balances
-- Details:
--   - Filters out zero-balance addresses
--   - Orders results by balance (highest first)
-- Output: For each at-risk address (ordered by balance):
--   - address: The Bitcoin address that has exposed its public key
--   - balance: Total unspent amount controlled by this address (in satoshis)
SELECT
    address,
    balance,
    script_type
FROM
    quantum_vulnerable_addresses_with_metadata
WHERE
    balance > 0
ORDER BY
    balance DESC;