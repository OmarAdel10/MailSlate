-- MailSlate schema v3 (ARCHITECTURE.md §7.2, §7.3).
-- Forward-only: never edit a shipped migration; add 000N_*.sql instead.
-- v3 adds `idempotency_key TEXT` to outbox for send-dedup (PRD F9.5).
-- A send op with a duplicate idempotency_key returns the existing row id
-- instead of inserting a second row.
ALTER TABLE outbox ADD COLUMN idempotency_key TEXT;
CREATE INDEX idx_outbox_idempotency_key ON outbox(idempotency_key) WHERE idempotency_key IS NOT NULL;
