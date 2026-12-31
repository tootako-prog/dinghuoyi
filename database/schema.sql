-- 訂貨易資料庫。在 Supabase 的 SQL Editor 貼上全部內容，按 Run 一次。
create table public.profiles(
  id uuid primary key references auth.users on delete cascade,
  company_name text not null default '', address text not null default '', phone text not null default '',
  locked_until timestamptz, is_admin boolean not null default false, created_at timestamptz not null default now());
create table public.products(
  id bigint generated always as identity primary key, name text not null, category text not null default '',
  unit_price numeric(12,2) not null default 0 check(unit_price>=0), specs text[] not null default '{}',
  description text not null default '', image_url text not null default '', is_listed boolean not null default true,
  created_at timestamptz not null default now());
create table public.favourites(
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  product_id bigint not null references public.products on delete cascade, primary key(user_id,product_id));
create table public.announcements(
  id bigint generated always as identity primary key, title text not null, body text not null default '',
  created_at timestamptz not null default now());
create table public.ads(
  id bigint generated always as identity primary key, title text not null default '', body text not null default '',
  img text not null default '', cat text not null default '', emoji text not null default '',
  created_at timestamptz not null default now());
create table public.coupons(
  code text primary key check(code=upper(code)), percent_off numeric(5,2) not null default 0 check(percent_off between 0 and 100),
  amount_off numeric(12,2) not null default 0 check(amount_off>=0), min_total numeric(12,2) not null default 0,
  active boolean not null default true, expires_at timestamptz);
create table public.contact(
  id boolean primary key default true check(id), phone text not null default '', line text not null default '', hours text not null default '');
insert into public.contact default values;
create table public.orders(
  id bigint generated always as identity (start with 1001) primary key,
  user_id uuid references auth.users on delete set null,
  company_name text not null, address text not null, phone text not null,
  status text not null default '待處理' check(status in('待處理','已確認','已出貨','已完成','已取消')),
  subtotal numeric(12,2) not null, discount numeric(12,2) not null default 0, total numeric(12,2) not null,
  coupon_code text, delete_requested boolean not null default false, created_at timestamptz not null default now());
create index on public.orders(user_id);
create table public.order_items(
  id bigint generated always as identity primary key, order_id bigint not null references public.orders on delete cascade,
  product_id bigint, product_name text not null, spec text not null default '', qty int not null check(qty>0), unit_price numeric(12,2) not null);
create index on public.order_items(order_id);
create table public.messages(
  id bigint generated always as identity primary key, user_id uuid not null references auth.users on delete cascade,
  from_admin boolean not null default false, text text not null check(length(text) between 1 and 2000), created_at timestamptz not null default now());
create index on public.messages(user_id,id);

create function public.is_admin() returns boolean language sql stable security definer set search_path='' as
$$ select coalesce((select is_admin from public.profiles where id=auth.uid()),false) $$;

create function public.new_user() returns trigger language plpgsql security definer set search_path='' as
$$ begin insert into public.profiles(id) values(new.id); return new; end $$;
create trigger on_new_user after insert on auth.users for each row execute function public.new_user();

-- 公司名和地址儲存後鎖定 30 天，在伺服器檢查
create function public.update_profile(p_company text,p_address text,p_phone text) returns void
language plpgsql security definer set search_path='' as $$
declare r public.profiles; c text; a text;
begin
  select * into r from public.profiles where id=auth.uid() for update;
  if not found then raise exception '請先登入'; end if;
  c:=coalesce(trim(p_company),r.company_name); a:=coalesce(trim(p_address),r.address);
  if c='' then raise exception '公司名不可為空'; end if;
  if (c,a) is distinct from (r.company_name,r.address) and not r.is_admin then
    if r.locked_until>now() then raise exception '公司名及地址鎖定至 %',to_char(r.locked_until at time zone 'Asia/Taipei','YYYY/MM/DD'); end if;
    r.locked_until:=now()+interval '30 days';
  end if;
  update public.profiles set company_name=c,address=a,phone=coalesce(trim(p_phone),phone),locked_until=r.locked_until where id=r.id;
end $$;

create function public.coupon_discount(p_code text,p_subtotal numeric) returns numeric
language plpgsql stable security definer set search_path='' as $$
declare c public.coupons;
begin
  if coalesce(trim(p_code),'')='' then return 0; end if;
  select * into c from public.coupons where code=upper(trim(p_code));
  if not found or not c.active or (c.expires_at is not null and c.expires_at<now()) or p_subtotal<c.min_total then
    raise exception '優惠碼無效或未達最低消費'; end if;
  return least(p_subtotal,round(p_subtotal*c.percent_off/100,2)+c.amount_off);
end $$;

