-- Seed Uptime Kuma 2.x. Run once against kuma.db after schema migration.
-- __CLOUD_STORAGE_IP__ is replaced with the cloud storage VM address.
INSERT OR IGNORE INTO setting (key, value, type)
VALUES ('disableAuth', 'true', 'bool');

INSERT OR IGNORE INTO monitor (
    name, active, user_id, interval, url, type,
    maxretries, retry_interval, ignore_tls, upside_down, maxredirects,
    accepted_statuscodes_json, method, dns_resolve_type, dns_resolve_server
) VALUES (
    'Immich', 1, NULL, 60,
    'http://__CLOUD_STORAGE_IP__:2283/api/server/ping', 'http',
    1, 60, 0, 0, 10,
    '["200-299"]', 'GET', 'A', '1.1.1.1'
);

INSERT OR IGNORE INTO monitor (
    name, active, user_id, interval, url, type,
    maxretries, retry_interval, ignore_tls, upside_down, maxredirects,
    accepted_statuscodes_json, method, dns_resolve_type, dns_resolve_server
) VALUES (
    'FileBrowser', 1, NULL, 60,
    'http://__CLOUD_STORAGE_IP__:8080/health', 'http',
    1, 60, 0, 0, 10,
    '["200-299"]', 'GET', 'A', '1.1.1.1'
);
