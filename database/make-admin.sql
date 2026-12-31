-- 先在 app 註冊您自己的帳號，再把下面的電郵改成您的，按 Run。
-- 結果應顯示 1 row；沒有的話，表示電郵打錯或還沒註冊。
update public.profiles set is_admin=true, company_name='訂貨易管理員'
where id=(select id from auth.users where email=lower('請改成您的電郵')) returning id;
