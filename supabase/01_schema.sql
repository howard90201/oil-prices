-- 車帳本 Supabase 第一階段：資料表、權限、照片空間
-- 用法：Supabase 左邊選單 SQL Editor → New query → 整段貼上 → Run。可以重複執行。
-- 版本 2（2026-11-19）：編號改用文字（配合車帳本現有資料）。
--   如果跑過版本 1、而且雲端還沒有任何車，會先清掉舊表重建；已經有車就不動。
-- 版本 3（2026-12-16）：
--   ・車數上限：把已刪除的車復原時也檢查（原本復原不算新增，可以超過上限）；同時建車不會一起超過。
--   ・照片張數：上傳照片檔時檢查，每筆紀錄只能上傳前 N 張（免費 1、入門與進階 3，看車主的方案）；
--     愛車照片 1 張、車主手冊每台車前 10 份。超過的照片只留在手機、不上傳。紀錄本身照常同步。

do $$
declare n int;
begin
  if (select data_type from information_schema.columns where table_schema='public' and table_name='vehicles' and column_name='id') = 'uuid' then
    execute 'select count(*) from public.vehicles' into n;
  end if;
  if n = 0 then
    drop table if exists public.photos, public.odometer_logs, public.expenses, public.maintenance_logs,
      public.charge_logs, public.fuel_logs, public.vehicle_members, public.vehicles cascade;
    drop function if exists public.is_member(uuid) cascade;
    drop function if exists public.is_owner(uuid) cascade;
  end if;
end $$;

-- ========== 1. 使用者資料 ==========
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  nickname    text,
  plan        text not null default 'free' check (plan in ('free','starter','advanced')),
  plan_until  timestamptz,
  prefs       jsonb not null default '{}'::jsonb,   -- 語言、主題色、家用電價、自動帶入牌價…
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- 新使用者註冊時自動建一筆 profiles
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, nickname)
  values (new.id, coalesce(new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)))
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ========== 2. 車輛與成員 ==========
create table if not exists public.vehicles (
  id          text primary key,                       -- 手機產生
  owner_id    uuid not null references auth.users(id) on delete cascade default auth.uid(),
  data        jsonb not null default '{}'::jsonb,     -- 車牌、暱稱、廠牌、車型、燃料、油箱、電池、交車日…
  created_by  uuid references auth.users(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted_at  timestamptz
);

create table if not exists public.vehicle_members (
  vehicle_id  text not null references public.vehicles(id) on delete cascade,
  user_id     uuid not null references auth.users(id) on delete cascade,
  role        text not null check (role in ('owner','member')),
  created_at  timestamptz not null default now(),
  primary key (vehicle_id, user_id)
);
create index if not exists vehicle_members_user_idx on public.vehicle_members(user_id);

-- 判斷權限用的函式（security definer 避免權限規則互相遞迴）
create or replace function public.is_member(v text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from vehicle_members where vehicle_id = v and user_id = auth.uid());
$$;
create or replace function public.is_owner(v text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from vehicle_members where vehicle_id = v and user_id = auth.uid() and role = 'owner');
$$;

-- 目前有效的方案（過期就是免費）
create or replace function public.effective_plan(u uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select case when plan_until is null or plan_until > now() then plan end
                   from profiles where id = u), 'free');
$$;

-- 檢查車數：u 這個人除了 skip 這台以外，還沒刪除的車是否已達上限
create or replace function public.check_vehicle_limit(u uuid, skip text) returns void
language plpgsql security definer set search_path = public as $$
declare lim int; n int;
begin
  lim := case public.effective_plan(u) when 'free' then 3 when 'starter' then 5 else null end;
  if lim is null then return; end if;
  perform pg_advisory_xact_lock(hashtext('vehicle_limit:' || u::text));   -- 同一個人同時建車要排隊，避免一起超過
  select count(*) into n from vehicles where owner_id = u and deleted_at is null and id <> skip;
  if n >= lim then
    raise exception 'VEHICLE_LIMIT:%', lim using hint = '目前方案的車輛數已滿';
  end if;
end $$;

-- 建車時：檢查方案車數，並自動把建立的人設成車主
create or replace function public.vehicle_before_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- 已有的車（同步時更新）不算新增；會改走更新，復原已刪除的車在 vehicle_keep_owner 檢查
  if exists (select 1 from vehicles where id = new.id) then return new; end if;
  new.owner_id := auth.uid();
  perform public.check_vehicle_limit(new.owner_id, new.id);
  return new;
end $$;
drop trigger if exists vehicles_before_insert on public.vehicles;
create trigger vehicles_before_insert before insert on public.vehicles
  for each row execute function public.vehicle_before_insert();

