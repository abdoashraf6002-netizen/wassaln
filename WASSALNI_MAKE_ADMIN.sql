-- Run only after the owner has created and confirmed this Auth account.
do $$
declare target_id uuid;
begin
  select id into target_id from auth.users
  where lower(email)=lower('Abdoashraf6002@gmail.com')
  limit 1;
  if target_id is null then
    raise exception 'لم يتم العثور على الحساب. أنشئ الحساب وأكّد البريد أولًا.';
  end if;
  insert into public.w_profiles(id,full_name,role)
  values(target_id,'مدير وصّلني','admin')
  on conflict(id) do update set role='admin', full_name='مدير وصّلني';
end $$;
