-- The paging limits that were fixed in text or code, as platform settings with
-- their documented defaults (docs/api.md section 1). API audit finding M22.

-- migrate:up
SET LOCAL lock_timeout = '5s';

INSERT INTO platform_setting (key, value) VALUES
  ('page_size_default',       '20'),
  ('unbounded_page_size_max', '10000'),
  ('cursor_expiry',           '"PT24H"')
ON CONFLICT (key) DO NOTHING;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DELETE FROM platform_setting WHERE updated_by IS NULL AND key IN (
  'page_size_default', 'unbounded_page_size_max', 'cursor_expiry');