create or replace function public.vehicle_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into vehicle_members (vehicle_id, user_id, role) values (new.id, new.owner_id, 'owner')
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists vehicles_after_insert on public.vehicles;
create trigger vehicles_after_insert after insert on public.vehicles
  for each row execute function public.vehicle_after_insert();

-- ========== 3. 紀錄（加油、充電、保養、其他費用、里程、照片） ==========
-- 每張表欄位相同：車、日期、里程放成欄位方便查詢，其餘內容放 data（和車帳本現在的格式一樣）
do $$
declare t text;
begin
  foreach t in array array['fuel_logs','charge_logs','maintenance_logs','expenses','odometer_logs','photos'] loop
    execute format($f$
      create table if not exists public.%1$I (
        id          text not null,
        vehicle_id  text not null references public.vehicles(id) on delete cascade,
        log_date    date,
        odometer    numeric,
        data        jsonb not null default '{}'::jsonb,
        created_by  uuid references auth.users(id) on delete set null default auth.uid(),
        created_at  timestamptz not null default now(),
        updated_at  timestamptz not null default now(),
        deleted_at  timestamptz,
        primary key (vehicle_id, id)
      )$f$, t);
    execute format('create index if not exists %1$I on public.%2$I (vehicle_id, updated_at)', t || '_sync_idx', t);
  end loop;
end $$;

-- 照片多兩個欄位：屬於哪筆紀錄、檔案位置
alter table public.photos add column if not exists log_table text;
alter table public.photos add column if not exists log_id text;
alter table public.photos add column if not exists storage_path text;

-- ========== 4. 修改時間由伺服器填（同步靠它判斷「上次之後改過的」） ==========
create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  if tg_op = 'UPDATE' then new.created_at := old.created_at; new.created_by := old.created_by; end if;
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array['vehicles','fuel_logs','charge_logs','maintenance_logs','expenses','odometer_logs','photos'] loop
    execute format('drop trigger if exists %1$I on public.%2$I', t || '_touch', t);
    execute format('create trigger %1$I before insert or update on public.%2$I for each row execute function public.touch_updated_at()', t || '_touch', t);
  end loop;
end $$;

create or replace function public.touch_profile() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  if current_user in ('authenticated','anon') then              -- 方案不能自己改
    if tg_op = 'UPDATE' then new.plan := old.plan; new.plan_until := old.plan_until;
    else new.plan := 'free'; new.plan_until := null; end if;
  end if;
  return new;
end $$;
drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before insert or update on public.profiles
  for each row execute function public.touch_profile();

-- 車主不能透過改資料把車變成別人的；把已刪除的車復原時要檢查車數
create or replace function public.vehicle_keep_owner() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.owner_id := old.owner_id;
  if old.deleted_at is not null and new.deleted_at is null then
    perform public.check_vehicle_limit(old.owner_id, old.id);
  end if;
  return new;
end $$;
drop trigger if exists vehicles_keep_owner on public.vehicles;
create trigger vehicles_keep_owner before update on public.vehicles
  for each row execute function public.vehicle_keep_owner();

-- ========== 5. 權限（Row Level Security） ==========
alter table public.profiles        enable row level security;
alter table public.vehicles        enable row level security;
alter table public.vehicle_members enable row level security;

drop policy if exists "自己的資料" on public.profiles;
create policy "自己的資料" on public.profiles for all to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "成員看車" on public.vehicles;
drop policy if exists "建立自己的車" on public.vehicles;
drop policy if exists "車主改車" on public.vehicles;
drop policy if exists "車主刪車" on public.vehicles;
create policy "成員看車"     on public.vehicles for select to authenticated using (owner_id = auth.uid() or public.is_member(id));
create policy "建立自己的車" on public.vehicles for insert to authenticated with check (owner_id = auth.uid());
create policy "車主改車"     on public.vehicles for update to authenticated using (public.is_owner(id)) with check (public.is_owner(id));
create policy "車主刪車"     on public.vehicles for delete to authenticated using (public.is_owner(id));

drop policy if exists "成員看成員" on public.vehicle_members;
drop policy if exists "退出或車主移除" on public.vehicle_members;
create policy "成員看成員" on public.vehicle_members for select to authenticated using (public.is_member(vehicle_id));
create policy "退出或車主移除" on public.vehicle_members for delete to authenticated
  using ((user_id = auth.uid() and role <> 'owner') or (public.is_owner(vehicle_id) and role <> 'owner'));
-- 加入共管走第三階段的邀請流程，這裡不開放直接新增

