-- شغّل هذا الملف في Supabase SQL Editor بعد إنشاء المشروع.
create extension if not exists pgcrypto;

create table if not exists public.user_roles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('admin'))
);

create table if not exists public.activities (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  base_price numeric(10,2) not null default 0 check (base_price >= 0),
  stage_prices jsonb not null default '{}'::jsonb,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.registrations (
  id uuid primary key default gen_random_uuid(),
  registration_code text unique not null default ('KZ-' || upper(substr(encode(gen_random_bytes(6),'hex'),1,8))),
  full_name text not null,
  stage text not null check (stage in ('حضانة','ابتدائي','إعدادي','ثانوي','جامعيين','إعداد خدام','خدام')),
  national_id text,
  birth_date date not null,
  phone text not null,
  guardian_name text,
  payment_method text not null default 'church' check (payment_method in ('church','online')),
  notes text,
  total_amount numeric(10,2) not null default 0,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  paid boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.registration_activities (
  id uuid primary key default gen_random_uuid(),
  registration_id uuid not null references public.registrations(id) on delete cascade,
  activity_id uuid references public.activities(id) on delete set null,
  activity_name text not null,
  price numeric(10,2) not null default 0
);

alter table public.user_roles enable row level security;
alter table public.activities enable row level security;
alter table public.registrations enable row level security;
alter table public.registration_activities enable row level security;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path=public
as $$ select exists(select 1 from public.user_roles where user_id=auth.uid() and role='admin'); $$;

-- الأنشطة النشطة وأسعارها ظاهرة لبوابة التسجيل فقط.
drop policy if exists "public can read active activities" on public.activities;
create policy "public can read active activities" on public.activities for select to anon, authenticated using (active or public.is_admin());
create policy "admins manage activities" on public.activities for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "admins read roles" on public.user_roles for select to authenticated using (public.is_admin());

create policy "admins read registrations" on public.registrations for select to authenticated using (public.is_admin());
create policy "admins update registrations" on public.registrations for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "admins read registration activities" on public.registration_activities for select to authenticated using (public.is_admin());

-- التسجيل العام يتم حصراً من خلال الدالة، وتُحسب الأسعار على الخادم لا من المتصفح.
create or replace function public.submit_registration(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path=public
as $$
declare
  v_id uuid;
  v_code text;
  v_total numeric(10,2) := 0;
  v_stage text := payload->>'stage';
  v_activity_id uuid;
  v_activity record;
  v_price numeric(10,2);
  v_ids jsonb := payload->'activity_ids';
begin
  if coalesce(length(trim(payload->>'full_name')),0) < 5 then raise exception 'الاسم مطلوب'; end if;
  if v_stage not in ('حضانة','ابتدائي','إعدادي','ثانوي','جامعيين','إعداد خدام','خدام') then raise exception 'مرحلة غير صحيحة'; end if;
  if coalesce(length(trim(payload->>'phone')),0) < 8 then raise exception 'رقم الهاتف غير صحيح'; end if;
  if payload->>'birth_date' is null then raise exception 'تاريخ الميلاد مطلوب'; end if;
  if jsonb_typeof(v_ids) <> 'array' or jsonb_array_length(v_ids)=0 then raise exception 'اختر نشاطاً واحداً على الأقل'; end if;
  if nullif(payload->>'national_id','') is not null and payload->>'national_id' !~ '^[0-9]{14}$' then raise exception 'الرقم القومي يجب أن يتكون من 14 رقمًا'; end if;

  insert into public.registrations(full_name,stage,national_id,birth_date,phone,guardian_name,payment_method,notes,total_amount)
  values(trim(payload->>'full_name'),v_stage,nullif(payload->>'national_id',''),(payload->>'birth_date')::date,
    trim(payload->>'phone'),nullif(trim(payload->>'guardian_name'),''),coalesce(payload->>'payment_method','church'),
    nullif(payload->>'notes',''),0)
  returning id,registration_code into v_id,v_code;

  for v_activity_id in select value::text::uuid from jsonb_array_elements_text(v_ids)
  loop
    select * into v_activity from public.activities where id=v_activity_id and active=true;
    if not found then raise exception 'يوجد نشاط غير متاح'; end if;
    v_price := coalesce((v_activity.stage_prices->>v_stage)::numeric,v_activity.base_price);
    if v_price < 0 then raise exception 'سعر النشاط غير صحيح'; end if;
    insert into public.registration_activities(registration_id,activity_id,activity_name,price)
    values(v_id,v_activity_id,v_activity.name,v_price);
    v_total := v_total + v_price;
  end loop;
  update public.registrations set total_amount=v_total where id=v_id;
  return jsonb_build_object('id',v_id,'registration_code',v_code,'total_amount',v_total,'status','pending');
end; $$;

revoke all on function public.submit_registration(jsonb) from public;
grant execute on function public.submit_registration(jsonb) to anon, authenticated;

-- بيانات أنشطة أولية تجريبية؛ عدّلها من لوحة الإدارة.
insert into public.activities(name,base_price) values
('الرسم',50),('الألحان',40),('البحث',30),('الكورال',60)
on conflict(name) do nothing;

-- بعد إنشاء مستخدم المسؤول من Authentication > Users، أضف دوره باستبدال UUID:
-- insert into public.user_roles(user_id, role) values ('UUID-OF-ADMIN-USER','admin');
