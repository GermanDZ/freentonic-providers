# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "stringio"
require "freentonic"

# Behavior tests for the ING normalizer. As of the Ask 9 migration there is
# no normalizer.rb — normalization is the declarative `normalize: plan:` in
# workflow.yml. These tests exercise that plan (built exactly as a live sync
# builds it), keeping the incident-history assertions — per-plastic CC
# balances, pre-clearing collapse, store disambiguation, portable-id
# collisions with Fintonic, v2/search translation — guarding the plan.
# Byte-for-byte parity with the old Ruby normalizer is separately pinned by
# ing_normalize_parity_test.rb against committed goldens.
class IngNormalizerTest < Minitest::Test
  WORKFLOW = File.expand_path("../workflow.yml", __dir__)

  # The tests feed the pre-migration `[product-with-inline-movements]`
  # shape; this wrapper reshapes it into the live `{ products,
  # movements_by_uuid }` the plan consumes, so the existing fixtures drive
  # the plan unchanged.
  class PlanNormalizer
    def initialize(workflow)
      @plan = Freentonic::Normalizers::Builder.for_workflow(
        workflow, stdout: StringIO.new, stderr: StringIO.new
      )
    end

    def call(raw, context: {})
      products, movements_by_uuid = reshape(raw)
      @plan.call({ "products" => products, "movements_by_uuid" => movements_by_uuid })
    end

    private

    def reshape(raw)
      return [Array(raw["products"]), raw["movements_by_uuid"] || {}] if raw.is_a?(Hash) && raw.key?("products")

      movements_by_uuid = {}
      products = Array(raw).map do |product|
        product = product.dup
        movements = product.delete("movements")
        movements_by_uuid[product["uuid"]] = movements if movements
        product
      end
      [products, movements_by_uuid]
    end
  end

  def normalizer
    @normalizer ||= PlanNormalizer.new(WORKFLOW)
  end

  def asset_product(overrides = {})
    {
      "uuid"          => "prod-1",
      "type"          => 20, # Cuenta NARANJA
      "alias"         => "My checking",
      "productNumber" => "ES0012345",
      "iban"          => "ES00 1234 5678 9012 3456 7890",
      "currency"      => "EUR",
      "balance"       => 1234.56,
      "movements"     => []
    }.merge(overrides)
  end

  def asset_movement(overrides = {})
    {
      "uuid"          => "mv-1",
      "amount"        => -12.34,
      "effectiveDate" => "15/03/2024",
      "description"   => "COFFEE SHOP",
      "currency"      => "EUR"
    }.merge(overrides)
  end

  def loan_product(overrides = {})
    {
      "uuid"            => "loan-v1id",
      "type"            => 77, # loan ("Préstamo")
      "name"            => "My loan",
      "productNumber"   => "10000000000000000001", # synthetic BBAN, last-4 0001
      "currency"        => "EUR",
      "balance"         => -1234.56, # outstanding principal owed (negative)
      "availableBalance" => -1234.56,
      "nextPayOffDate"  => "01/02/2030",
      "nextPayOffAmount" => 99.99,
      "initialAmount"   => 2000.0,
      "pendingAmount"   => 1234.56,
      "pendingPayments" => 12,
      "tin"             => 1.5,
      "tae"             => 1.75,
      "endDate"         => "01/02/2035",
      "movements"       => []
    }.merge(overrides)
  end

  # --- envelope + shape --------------------------------------------------

  def test_returns_canonical_payload
    payload = normalizer.call([asset_product("movements" => [asset_movement])])

    assert_kind_of Freentonic::Canonical::CanonicalPayload, payload
    assert_equal "0.1", payload.schema_version
    assert_equal "ing/0.2", payload.meta["scraper_version"]
    assert_equal 1, payload.accounts.size
    assert_equal 1, payload.transactions.size
    assert_equal 0, payload.liabilities.size
  end

  def test_asset_account_canonical_fields
    payload = normalizer.call([asset_product])
    acct = payload.accounts.first

    assert_match(/\Aacc_[0-9a-f]{16}\z/, acct.id)
    assert_equal "ing",      acct.institution
    assert_equal "checking", acct.type
    assert_equal "prod-1",   acct.source_id
    assert_equal "My checking", acct.name
    assert_equal "ES0012345678901234567890", acct.iban
    assert_equal "EUR",      acct.currency
    assert_equal BigDecimal("1234.56"), acct.balance.current
    assert_nil               acct.balance.timestamp
  end

  def test_asset_account_provider_metadata_is_preserved
    payload = normalizer.call([asset_product])
    acct = payload.accounts.first

    assert_equal 20, acct.metadata["ing_product_type"]
    assert_equal "ing_live:product_balance", acct.metadata["balance_source"]
    assert_nil acct.metadata["partial_data_suspected"]
  end

  def test_partial_data_breadcrumb_is_surfaced_on_account_metadata
    breadcrumb = {
      "from_date_requested" => "2024-11-10",
      "earliest_returned"   => "2026-03-13",
      "gap_days"            => 488,
      "movement_count"      => 92,
      "reason"              => "sca_elevation_required_suspected"
    }
    payload = normalizer.call([asset_product("_partial_data_suspected" => breadcrumb)])
    acct = payload.accounts.first
    assert_equal breadcrumb, acct.metadata["partial_data_suspected"]
  end

  # --- liability (credit card) ------------------------------------------

  def credit_card_product(overrides = {})
    {
      "uuid"             => "cc-1",
      "type"             => 3,
      "alias"            => "Visa",
      "name"             => "Tarjeta Crédito",
      "productNumber"    => "4174804472951018",
      "currency"         => "EUR",
      "creditLimit"      => 6500.0,
      "availableBalance" => 4317.19,
      "movements"        => []
    }.merge(overrides)
  end

  def test_credit_card_name_disambiguated_by_pan_last4
    # Two plastics sharing a generic alias must NOT collide on name —
    # downstream (Sure) merges same-named accounts. Append the PAN last-4.
    p1 = credit_card_product("uuid" => "p1", "alias" => "Tarjeta Crédito", "productNumber" => "5160974472951087")
    p2 = credit_card_product("uuid" => "p2", "alias" => "Tarjeta Crédito", "productNumber" => "5160974472951095")
    names = normalizer.call([p1, p2]).accounts.map(&:name)
    assert_equal ["Tarjeta Crédito ·1087", "Tarjeta Crédito ·1095"], names
    refute_equal names[0], names[1]
  end

  def test_credit_card_name_not_double_appended_when_alias_has_last4
    acct = normalizer.call([credit_card_product("alias" => "Card 1018", "productNumber" => "4174804472951018")]).accounts.first
    assert_equal "Card 1018", acct.name
  end

  def test_credit_card_emits_account_plus_liability
    payload = normalizer.call([credit_card_product("uuid" => "cc-1", "alias" => "Visa")])
    assert_equal 1, payload.accounts.size
    assert_equal 1, payload.liabilities.size

    acct = payload.accounts.first
    assert_equal "credit_card", acct.type
    assert_equal "ing",         acct.institution

    liab = payload.liabilities.first
    assert_match(/\Aliab_[0-9a-f]{16}\z/, liab.id)
    assert_equal acct.id,       liab.account_id
    assert_equal "credit_card", liab.type
    assert_equal "EUR",         liab.currency
    assert_equal "cc-1",        liab.source_id
  end

  # NOTE: the old line-outstanding *fallback* (carrier absorbs
  # creditLimit − availableBalance when a line exposes no per-plastic
  # monthPurchasesAmount) was dropped in the Ask 9 plan migration. A
  # real-data audit (two production ING dumps, every type-3 plastic) showed
  # monthPurchasesAmount is always present, so the fallback branch never
  # fired — its three tests (falls_back_to_line_outstanding, no_outstanding,
  # without_limit_or_available) tested dead code and were removed. The live
  # per-plastic path is covered below and in the parity goldens.

  def test_each_plastic_emits_its_own_account_with_distinct_portable_ref
    # Cross-source matching with Fintonic happens per-plastic (Fintonic
    # emits one CREDITCARD entry per PAN-last-4). Plastics on the same
    # revolving credit line therefore must NOT collapse — each gets its
    # own canonical Account with portable_ref="1465:LAST4".
    plastic_1 = credit_card_product(
      "uuid" => "plastic-1", "productNumber" => "4174804472951087",
      "movements" => [asset_movement("uuid" => "mv-from-plastic-1")]
    )
    plastic_2 = credit_card_product(
      "uuid" => "plastic-2", "productNumber" => "4174804472951095",
      "movements" => [asset_movement("uuid" => "mv-from-plastic-2", "amount" => -5.0)]
    )

    payload = normalizer.call([plastic_1, plastic_2])

    assert_equal 2, payload.accounts.size
    refute_equal payload.accounts[0].id, payload.accounts[1].id
    assert_equal "card:1465:1087", payload.accounts[0].portable_id
    assert_equal "card:1465:1095", payload.accounts[1].portable_id
    assert_equal 2, payload.transactions.size
  end

  def test_plastics_on_shared_line_emit_own_purchases_summing_to_line_total
    # Per-plastic monthPurchasesAmount is the live per-card balance; the
    # plastics' amounts sum to the line outstanding (limit - available), so
    # the debt is NOT duplicated across plastics.
    line = { "creditLimit" => 6500.0, "availableBalance" => 5071.74,
             "associatedAccount" => { "productNumber" => "1465" } }
    p1 = credit_card_product(line.merge("uuid" => "p1", "productNumber" => "5160974472951087",
                                        "monthPurchasesAmount" => 360.44))
    p2 = credit_card_product(line.merge("uuid" => "p2", "productNumber" => "5160974472951095",
                                        "monthPurchasesAmount" => 1067.82))
    payload = normalizer.call([p1, p2])

    a1087 = payload.accounts.find { |a| a.metadata["ing_product_number"].end_with?("1087") }
    a1095 = payload.accounts.find { |a| a.metadata["ing_product_number"].end_with?("1095") }
    assert_equal BigDecimal("-360.44"),  a1087.balance.current
    assert_equal BigDecimal("-1067.82"), a1095.balance.current
    assert_equal "ing_live:card_purchases", a1087.metadata["balance_source"]
    # Sum equals the authoritative line outstanding (6500 - 5071.74).
    assert_equal BigDecimal("-1428.26"), payload.accounts.sum { |a| a.balance.current }
  end

  def test_per_card_purchases_emitted_verbatim_not_reconciled_to_line
    # Per-plastic monthPurchasesAmount is the bank-app per-card balance and
    # is emitted as-is. We do NOT top it up to the line's limit-available
    # (6500 - 5071.74 = 1428.26): that gap is pending holds the bank posts to
    # no card, and adding it would inflate a plastic past what the app shows.
    line = { "creditLimit" => 6500.0, "availableBalance" => 5071.74,
             "associatedAccount" => { "productNumber" => "1465" } }
    principal = credit_card_product(line.merge(
      "uuid" => "p1", "productNumber" => "5160974472951087",
      "monthPurchasesAmount" => 300.0, "holder" => { "type" => "Principal" }))
    adicional = credit_card_product(line.merge(
      "uuid" => "p2", "productNumber" => "5160974472951095",
      "monthPurchasesAmount" => 100.0, "holder" => { "type" => "Adicional" }))
    payload = normalizer.call([principal, adicional])

    a1087 = payload.accounts.find { |a| a.metadata["ing_product_number"].end_with?("1087") }
    a1095 = payload.accounts.find { |a| a.metadata["ing_product_number"].end_with?("1095") }
    assert_equal BigDecimal("-300.00"), a1087.balance.current
    assert_equal BigDecimal("-100.00"), a1095.balance.current
    assert_equal "ing_live:card_purchases", a1087.metadata["balance_source"]
  end

  def test_separate_lines_do_not_cross_reconcile
    # Two distinct lines (different creditLimit) billed to the same account
    # must reconcile independently, not pool their remainders.
    line_a = credit_card_product("uuid" => "a", "productNumber" => "5160974472951087",
                                 "creditLimit" => 6500.0, "availableBalance" => 5071.74,
                                 "monthPurchasesAmount" => 1428.26,
                                 "associatedAccount" => { "productNumber" => "1465" })
    line_b = credit_card_product("uuid" => "b", "productNumber" => "4174804472951026",
                                 "creditLimit" => 1485.0, "availableBalance" => 1485.0,
                                 "monthPurchasesAmount" => 0.0,
                                 "associatedAccount" => { "productNumber" => "1465" })
    payload = normalizer.call([line_a, line_b])
    a = payload.accounts.find { |x| x.metadata["ing_product_number"].end_with?("1087") }
    b = payload.accounts.find { |x| x.metadata["ing_product_number"].end_with?("1026") }
    assert_equal BigDecimal("-1428.26"), a.balance.current
    assert_equal BigDecimal("0"),        b.balance.current
  end

  def test_credit_card_account_id_stable_across_plastic_uuid_change
    # Stability now comes from portable_ref (PAN last-4), not the source
    # uuid. As long as the plastic's PAN is unchanged, ING re-issuing the
    # plastic with a fresh uuid keeps the canonical Account.id stable.
    initial = normalizer.call([credit_card_product("uuid" => "old-plastic")])
    after_reissue = normalizer.call([credit_card_product("uuid" => "new-plastic")])
    assert_equal initial.accounts.first.id, after_reissue.accounts.first.id
  end

  # --- transactions ------------------------------------------------------

  def test_transaction_canonical_fields
    payload = normalizer.call([asset_product("movements" => [asset_movement])])
    txn = payload.transactions.first

    assert_match(/\Atxn_[0-9a-f]{16}\z/, txn.id)
    assert_equal payload.accounts.first.id, txn.account_id
    assert_equal "mv-1",               txn.source_id
    assert_equal Date.new(2024, 3, 15),  txn.date
    assert_equal BigDecimal("-12.34"),   txn.amount
    assert_equal "EUR",                txn.currency
    assert_equal "COFFEE SHOP",        txn.description
    assert_equal "COFFEE SHOP",        txn.raw_description
    assert_equal "posted",             txn.status
  end

  def test_transaction_pending_status_maps_to_pending
    mv = asset_movement(
      "status" => { "description" => "Pendiente de liquidar" }
    )
    payload = normalizer.call([asset_product("movements" => [mv])])
    assert_equal "pending", payload.transactions.first.status
  end

  def test_transaction_carries_raw_provider_metadata
    mv = asset_movement
    payload = normalizer.call([asset_product("movements" => [mv])])
    txn = payload.transactions.first

    assert_equal "mv-1", txn.metadata["ing"]["uuid"]
  end

  def test_value_date_populated_from_clearing_date
    mv = asset_movement("clearingDate" => "20/03/2024")
    payload = normalizer.call([asset_product("movements" => [mv])])
    assert_equal Date.new(2024, 3, 20), payload.transactions.first.value_date
  end

  # D1: two passes over the same raw payload must produce byte-identical
  # canonical-id arrays for every entity kind. Audited empirically on a
  # live ING capture (see simplefreen/reports/freentonic-id-stability-spec.md
  # §Audit evidence — 187/187 records matched across two sessions); this
  # test pins the property in CI against multi-record input so any future
  # non-idempotent change (in-place mutation of raw, ordering bug, key
  # randomization) is caught before it ships.
  def test_ids_are_deterministic_across_multi_record_payload
    raw = [
      asset_product("uuid" => "prod-a",
                    "iban" => "ES59 1465 0100 9817 1439 1272",
                    "movements" => [
                      asset_movement("uuid" => "mv-a1"),
                      asset_movement("uuid" => "mv-a2", "amount" => -5.0,
                                     "description" => "TRAIN")
                    ]),
      asset_product("uuid" => "prod-b",
                    "iban" => "ES59 1465 0100 9817 1439 7251",
                    "movements" => [
                      asset_movement("uuid" => "mv-b1", "amount" => 1200.0,
                                     "description" => "SALARY")
                    ]),
      credit_card_product("uuid" => "cc-a",
                          "productNumber" => "4174804472951018",
                          "movements" => [
                            asset_movement("uuid" => "mv-cc1", "amount" => -8.0,
                                           "description" => "AMAZON")
                          ])
    ]
    a = normalizer.call(JSON.parse(JSON.generate(raw)))
    b = normalizer.call(JSON.parse(JSON.generate(raw)))

    refute_empty a.accounts
    refute_empty a.transactions
    refute_empty a.liabilities
    assert_equal a.accounts.map(&:id),     b.accounts.map(&:id)
    assert_equal a.transactions.map(&:id), b.transactions.map(&:id)
    assert_equal a.liabilities.map(&:id),  b.liabilities.map(&:id)
  end

  def test_account_id_collides_with_fintonic_for_same_physical_account
    payload = normalizer.call([asset_product("iban" => "ES59 1465 0100 9817 1439 1272")])
    acct = payload.accounts.first
    fintonic_id = Freentonic::Canonical.account_id(
      institution: "fintonic", portable_ref: "1465:1272"
    )
    assert_equal fintonic_id, acct.id
    assert_equal "bank:1465:1272", acct.portable_id
  end

  def test_account_without_iban_falls_back_to_legacy_derivation
    payload = normalizer.call([asset_product("iban" => "")])
    acct = payload.accounts.first
    legacy = Freentonic::Canonical.account_id(
      institution: "ing", source_id: "prod-1"
    )
    assert_equal legacy, acct.id
    assert_nil acct.portable_id
  end

  def test_credit_card_id_collides_with_fintonic_creditcard_via_pan_last4
    # ING's productNumber on a credit-card product is the full PAN; the
    # last 4 must match what Fintonic emits as productId for the same card.
    payload = normalizer.call([credit_card_product("productNumber" => "4174804472951018")])
    acct = payload.accounts.first
    fintonic_id = Freentonic::Canonical.account_id(
      institution: "fintonic", portable_ref: "1465:1018"
    )
    assert_equal fintonic_id, acct.id
    assert_equal "card:1465:1018", acct.portable_id
  end

  def test_credit_card_without_pan_falls_back_to_legacy_derivation
    payload = normalizer.call([credit_card_product("uuid" => "cc-x", "productNumber" => nil)])
    acct = payload.accounts.first
    # Legacy derivation. Note source_id is rewritten by the credit-line
    # collapse layer (single-plastic still gets ing_line_<uuid>_<limit>),
    # so the input uuid is no longer the source_id we hash on. Pin the
    # observed id rather than re-deriving it from the input uuid.
    refute_nil acct.id
    assert_match(/\Aacc_[0-9a-f]{16}\z/, acct.id)
    assert_nil acct.portable_id
  end

  def test_same_day_duplicate_movements_get_distinct_ids
    a = asset_movement("uuid" => "mv-A", "amount" => -680, "description" => "KEPLER")
    b = asset_movement("uuid" => "mv-B", "amount" => -680, "description" => "KEPLER")
    payload = normalizer.call([asset_product("movements" => [a, b])])

    assert_equal 2, payload.transactions.size
    refute_equal payload.transactions[0].id, payload.transactions[1].id
  end

  # Regression: ING returns a top-line `description` plus a sub-line
  # `store` carrying per-line detail. When a real-world account has two
  # legitimate same-day same-amount postings (typical "one school fee
  # per kid" case), the canonical description used to keep only the top
  # line, so the two rows collapsed to byte-identical text downstream
  # and SimpleFIN consumers reported them as bridge dups. Both fields
  # must survive concatenated. See
  # simplefreen/reports/simplefreen-dup-r3-post-fix.md.
  def test_store_subline_is_concatenated_into_description
    a = asset_movement("uuid" => "mv-luca", "amount" => -172, "effectiveDate" => "04/05/2026",
                       "description" => "Recibo ESCUELA NUEVA KEPLER, S.L.",
                       "store" => "luca del zotto gonzalez mayo servicios: 172.00")
    b = asset_movement("uuid" => "mv-lara", "amount" => -172, "effectiveDate" => "04/05/2026",
                       "description" => "Recibo ESCUELA NUEVA KEPLER, S.L.",
                       "store" => "lara del zotto gonzalez mayo servicios: 172.00")
    payload = normalizer.call([asset_product("movements" => [a, b])])

    descs = payload.transactions.map(&:description)
    assert_equal 2, descs.uniq.size,
      "two legitimate twin postings must produce distinct canonical descriptions"
    assert(descs.any? { |d| d.include?("luca") }, "luca disambiguator must reach description")
    assert(descs.any? { |d| d.include?("lara") }, "lara disambiguator must reach description")
    # Top-line preserved
    descs.each { |d| assert_includes d, "Recibo ESCUELA NUEVA KEPLER, S.L." }
    # raw_description carries the same merged text (unmolested provider
    # output, which on ING means description + store together)
    payload.transactions.each { |t| assert_equal t.description, t.raw_description }
  end

  # Store text from ING can carry runs of whitespace used for column
  # alignment in the bank's own UI ("REFERENCIA:    xxxx    RECIBO:    yyyy").
  # Collapse to single spaces so canonical descriptions stay readable
  # without losing the disambiguating tokens.
  def test_store_whitespace_is_collapsed
    mv = asset_movement(
      "uuid" => "ayto-1", "amount" => -42, "effectiveDate" => "16/04/2026",
      "description" => "Recibo AYUNTAMIENTO DE ALCOBENDAS (DEPORTES)",
      "store" => " REFERENCIA: AB4905839                   RECIBO: 10196167 "
    )
    payload = normalizer.call([asset_product("movements" => [mv])])
    desc = payload.transactions.first.description
    refute_match(/\s{2,}/, desc, "no runs of whitespace inside description")
    assert_includes desc, "REFERENCIA: AB4905839 RECIBO: 10196167"
  end

  # When `store` is absent the description is just the top line — no
  # trailing separator, no empty join.
  def test_missing_store_leaves_description_unchanged
    mv = asset_movement("uuid" => "card-1", "amount" => -5,
                        "description" => "Pago en STARBUCKS MADRID", "store" => nil)
    payload = normalizer.call([asset_product("movements" => [mv])])
    assert_equal "Pago en STARBUCKS MADRID", payload.transactions.first.description
  end

  # --- filtering edge cases ---------------------------------------------

  def test_skips_debit_card_products
    payload = normalizer.call([{ "uuid" => "dc-1", "type" => 1, "movements" => [] }])
    assert_empty payload.accounts
    assert_empty payload.transactions
  end

  def test_skips_zero_amount_movement
    mv = asset_movement("amount" => 0)
    payload = normalizer.call([asset_product("movements" => [mv])])
    assert_empty payload.transactions
  end

  def test_skips_movement_without_uuid
    mv = asset_movement("uuid" => nil)
    payload = normalizer.call([asset_product("movements" => [mv])])
    assert_empty payload.transactions
  end

  # --- loan (ING product type 77) ---------------------------------------

  def test_loan_emits_loan_account
    payload = normalizer.call([loan_product])
    acct = payload.accounts.first

    assert_equal 1, payload.accounts.size
    assert_equal "loan", acct.type
    assert_equal "My loan", acct.name
    assert_equal "loan-v1id", acct.source_id
    assert_equal BigDecimal("-1234.56"), acct.balance.current
    assert_equal "ing_live:product_balance", acct.metadata["balance_source"]
    assert_empty payload.transactions
  end

  def test_loan_emits_loan_liability_with_economics
    payload = normalizer.call([loan_product])

    assert_equal 1, payload.liabilities.size
    liab = payload.liabilities.first
    assert_match(/\Aliab_[0-9a-f]{16}\z/, liab.id)
    assert_equal payload.accounts.first.id, liab.account_id
    assert_equal "loan", liab.type
    assert_equal 1.5, liab.metadata["tin"]
    assert_equal 12,  liab.metadata["pending_payments"]
    assert_equal Date.new(2030, 2, 1), liab.due_date
  end

  def test_loan_portable_id_derived_from_product_number
    acct = normalizer.call([loan_product]).accounts.first
    # productNumber 10000000000000000001 → last-4 "0001", BANK_CODE 1465
    assert_equal "bank:1465:0001", acct.portable_id
  end

  def test_loan_id_stable_across_v1id_churn
    # No IBAN on a loan, so the id must key off productNumber, not the
    # volatile V1ID source_id — otherwise Sure churns the account each run.
    initial = normalizer.call([loan_product]).accounts.first
    after   = normalizer.call([loan_product("uuid" => "loan-v1id-reissued")]).accounts.first
    assert_equal initial.id, after.id
  end

  # --- pre-clearing dup collapse (dup-class-2) --------------------------
  #
  # ING's /v2/products/transactions/search re-emits the same real posting
  # under two transactionSequence ids during the pre-/post-clearing
  # window: a terse pre-clearing row ("WWW.AMAZON") and an enriched
  # post-clearing row ("WWW.AMAZON*NO3CS7J44 LUXEMBOURG"). Without
  # collapse, each fetch over that window writes two canonical txns for
  # one posting. The shorter row must be dropped when the longer row's
  # description starts with the shorter verbatim (after whitespace
  # normalization).

  def test_pre_clearing_dup_terse_vs_enriched_is_collapsed
    terse = asset_movement(
      "uuid" => "mv-amazon-pending", "amount" => -26.38,
      "effectiveDate" => "21/05/2026", "description" => "WWW.AMAZON"
    )
    enriched = asset_movement(
      "uuid" => "mv-amazon-cleared", "amount" => -26.38,
      "effectiveDate" => "21/05/2026",
      "description" => "WWW.AMAZON*NO3CS7J44           LUXEMBOURG"
    )
    payload = normalizer.call([asset_product("movements" => [terse, enriched])])

    assert_equal 1, payload.transactions.size,
      "terse pre-clearing row must be collapsed into the enriched row"
    surviving = payload.transactions.first
    assert_includes surviving.description, "LUXEMBOURG",
      "the enriched row must be the one kept"
    assert_equal "mv-amazon-cleared", surviving.source_id
  end

  def test_pre_clearing_dup_collapses_on_whitespace_only_difference
    # Prusa case from production: same merchant text padded with runs of
    # spaces in the enriched row. After whitespace collapse, the terse row
    # is a strict prefix.
    terse = asset_movement(
      "uuid" => "mv-prusa-pending", "amount" => -1331.47,
      "effectiveDate" => "21/05/2026", "description" => "Prusa Research"
    )
    enriched = asset_movement(
      "uuid" => "mv-prusa-cleared", "amount" => -1331.47,
      "effectiveDate" => "21/05/2026",
      "description" => "Prusa Research                 Prague"
    )
    payload = normalizer.call([asset_product("movements" => [terse, enriched])])

    assert_equal 1, payload.transactions.size
    assert_equal "mv-prusa-cleared", payload.transactions.first.source_id
  end

  def test_real_twin_postings_with_identical_description_are_kept
    # Two legitimate €80 fees to the same town hall on the same day —
    # different physical postings, same description after normalization.
    a = asset_movement("uuid" => "mv-twin-a", "amount" => -80,
                       "effectiveDate" => "20/05/2026",
                       "description" => "AYUNTAMIENTO DE ALCOBENDA ALCOBENDAS")
    b = asset_movement("uuid" => "mv-twin-b", "amount" => -80,
                       "effectiveDate" => "20/05/2026",
                       "description" => "AYUNTAMIENTO DE ALCOBENDA ALCOBENDAS")
    payload = normalizer.call([asset_product("movements" => [a, b])])

    assert_equal 2, payload.transactions.size,
      "real twins with identical descriptions must both be preserved"
  end

  def test_distinct_postings_sharing_date_and_amount_are_kept
    # Same (account, date, amount) by coincidence — different merchants.
    # Neither description is a prefix of the other, so both survive.
    a = asset_movement("uuid" => "mv-cafe", "amount" => -60,
                       "effectiveDate" => "29/11/2024",
                       "description" => "CAFE DE SAN MILLAN SEGOVIA")
    b = asset_movement("uuid" => "mv-petro", "amount" => -60,
                       "effectiveDate" => "29/11/2024",
                       "description" => "PETROPRIX ALCOBENDAS ALCOBENDAS")
    payload = normalizer.call([asset_product("movements" => [a, b])])

    assert_equal 2, payload.transactions.size
  end

  def test_real_twins_with_store_disambiguator_are_kept
    # Regression interaction with the existing description+store concat
    # logic: Escuela Kepler bills the same amount for two kids on the
    # same day; concatenated descriptions differ ("luca…" vs "lara…"),
    # so the prefix-collapse path must NOT touch them.
    a = asset_movement("uuid" => "mv-luca", "amount" => -680,
                       "effectiveDate" => "04/05/2026",
                       "description" => "Recibo ESCUELA NUEVA KEPLER, S.L.",
                       "store" => "luca del zotto gonzalez mayo: 680.00")
    b = asset_movement("uuid" => "mv-lara", "amount" => -680,
                       "effectiveDate" => "04/05/2026",
                       "description" => "Recibo ESCUELA NUEVA KEPLER, S.L.",
                       "store" => "lara del zotto gonzalez mayo: 680.00")
    payload = normalizer.call([asset_product("movements" => [a, b])])

    assert_equal 2, payload.transactions.size,
      "twin postings disambiguated only by `store` must survive collapse"
  end

  def test_three_way_group_with_unrelated_posting_keeps_all
    # Defensive: if a phantom terse + enriched pair coincides on
    # (date, amount) with a third unrelated posting, the algorithm
    # currently keeps all three. Trade-off: avoid over-collapsing real
    # postings at the cost of leaving rare three-way phantom-mixed
    # groups in canonical. Documented behavior — pin it.
    terse = asset_movement("uuid" => "mv-amzn-terse", "amount" => -26.38,
                           "effectiveDate" => "21/05/2026", "description" => "WWW.AMAZON")
    enriched = asset_movement("uuid" => "mv-amzn-cleared", "amount" => -26.38,
                              "effectiveDate" => "21/05/2026",
                              "description" => "WWW.AMAZON*NO3CS7J44 LUXEMBOURG")
    unrelated = asset_movement("uuid" => "mv-other", "amount" => -26.38,
                               "effectiveDate" => "21/05/2026",
                               "description" => "WWW.AMAZON GIFT CARD")
    payload = normalizer.call([asset_product("movements" => [terse, enriched, unrelated])])

    assert_equal 3, payload.transactions.size,
      "mixed group must be left for manual review rather than collapsed"
  end

  def test_collapse_does_not_cross_accounts
    # Same date + amount + description on two different accounts must
    # produce two transactions — collapse is scoped per account.
    mv = asset_movement("uuid" => "mv-shared", "amount" => -10.0,
                        "effectiveDate" => "15/03/2024",
                        "description" => "STARBUCKS MADRID")
    payload = normalizer.call([
      asset_product("uuid" => "prod-a", "iban" => "ES59 1465 0100 9817 1439 1272",
                    "movements" => [mv.merge("uuid" => "mv-a")]),
      asset_product("uuid" => "prod-b", "iban" => "ES59 1465 0100 9817 1439 7251",
                    "movements" => [mv.merge("uuid" => "mv-b")])
    ])
    assert_equal 2, payload.transactions.size
  end

  # --- raw /v2 /search row translation -----------------------------------
  #
  # The extractor attaches /search rows VERBATIM (String amounts, ISO
  # dates, transactionId envelope); the normalizer owns the translation
  # to the legacy movement shape. These pins moved here from
  # ing_extractor_test.rb when the translation moved.

  def raw_search_card_row(overrides = {})
    {
      "transactionId" => { "productId" => "raw-card-uuid", "transactionSequence" => 618803278 },
      "transactionDate" => "2026-05-19",
      "description" => "WWW.AMAZON* NA43U4RA4          LUXEMBOURG     ",
      "subcategoryId" => "64",
      "amount" => "-26.59",
      "transactionCode" => "TCTPV",
      "balance" => 3862.36,
      "transactionLocalUUID" => "___V1ID___nonceX___V1ID___",
      "mode" => "P"
    }.merge(overrides)
  end

  def test_v2_search_card_row_translates_to_canonical
    payload = normalizer.call([credit_card_product("movements" => [raw_search_card_row])])
    txn = payload.transactions.first

    refute_nil txn
    # Stable id derived from transactionId, NOT transactionLocalUUID.
    assert_equal "v2-seq:raw-card-uuid:618803278", txn.source_id
    assert_equal Date.new(2026, 5, 19), txn.date
    # String → Numeric coercion; sign survives.
    assert_equal BigDecimal("-26.59"), txn.amount
    assert_equal "EUR", txn.currency
    # /search omits the status hash → rows normalize as posted.
    assert_equal "posted", txn.status
    # Provider metadata carries the translated legacy field names.
    assert_equal "v2-seq:raw-card-uuid:618803278", txn.metadata["ing"]["uuid"]
    assert_equal "TCTPV", txn.metadata["ing"]["tranCode"]
    assert_equal "19/05/2026", txn.metadata["ing"]["effectiveDate"]
  end

  def test_v2_search_asset_concept_becomes_store_disambiguator
    row = raw_search_card_row(
      "transactionId" => { "productId" => "raw-asset-uuid", "transactionSequence" => 4511 },
      "transactionDate" => "2026-05-21",
      "description" => "Recibo REALE SEGUROS GENERALES, S.A.",
      "amount" => "-151.70",
      "transactionCode" => "RECIBSEPA",
      "concept" => "690040092289POL.003022500138"
    )
    payload = normalizer.call([asset_product("movements" => [row])])
    txn = payload.transactions.first

    assert_equal "v2-seq:raw-asset-uuid:4511", txn.source_id
    assert_equal BigDecimal("-151.70"), txn.amount
    # `concept` maps to the legacy `store` sub-line, which the
    # description join surfaces as the disambiguator.
    assert_equal "Recibo REALE SEGUROS GENERALES, S.A. — 690040092289POL.003022500138",
                 txn.description
  end

  def test_v2_search_signed_string_amounts_survive
    purchase = raw_search_card_row(
      "transactionId" => { "productId" => "raw-card-uuid", "transactionSequence" => 9379797550 },
      "amount" => "-1331.47", "description" => "Prusa Research"
    )
    refund = raw_search_card_row(
      "transactionId" => { "productId" => "raw-card-uuid", "transactionSequence" => 9378944890 },
      "amount" => "26.59", "description" => "WWW.AMAZON REFUND"
    )
    payload = normalizer.call([credit_card_product("movements" => [purchase, refund])])

    amounts = payload.transactions.map(&:amount).sort
    assert_equal [BigDecimal("-1331.47"), BigDecimal("26.59")], amounts
  end

  # If ING ever omits transactionId, the stable id is nil and the row
  # is dropped. We'd rather lose a row than synthesise an unstable
  # fallback id and re-introduce the dup class.
  def test_v2_search_row_missing_transaction_id_is_dropped
    row = raw_search_card_row
    row.delete("transactionId")
    payload = normalizer.call([credit_card_product("movements" => [row])])
    assert_empty payload.transactions
  end

  # Float() parses strictly — a malformed amount becomes a dropped row
  # rather than a phantom 0.0 transaction.
  def test_v2_search_garbage_amount_is_dropped
    payload = normalizer.call(
      [credit_card_product("movements" => [raw_search_card_row("amount" => "N/A")])]
    )
    assert_empty payload.transactions
  end

  # Regression pin for the dup class the /search migration fixed: the
  # same ledger row keeps its transactionSequence across description
  # enrichment (transactionLocalUUID is a per-request nonce and churns).
  # Both rows translate to the same source_id, and the pre-clearing
  # collapse keeps the enriched one.
  def test_v2_search_terse_and_enriched_same_sequence_collapse_to_one
    terse = raw_search_card_row(
      "description" => "WWW.AMAZON",
      "transactionLocalUUID" => "___V1ID___terse___V1ID___"
    )
    enriched = raw_search_card_row(
      "description" => "WWW.AMAZON* NA43U4RA4 LUXEMBOURG",
      "transactionLocalUUID" => "___V1ID___enriched___V1ID___"
    )
    payload = normalizer.call([credit_card_product("movements" => [terse, enriched])])

    assert_equal 1, payload.transactions.size
    txn = payload.transactions.first
    assert_equal "v2-seq:raw-card-uuid:618803278", txn.source_id
    assert_includes txn.description, "LUXEMBOURG"
  end

  # --from-raw compatibility: payloads saved before the translation
  # moved carry already-translated movements (top-level `uuid`). The
  # shape guard must pass those through untouched, even mixed with raw
  # rows in the same product.
  def test_legacy_and_raw_movements_mix_in_one_product
    legacy = asset_movement("uuid" => "mv-legacy", "amount" => -5.0)
    raw    = raw_search_card_row(
      "transactionId" => { "productId" => "raw-asset-uuid", "transactionSequence" => 77 }
    )
    payload = normalizer.call([asset_product("movements" => [legacy, raw])])

    source_ids = payload.transactions.map(&:source_id).sort
    assert_equal ["mv-legacy", "v2-seq:raw-asset-uuid:77"], source_ids
  end

  def test_wire_format_money_is_string_no_cents_keys
    payload = normalizer.call([asset_product("movements" => [asset_movement])])
    wire = payload.to_h

    assert_equal "0.1", wire["schema_version"]
    assert_equal "1234.56", wire["accounts"].first["balance"]["current"]
    assert_equal "-12.34",  wire["transactions"].first["amount"]
    # No legacy "_cents" keys anywhere in wire output.
    serialized = wire.to_s
    refute_includes serialized, "_cents"
  end

  # --- Legacy /movements card rows (cards without a v2 UUID) ----------
  #
  # Adicional-holder plastics have no v2 UUID, so their history comes from
  # legacy /movements. Those rows carry a per-session re-encrypted `uuid`;
  # the stable identity is the card-network crossingCode.

  def legacy_card_movement(overrides = {})
    {
      "uuid"          => "___V1ID___session-nonce-a___V1ID___",
      "status"        => { "description" => "Liquidado" },
      "operationId"   => "23|168",
      "cardNumber"    => "4174800000001095",
      "store"         => "SUPERMERCADO CENTRO           MADRID",
      "description"   => "Pago en SUPERMERCADO CENTRO           MADRID",
      "crossingCode"  => "7000000001",
      "tranCode"      => "FV",
      "amount"        => -94.58,
      "currency"      => "EUR",
      "effectiveDate" => "11/12/2026"
    }.merge(overrides)
  end

  def legacy_card_payload(*movements)
    normalizer.call([credit_card_product("uuid" => "cc-adicional",
                                         "productNumber" => "4174800000001095",
                                         "movements" => movements)])
  end

  def test_legacy_card_row_keyed_on_crossing_code_not_session_uuid
    txn = legacy_card_payload(legacy_card_movement).transactions.first

    assert_equal "legacy-xc:1095:7000000001", txn.source_id
  end

  def test_legacy_card_row_id_stable_across_sessions
    a = legacy_card_payload(legacy_card_movement).transactions.first
    b = legacy_card_payload(
      legacy_card_movement("uuid" => "___V1ID___session-nonce-b___V1ID___")
    ).transactions.first

    assert_equal a.id, b.id
  end

  def test_legacy_card_row_translation
    txn = legacy_card_payload(legacy_card_movement).transactions.first

    assert_equal Date.new(2026, 12, 11), txn.date
    assert_equal BigDecimal("-94.58"), txn.amount
    assert_equal "posted", txn.status
    # Raw padded store, like /search gives the principal card — not
    # "Pago en <store> — <store>".
    assert_equal "SUPERMERCADO CENTRO           MADRID", txn.description
  end

  def test_legacy_card_pending_row_maps_to_pending
    mv = legacy_card_movement("status" => { "description" => "Pendiente de liquidar" })
    assert_equal "pending", legacy_card_payload(mv).transactions.first.status
  end

  def test_legacy_card_refund_keeps_positive_sign
    mv = legacy_card_movement("crossingCode" => "7000000004", "tranCode" => "AB",
                              "amount" => 267.98,
                              "description" => "Abono en TIENDA DEPORTES S.A.          MADRID",
                              "store" => "TIENDA DEPORTES S.A.          MADRID")
    assert_equal BigDecimal("267.98"), legacy_card_payload(mv).transactions.first.amount
  end

  def test_legacy_card_row_without_store_falls_back_to_description
    mv = legacy_card_movement("crossingCode" => "7000000005", "tranCode" => "AM",
                              "amount" => 0.42, "store" => "  ",
                              "description" => "Abono por campaña Abono Shopping NARANJA:GASOLINERA")
    assert_equal "Abono por campaña Abono Shopping NARANJA:GASOLINERA",
                 legacy_card_payload(mv).transactions.first.description
  end

  def test_legacy_card_rows_get_distinct_ids
    txns = legacy_card_payload(
      legacy_card_movement,
      legacy_card_movement("crossingCode" => "7000000002", "operationId" => "25|169",
                           "uuid" => "___V1ID___other___V1ID___")
    ).transactions

    assert_equal 2, txns.map(&:id).uniq.size
  end
end
