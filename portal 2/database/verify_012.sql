begin;
-- Rollback-only checks for 012 (marking audit trail). Run after 001-012. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(uid text) returns void language sql as $$ select set_config('request.jwt.claim.sub',uid,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.rev() returns int language sql as $$ select (public.fc_session('06')->'state'->'submissions'->'fc12-l@example.invalid'->>'revision')::int $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at) values
 ('12000000-0000-4000-8000-000000000001','fc12-admin@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('12000000-0000-4000-8000-000000000002','fc12-t@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('12000000-0000-4000-8000-000000000003','fc12-l@example.invalid',now(),'authenticated','authenticated',now(),now());
insert into public.fc_members(email,name,role,active) values ('fc12-admin@example.invalid','Test admin','admin',true);
set local role authenticated;
select pg_temp.as_user('12000000-0000-4000-8000-000000000001');
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc12-t@example.invalid","name":"Teacher"}');
 perform public.fc_manage('add_learner','{"email":"fc12-l@example.invalid","name":"Learner"}');
 perform public.fc_manage('assign_learner','{"email":"fc12-l@example.invalid","teacher":"fc12-t@example.invalid"}');
 perform public.fc_write('06','release','{"mode":"all","selected":[],"openAt":"","dueAt":""}',(public.fc_session('06')->'state'->>'revision')::int);
end $$;

-- Draft (saved twice, logged once), submit, marking draft, return, contest, reopen, re-mark, accept.
select pg_temp.as_user('12000000-0000-4000-8000-000000000003');
do $$ begin
 perform public.fc_write('06','save','{"answers":["a","","",""]}',0);
 perform public.fc_write('06','save','{"answers":["a","b","",""]}',pg_temp.rev());
 perform public.fc_write('06','submit','{"answers":["a","b","c","d"]}',pg_temp.rev());
end $$;
select pg_temp.as_user('12000000-0000-4000-8000-000000000002');
do $$ begin
 perform public.fc_write('06','grade','{"email":"fc12-l@example.invalid","scores":["2","","",""],"feedback":"","action":"save"}',pg_temp.rev());
 perform public.fc_write('06','grade','{"email":"fc12-l@example.invalid","scores":["2","1","2","1"],"feedback":"First","action":"return"}',pg_temp.rev());
end $$;
select pg_temp.as_user('12000000-0000-4000-8000-000000000003');
do $$ begin perform public.fc_write('06','respond','{"choice":"contest","message":"Question 2 please"}',pg_temp.rev()); end $$;
select pg_temp.as_user('12000000-0000-4000-8000-000000000002');
do $$ begin
 perform public.fc_write('06','reopen','{"email":"fc12-l@example.invalid"}',pg_temp.rev());
 perform public.fc_write('06','grade','{"email":"fc12-l@example.invalid","scores":["2","2","2","1"],"feedback":"Second","action":"return"}',pg_temp.rev());
 perform pg_temp.check(pg_temp.fails($q$select public.fc_marking_trail('06','fc12-l@example.invalid')$q$),'teacher read the trail');
end $$;
select pg_temp.as_user('12000000-0000-4000-8000-000000000003');
do $$ begin
 perform public.fc_write('06','respond','{"choice":"accept"}',pg_temp.rev());
 perform pg_temp.check(pg_temp.fails($q$select public.fc_marking_trail('06','fc12-l@example.invalid')$q$),'learner read the trail');
 perform pg_temp.check(pg_temp.fails('select * from public.fc_marking_log'),'direct table access');
end $$;

select pg_temp.as_user('12000000-0000-4000-8000-000000000001');
do $$ declare t jsonb:=public.fc_marking_trail('06','fc12-l@example.invalid'); begin
 perform pg_temp.check((select string_agg(x->>'event',',' order by n) from jsonb_array_elements(t) with ordinality a(x,n))
  ='started,submitted,marking_saved,returned,contested,reopened,returned,accepted','wrong steps: '||t::text);
 perform pg_temp.check(t->3->>'name'='Teacher' and t->3->>'role'='teacher' and t->4->>'name'='Learner','wrong people');
 perform pg_temp.check(t->4->'detail'->>'message'='Question 2 please','contest message missing');
 perform pg_temp.check(t->6->'detail'->'previous'='[2,1,2,1]' and t->6->'detail'->'scores'='[2,2,2,1]' and (t->6->'detail'->>'afterContest')::boolean,'re-mark lacks old and new scores');
 perform pg_temp.check(not (t->3->'detail'->>'afterContest')::boolean,'first marking flagged as after a contest');
 perform pg_temp.check((select bool_and((x->>'at') is not null) from jsonb_array_elements(t) x),'time missing');
end $$;

reset role;
do $$ begin
 perform pg_temp.check(pg_temp.fails($q$update public.fc_marking_log set event='accepted' where learner='fc12-l@example.invalid'$q$),'log was editable');
 perform pg_temp.check(pg_temp.fails($q$delete from public.fc_marking_log where learner='fc12-l@example.invalid'$q$),'log was deletable');
end $$;
select 'PASS: every marking step logged with person, time, old and new scores; contest and re-mark linked; admin-only; append-only. Test data rolled back.';
rollback;
