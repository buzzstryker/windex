-- Local test harness only. NOT a migration.
-- Tests 10-40 are the postpaid (2026) contract and create their pools without
-- naming a payment model. Migration 072 makes 'prepaid' the default for new
-- pools, so for these legacy suites the test database's default is set back to
-- 'postpaid'. 50_cup_prepaid_tests.sql restores 'prepaid' (072 itself verifies
-- that the shipped default is 'prepaid').
ALTER TABLE public.cup_pools ALTER COLUMN payment_model SET DEFAULT 'postpaid';
