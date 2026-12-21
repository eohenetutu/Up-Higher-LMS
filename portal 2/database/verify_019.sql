-- Rollback-only checks for 019 (backup). Run after 001-019. Nothing is kept.
begin;
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','19000000-0000-4000-8000-00000000000'||n,true) $$;
insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
 select ('19000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now()
 from (values (1,'fc19-admin@example.invalid'),(2,'fc19-t@example.invalid'),(3,'fc19-a@example.invalid'),(4,'fc19-b@example.invalid')) v(n,e);
insert into public.fc_members(email,name,role,active) values ('fc19-admin@example.invalid','Test admin','admin',true);
update public.fc_sessions set release='{"mode":"all","selected":[],"openAt":"","dueAt":""}' where id='03';
create table pg_temp.keep(k text primary key,v jsonb);grant all on pg_temp.keep to authenticated;
create function pg_temp.rest(apply boolean) returns jsonb language sql as $$ select public.fc_restore((select v from pg_temp.keep where k='backup'),apply) $$;
create function pg_temp.counts() returns jsonb language sql security definer as $$ select jsonb_build_array((select count(*) from public.fc_members),(select count(*) from public.fc_responses),(select count(*) from public.fc_marking_log),(select count(*) from public.fc_visits),(select count(*) from public.fc_feedback_items)) $$;
create function pg_temp.trail() returns bigint language sql security definer as $$ select count(*) from public.fc_marking_log where learner='fc19-a@example.invalid' $$;
create function pg_temp.reg() returns jsonb language sql security definer as $$ select data from public.fc_attendance where session_id='03' and meeting='2019-01-05' $$;
set local role authenticated;
select pg_temp.as_user(1);
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc19-t@example.invalid","name":"Teacher Tee"}');
 perform public.fc_manage('add_learner','{"email":"fc19-a@example.invalid","name":"Ama"}');
 perform public.fc_manage('add_learner','{"email":"fc19-b@example.invalid","name":"Ben"}');
 perform public.fc_manage('assign_learner','{"email":"fc19-a@example.invalid","teacher":"fc19-t@example.invalid"}');
 perform public.fc_save_details('{"email":"fc19-a@example.invalid","dob":"2005-01-01","phone":"0240000000"}');
 perform public.fc_write('03','attendance','{"date":"2019-01-05","rows":{"fc19-a@example.invalid":{"status":"present","note":""},"fc19-b@example.invalid":{"status":"late","note":""}}}',0);
end $$;
select pg_temp.as_user(3);
do $$ begin
 perform public.fc_write('03','submit','{"answers":["one","two","three","four"]}',0);
 perform public.fc_feedback_write('send','{"message":"Hello"}');
 perform pg_temp.check(pg_temp.fails('select public.fc_backup()') and pg_temp.fails('select public.fc_backup_status()') and pg_temp.fails($q$select public.fc_restore('{}',false)$q$),'a learner reached the backup');
end $$;
select pg_temp.as_user(2);
do $$ begin
 perform public.fc_write('03','grade','{"email":"fc19-a@example.invalid","scores":["2","1","2","1"],"feedback":"Good","action":"return"}',1);
 perform pg_temp.check(pg_temp.fails('select public.fc_backup()') and pg_temp.fails($q$select public.fc_restore('{}',false)$q$),'a teacher reached the backup');
end $$;
select pg_temp.as_user(1);
do $$ declare c0 jsonb; c jsonb; t0 bigint; begin
 insert into pg_temp.keep values('backup',public.fc_backup());
 c0:=pg_temp.counts();t0:=pg_temp.trail();
 perform pg_temp.check(public.fc_backup_status()->>'lastDownload' is not null,'download not recorded');
 c:=pg_temp.rest(true);
 perform pg_temp.check((c->>'members')::int=0 and (c->>'responses')::int=0 and (c->>'attendance')::int=0 and (c->>'markingLog')::int=0 and (c->>'visits')::int=0 and (c->>'feedback')::int=0 and (c->>'sessions')::int=0 and pg_temp.counts()=c0,'restoring onto complete records changed something: '||c::text);
 -- Lose a learner completely, and change another's register mark since the backup.
 perform public.fc_manage('delete_learner','{"email":"fc19-a@example.invalid","confirm":"fc19-a@example.invalid"}');
 perform public.fc_write('03','attendance','{"date":"2019-01-05","rows":{"fc19-b@example.invalid":{"status":"absent","note":"newer"}}}',(public.fc_session('03')->'state'->'attendance'->'2019-01-05'->>'revision')::int);
 c:=pg_temp.rest(false);
 perform pg_temp.check((c->>'members')::int=1 and c->'names'='["Ama"]' and (c->>'responses')::int=1 and (c->>'attendance')::int=1 and (c->>'feedback')::int=1 and pg_temp.trail()=0,'counting wrong, or it changed records: '||c::text);
 perform pg_temp.rest(true);
 perform pg_temp.check(pg_temp.counts()=c0 and pg_temp.trail()=t0,'records did not all come back, or were logged twice');
 perform pg_temp.check(pg_temp.reg()->'fc19-a@example.invalid'->>'status'='present' and pg_temp.reg()->'fc19-b@example.invalid'->>'status'='absent','the register lost a newer mark or did not come back');
 perform pg_temp.check((select x->>'teacher' from jsonb_array_elements(public.fc_directory()) x where x->>'email'='fc19-a@example.invalid')='fc19-t@example.invalid' and (select x->>'phone' from jsonb_array_elements(public.fc_directory()) x where x->>'email'='fc19-a@example.invalid')='0240000000','teacher or details not restored');
 perform pg_temp.check(public.fc_session('03')->'state'->'submissions'->'fc19-a@example.invalid'->'published'->'scores'='[2,1,2,1]','marks not restored: '||(public.fc_session('03')->'state'->'submissions'->'fc19-a@example.invalid')::text);
 perform pg_temp.check(pg_temp.fails($q$select public.fc_restore('{"format":"x"}',true)$q$) and pg_temp.fails($q$select public.fc_restore('{"format":"dwc-portal-backup","version":1,"tables":{}}',true)$q$) and pg_temp.fails('select * from public.fc_backup_log'),'bad file accepted or log exposed');
end $$;
-- Work done after a restore is still logged.
select pg_temp.as_user(4);
do $$ begin perform public.fc_write('03','save','{"answers":["x","","",""]}',0); end $$;
reset role;
select pg_temp.check(exists(select 1 from public.fc_marking_log where learner='fc19-b@example.invalid' and event='started'),'the marking log stopped working');
rollback;
select 'verify_019 passed' result;