do $$
declare t text;
begin
  foreach t in array array['fuel_logs','charge_logs','maintenance_logs','expenses','odometer_logs','photos'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "成員讀寫" on public.%I', t);
    execute format('create policy "成員讀寫" on public.%I for all to authenticated using (public.is_member(vehicle_id)) with check (public.is_member(vehicle_id))', t);
  end loop;
end $$;

-- ========== 6. 照片空間（私人，路徑第一層是車輛編號） ==========
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('photos', 'photos', false, 20971520, array['image/jpeg','image/png','image/webp','application/pdf'])
on conflict (id) do update set file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- 能不能上傳這個照片檔（路徑：<車輛編號>/<檔案編號>）。
-- 檔案必須是這台車資料裡用到的：愛車照片、車主手冊前 10 份、或某筆紀錄的前 N 張照片
-- （N 看車主的方案：免費 1、入門與進階 3）。App 先同步紀錄再傳照片，所以傳照片時紀錄已經在雲端。
create or replace function public.photo_upload_ok(obj text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare
  v text := (storage.foldername(obj))[1];
  f text := storage.filename(obj);
  d jsonb; o uuid; lim int;
begin
  -- 路徑只能剛好兩層（避免 <車輛>/a/<檔案>、<車輛>/b/<檔案> 重複上傳同一個編號）
  if v is null or f is null or f = '' or obj <> v || '/' || f or not public.is_member(v) then return false; end if;
  select data, owner_id into d, o from vehicles where id = v and deleted_at is null;
  if d is null then return false; end if;
  if d->>'photo' = f then return true; end if;                                   -- 愛車照片
  if jsonb_typeof(d->'docs') = 'array' and exists (                               -- 車主手冊
       select 1 from jsonb_array_elements(d->'docs') with ordinality e(x, i)
       where e.i <= 10 and e.x->>'id' = f) then return true; end if;
  lim := case public.effective_plan(o) when 'free' then 1 else 3 end;
  return exists (
    select 1
    from (select data->'photos' p from fuel_logs        where vehicle_id = v and deleted_at is null and data->'photos' ? f
          union all
          select data->'photos'   from charge_logs      where vehicle_id = v and deleted_at is null and data->'photos' ? f
          union all
          select data->'photos'   from maintenance_logs where vehicle_id = v and deleted_at is null and data->'photos' ? f
          union all
          select data->'photos'   from expenses         where vehicle_id = v and deleted_at is null and data->'photos' ? f) r,
         jsonb_array_elements_text(case when jsonb_typeof(r.p) = 'array' then r.p else '[]'::jsonb end)
           with ordinality e(x, i)
    where e.i <= lim and e.x = f);
end $$;

drop policy if exists "車輛成員看照片" on storage.objects;
drop policy if exists "車輛成員傳照片" on storage.objects;
drop policy if exists "車輛成員改照片" on storage.objects;
drop policy if exists "車輛成員刪照片" on storage.objects;
create policy "車輛成員看照片" on storage.objects for select to authenticated
  using (bucket_id = 'photos' and public.is_member((storage.foldername(name))[1]));
create policy "車輛成員傳照片" on storage.objects for insert to authenticated
  with check (bucket_id = 'photos' and public.photo_upload_ok(name));
create policy "車輛成員改照片" on storage.objects for update to authenticated
  using (bucket_id = 'photos' and public.is_member((storage.foldername(name))[1]))
  with check (bucket_id = 'photos' and public.photo_upload_ok(name));
create policy "車輛成員刪照片" on storage.objects for delete to authenticated
  using (bucket_id = 'photos' and public.is_member((storage.foldername(name))[1]));


-- ========== 7. 開放給登入的使用者（新專案不會自動開放；真正能看到哪些列由上面的權限規則決定） ==========
grant usage on schema public to authenticated;
grant select, insert, update, delete on public.profiles, public.vehicles, public.vehicle_members,
  public.fuel_logs, public.charge_logs, public.maintenance_logs, public.expenses, public.odometer_logs, public.photos
  to authenticated;
grant execute on function public.is_member(text), public.is_owner(text), public.photo_upload_ok(text) to authenticated;
-- 方案與車數檢查只給資料庫內部用，不讓 App 直接呼叫（避免查別人的方案）
revoke execute on function public.effective_plan(uuid), public.check_vehicle_limit(uuid, text) from public, anon, authenticated;

-- 完成。下面這行應該列出 9 張表：
select table_name from information_schema.tables
where table_schema = 'public' and table_name in
  ('profiles','vehicles','vehicle_members','fuel_logs','charge_logs','maintenance_logs','expenses','odometer_logs','photos')
order by 1;
