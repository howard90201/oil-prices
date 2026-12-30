-- 車帳本：刪除滿 3 天的資料，每天自動從雲端永久清除。使用中的資料不會動到。
-- 已刪除的車和單筆紀錄只留編號和刪除時間（內容清空），其他裝置才知道已經刪掉，不會又跑回來。
create extension if not exists pg_cron;

create schema if not exists maintenance;
revoke all on schema maintenance from public, anon, authenticated;

create or replace function maintenance.purge_deleted() returns void
language plpgsql set search_path = '' as $$
declare t text; cut timestamptz := now() - interval '3 days';
begin
  foreach t in array array['fuel_logs','charge_logs','maintenance_logs','expenses','odometer_logs','photos'] loop
    execute format('delete from public.%I l using public.vehicles v where v.id = l.vehicle_id and v.deleted_at < $1', t) using cut;
    execute format('update public.%I set data = ''{}''::jsonb where deleted_at < $1 and data <> ''{}''::jsonb', t) using cut;
  end loop;
  update public.vehicles set data = '{}'::jsonb where deleted_at < cut and data <> '{}'::jsonb;
end $$;
revoke all on function maintenance.purge_deleted() from public, anon, authenticated;

-- 每天 03:20（台北時間）= 前一天 19:20 UTC
select cron.schedule('purge-deleted-after-3-days', '20 19 * * *', 'select maintenance.purge_deleted()');
