-- Read-only Postgres role for Grafana. Run once as the DB owner:
--   podman exec -i emergency-db psql -U <DB__USER> -d <DB__NAME> \
--     -v pw='<password>' -f - < /app/deploy/monitoring/grafana_ro.sql
-- The same password goes into the podman secret grafana_db_password.
--
-- Only ids and timestamps are granted: no phone numbers, coordinates or file names.

CREATE ROLE grafana_ro LOGIN PASSWORD :'pw';
GRANT CONNECT ON DATABASE :"DBNAME" TO grafana_ro;
GRANT USAGE ON SCHEMA public TO grafana_ro;

GRANT SELECT (id, created_at, expired_at) ON location_share_requests TO grafana_ro;
GRANT SELECT (id, request_id, created_at) ON location_share_records TO grafana_ro;
GRANT SELECT (id, request_id, created_at) ON photo_shares TO grafana_ro;
