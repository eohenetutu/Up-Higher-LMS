begin;
-- Rollback-only checks for 015 (learner directory). Run after 001-015. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','15000000-0000-4000-8000-00000000000'||n,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.entry(e text) returns jsonb language sql as $$ select x from jsonb_array_elements(public.fc_directory()) x where x->>'email'=e $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
 select ('15000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now()
 from (values (1,'fc15-admin@example.invalid'),(2,'fc15-t@example.invalid'),(3,'fc15-a@example.invalid'),(4,'fc15-b@example.invalid'),(5,'fc15-out@example.invalid')) v(n,e);
insert into public.fc_members(email,name,role,active) values ('fc15-admin@example.invalid','Test admin','admin',true);
set local role authenticated;
select pg_temp.as_user(1);
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc15-t@example.invalid","name":"Teacher"}');
 perform public.fc_manage('add_learner','{"email":"fc15-a@example.invalid","name":"Ama"}');
 perform public.fc_manage('add_learner','{"email":"fc15-b@example.invalid","name":"Ben"}');
 perform public.fc_manage('assign_learner','{"email":"fc15-a@example.invalid","teacher":"fc15-t@example.invalid"}');
 perform pg_temp.check(pg_temp.entry('fc15-a@example.invalid')->>'teacherName'='Teacher' and pg_temp.entry('fc15-a@example.invalid')->'dob'='null' and pg_temp.entry('fc15-t@example.invalid') is null,'directory wrong before details are added');
end $$;

-- A learner saves and reads their own details only. Yesterday's and tomorrow's birthdays check the age.
select pg_temp.as_user(3);
do $$ declare today date:=(now() at time zone 'Africa/Accra')::date; begin
 perform pg_temp.check(public.fc_my_details()='{"dob":null,"phone":null}','details not empty at first');
 perform public.fc_save_details(jsonb_build_object('dob',(today+1-interval '18 years')::date,'phone',' 020  000 0001 '));
 perform pg_temp.check(public.fc_my_details()->>'phone'='020 000 0001','own details not saved');
 perform pg_temp.check(pg_temp.fails('select public.fc_directory()'),'a learner opened the directory');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_save_details('{"email":"fc15-b@example.invalid","dob":"","phone":""}')$q$),'a learner changed another learner');
 perform pg_temp.check(pg_temp.fails('select * from public.fc_learner_details'),'the table can be read directly');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_save_details('{"dob":"2999-01-01","phone":""}')$q$),'future date accepted');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_save_details('{"dob":"2005-02-31","phone":""}')$q$),'impossible date accepted');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_save_details('{"dob":"","phone":"call me"}')$q$) and pg_temp.fails($q$select public.fc_save_details('{"dob":"","phone":"12345"}')$q$),'bad phone accepted');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_save_details('{"phone":""}')$q$),'a partial save cleared a detail');
end $$;
select pg_temp.as_user(4);
do $$ begin perform pg_temp.check(public.fc_my_details()->'phone'='null','a learner saw another learner''s phone'); end $$;

-- Teachers get nothing, through these functions or the older ones.
select pg_temp.as_user(2);
do $$ begin
 perform pg_temp.check(pg_temp.fails('select public.fc_directory()') and pg_temp.fails('select public.fc_my_details()') and pg_temp.fails($q$select public.fc_save_details('{"email":"fc15-a@example.invalid","dob":"","phone":""}')$q$),'a teacher reached learner details');
 perform pg_temp.check((public.fc_people()::text||public.fc_session('06')::text||public.fc_dashboard()::text) not like '%020 000 0001%','a teacher view contains a phone number');
end $$;
select pg_temp.as_user(5);
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_directory()') and pg_temp.fails('select public.fc_my_details()'),'an unenrolled user got in'); end $$;

-- The admin sees everything, can correct it, and archiving keeps it.
select pg_temp.as_user(1);
do $$ declare today date:=(now() at time zone 'Africa/Accra')::date; begin
 perform pg_temp.check((pg_temp.entry('fc15-a@example.invalid')->>'age')::int=17 and (pg_temp.entry('fc15-a@example.invalid')->>'updatedBySelf')::boolean,'age wrong the day before a birthday');
 perform public.fc_save_details(jsonb_build_object('email','fc15-a@example.invalid','dob',(today-interval '18 years')::date,'phone','+233 20 000 0002'));
 perform pg_temp.check((pg_temp.entry('fc15-a@example.invalid')->>'age')::int=18 and pg_temp.entry('fc15-a@example.invalid')->>'phone'='+233 20 000 0002' and pg_temp.entry('fc15-a@example.invalid')->>'updatedBy'='Test admin','admin correction not saved');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_save_details('{"email":"fc15-t@example.invalid","dob":"","phone":""}')$q$),'details saved for a teacher');
 perform public.fc_manage('drop_learner','{"email":"fc15-a@example.invalid","reason":"Moved"}');
 perform pg_temp.check((pg_temp.entry('fc15-a@example.invalid')->>'dropped')::boolean and pg_temp.entry('fc15-a@example.invalid')->>'phone' is not null,'archiving lost the details');
 perform public.fc_manage('delete_learner','{"email":"fc15-a@example.invalid","confirm":"fc15-a@example.invalid"}');
 perform pg_temp.check(pg_temp.entry('fc15-a@example.invalid') is null,'deleted learner still listed');
end $$;
reset role;
do $$ begin perform pg_temp.check(not exists(select 1 from public.fc_learner_details where email='fc15-a@example.invalid'),'details survived a permanent delete'); end $$;
set local role anon;
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_directory()') and pg_temp.fails('select public.fc_my_details()'),'anonymous access'); end $$;
select 'PASS: only the admin sees the directory; learners manage their own details; teachers see none; archive keeps and delete removes them. Test data rolled back.';
rollback;