-- 單價、折扣和合計全部由伺服器計算
create function public.place_order(p_items jsonb,p_code text) returns bigint
language plpgsql security definer set search_path='' as $$
declare r public.profiles; s numeric; d numeric; o bigint; n int;
begin
  select * into r from public.profiles where id=auth.uid();
  if not found then raise exception '請先登入'; end if;
  if r.company_name='' or r.address='' or r.phone='' then raise exception '請先到「我的」填寫公司名、地址和電話'; end if;
  n:=coalesce(jsonb_array_length(p_items),0);
  if n=0 then raise exception '購物車是空的'; end if;
  if n>200 or exists(select 1 from jsonb_to_recordset(p_items) as i(qty int) where i.qty is null or i.qty not between 1 and 99999) then raise exception '數量無效'; end if;
  if exists(select 1 from jsonb_to_recordset(p_items) as i(product_id bigint,spec text)
    left join public.products p on p.id=i.product_id and p.is_listed
    where p.id is null or (cardinality(p.specs)>0 and not coalesce(i.spec,'')=any(p.specs)))
    then raise exception '有商品已下架或規格已更改，請先從購物車移除'; end if;
  select round(sum(p.unit_price*i.qty),2) into s from jsonb_to_recordset(p_items) as i(product_id bigint,qty int) join public.products p on p.id=i.product_id;
  d:=public.coupon_discount(p_code,s);
  insert into public.orders(user_id,company_name,address,phone,subtotal,discount,total,coupon_code)
    values(r.id,r.company_name,r.address,r.phone,s,d,s-d,nullif(upper(trim(p_code)),'')) returning id into o;
  insert into public.order_items(order_id,product_id,product_name,spec,qty,unit_price)
    select o,p.id,p.name,coalesce(i.spec,''),i.qty,p.unit_price from jsonb_to_recordset(p_items) as i(product_id bigint,spec text,qty int) join public.products p on p.id=i.product_id;
  return o;
end $$;

create function public.request_deletion(p_order bigint) returns void language sql security definer set search_path='' as
$$ update public.orders set delete_requested=true where id=p_order and user_id=auth.uid() $$;

create function public.admin_chats() returns table(user_id uuid,company text,last text,at timestamptz,waiting boolean)
language sql stable security definer set search_path='' as $$
  select distinct on(m.user_id) m.user_id,p.company_name,left(m.text,60),m.created_at,not m.from_admin
  from public.messages m join public.profiles p on p.id=m.user_id where public.is_admin() order by m.user_id,m.id desc $$;

-- App Store 規定 app 內要能刪除帳號；訂單會保留給公司對帳
create function public.delete_my_account() returns void language plpgsql security definer set search_path='' as $$
begin
  if public.is_admin() then raise exception '管理員帳號不能在這裡刪除'; end if;
  delete from auth.users where id=auth.uid();
end $$;

alter table public.profiles enable row level security;
alter table public.products enable row level security;
alter table public.favourites enable row level security;
alter table public.announcements enable row level security;
alter table public.ads enable row level security;
alter table public.coupons enable row level security;
alter table public.contact enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.messages enable row level security;

create policy p1 on public.profiles for select to authenticated using(id=auth.uid() or public.is_admin());
create policy p1 on public.products for select to authenticated using(is_listed or public.is_admin());
create policy p2 on public.products for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy p1 on public.favourites for all to authenticated using(user_id=auth.uid()) with check(user_id=auth.uid());
create policy p1 on public.announcements for select to authenticated using(true);
create policy p2 on public.announcements for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy p1 on public.ads for select to authenticated using(true);
create policy p2 on public.ads for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy p1 on public.coupons for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy p1 on public.contact for select to authenticated using(true);
create policy p2 on public.contact for update to authenticated using(public.is_admin()) with check(public.is_admin());
create policy p1 on public.orders for select to authenticated using(user_id=auth.uid() or public.is_admin());
create policy p2 on public.orders for update to authenticated using(public.is_admin()) with check(public.is_admin());
create policy p3 on public.orders for delete to authenticated using(public.is_admin());
create policy p1 on public.order_items for select to authenticated using(exists(select 1 from public.orders o where o.id=order_id and (o.user_id=auth.uid() or public.is_admin())));
create policy p1 on public.messages for select to authenticated using(user_id=auth.uid() or public.is_admin());
create policy p2 on public.messages for insert to authenticated with check((user_id=auth.uid() and not from_admin) or (public.is_admin() and from_admin));

revoke all on all tables in schema public from anon,authenticated;
grant select on public.profiles,public.orders,public.order_items to authenticated;
grant update(status,delete_requested),delete on public.orders to authenticated;
grant select,insert,update,delete on public.products,public.favourites,public.announcements,public.ads,public.coupons to authenticated;
grant select,update on public.contact to authenticated;
grant select,insert on public.messages to authenticated;
revoke execute on all functions in schema public from public,anon;
grant execute on function public.is_admin(),public.update_profile(text,text,text),public.coupon_discount(text,numeric),
  public.place_order(jsonb,text),public.request_deletion(bigint),public.admin_chats(),public.delete_my_account() to authenticated;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values('images','images',true,5242880,array['image/jpeg']);
create policy "dhy admin upload" on storage.objects for insert to authenticated with check(bucket_id='images' and public.is_admin());
