-- Platform settings with a documented default (docs/api.md). email_pattern,
-- repo_ssh_url_base and consent_notices belong to a deployment and are not
-- seeded. reserved_slugs only adds to a fixed minimum list, so it starts empty.

-- migrate:up
SET LOCAL lock_timeout = '5s';

INSERT INTO platform_setting (key, value) VALUES
  ('onboarding_window',    '"P7D"'),
  ('item_id_format',       '{"widths": [3, 3, 2], "radix": 16}'),
  ('page_size_max',        '100'),
  ('anonymous_result_cap', '500'),
  ('signed_in_result_cap', '5000'),
  ('unbounded_max_age',    '3600'),
  ('upload_max_bytes',     '2147483648'),
  ('upload_part_size',     '8388608'),
  ('upload_expiry',        '"P1D"'),
  ('reserved_slugs',       '[]')
ON CONFLICT (key) DO NOTHING;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DELETE FROM platform_setting WHERE updated_by IS NULL AND key IN (
  'onboarding_window', 'item_id_format', 'page_size_max', 'anonymous_result_cap',
  'signed_in_result_cap', 'unbounded_max_age', 'upload_max_bytes',
  'upload_part_size', 'upload_expiry', 'reserved_slugs');
