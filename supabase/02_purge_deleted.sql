-- 車帳本：刪除滿 30 天的資料，每天自動從雲端永久清除。使用中的資料不會動到。
-- 已刪除的車和單筆紀錄只留編號和刪除時間（內容清空），其他裝置才知道已經刪掉，不會又跑回來。
-- 單筆刪除過的紀錄不真刪，只清空內容，保留刪除記號（即使整台車後來也刪了）。
-- 30 天從伺服器收到刪除時（updated_at，由 touch_updated_at 觸發器填）起算，不看 deleted_at 的時間：
-- deleted_at 是手機的時間，手機離線很久才送出刪除、或手機時鐘不準時，資料會一上傳就被清掉。
-- 注意：要先上線新版 App（會補傳雲端已清掉的紀錄），再執行這個 SQL。可以重複執行。
create extension if not exists pg_cron;

create schema if not exists maintenance;
revoke all on schema maintenance from public, anon, authenticated;

create or replace function maintenance.purge_deleted() returns void
language plpgsql set search_path = '' as $$
declare t text; cut timestamptz := now() - interval '30 days';
begin
  foreach t in array array['fuel_logs','charge_logs','maintenance_logs','expenses','odometer_logs','photos'] loop
    execute format('delete from public.%I l using public.vehicles v where v.id = l.vehicle_id and l.deleted_at is null and v.deleted_at is not null and v.updated_at < $1', t) using cut;
    execute format('update public.%I set data = ''{}''::jsonb where deleted_at is not null and updated_at < $1 and data <> ''{}''::jsonb', t) using cut;
  end loop;
  update public.vehicles set data = '{}'::jsonb where deleted_at is not null and updated_at < cut and data <> '{}'::jsonb;
end $$;
revoke all on function maintenance.purge_deleted() from public, anon, authenticated;

-- 停掉舊的 3 天排程（沒有的話什麼都不做）
select cron.unschedule(jobid) from cron.job where jobname = 'purge-deleted-after-3-days';

-- 每天 03:20（台北時間）= 前一天 19:20 UTC
select cron.schedule('purge-deleted', '20 19 * * *', 'select maintenance.purge_deleted()');
