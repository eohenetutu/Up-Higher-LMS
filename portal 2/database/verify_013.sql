begin;
-- Rollback-only checks for 013 (archive or delete a learner). Run after 001-013. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(uid text) returns void language sql as $$ select set_config('request.jwt.claim.sub',uid,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.rev(e text) returns int language sql as $$ select coalesce((public.fc_session('06')->'state'->'submissions'->e->>'revision')::int,0) $$;
create function pg_temp.person(e text) returns jsonb language sql as $$ select x from jsonb_array_elements(public.fc_people()->'learners') x where x->>'email'=e $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at) values
 ('13000000-0000-4000-8000-000000000001','fc13-admin@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('13000000-0000-4000-8000-000000000002','fc13-t@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('13000000-0000-4000-8000-000000000003','fc13-a@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('13000000-0000-4000-8000-000000000004','fc13-b@example.invalid',now(),'authenticated','authenticated',now(),now());
insert into public.fc_members(email,name,role,active) values ('fc13-admin@example.invalid','Test admin','admin',true);
set local role authenticated;
select pg_temp.as_user('13000000-0000-4000-8000-000000000001');
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc13-t@example.invalid","name":"Teacher"}');
 perform public.fc_manage('add_learner','{"email":"fc13-a@example.invalid","name":"Ama"}');
 perform public.fc_manage('add_learner','{"email":"fc13-b@example.invalid","name":"Ben"}');
 perform public.fc_manage('assign_learner','{"email":"fc13-a@example.invalid","teacher":"fc13-t@example.invalid"}');
 perform public.fc_manage('assign_learner','{"email":"fc13-b@example.invalid","teacher":"fc13-t@example.invalid"}');
 perform public.fc_write('06','release','{"mode":"selected","selected":["fc13-a@example.invalid","fc13-b@example.invalid"],"openAt":"","dueAt":""}',(public.fc_session('06')->'state'->>'revision')::int);
 perform public.fc_write('07','release','{"mode":"selected","selected":["fc13-a@example.invalid"],"openAt":"","dueAt":""}',(public.fc_session('07')->'state'->>'revision')::int);
end $$;
-- Both learners submit, are marked and accept; the register covers both.
select pg_temp.as_user('13000000-0000-4000-8000-000000000003');
select public.fc_write('06','submit','{"answers":["a","b","c","d"]}',0) is not null;
select pg_temp.as_user('13000000-0000-4000-8000-000000000004');
select public.fc_write('06','submit','{"answers":["a","b","c","d"]}',0) is not null;
select pg_temp.as_user('13000000-0000-4000-8000-000000000002');
do $$ begin
 perform public.fc_write('06','grade','{"email":"fc13-a@example.invalid","scores":["2","1","2","1"],"feedback":"Good","action":"return"}',pg_temp.rev('fc13-a@example.invalid'));
 perform public.fc_write('06','grade','{"email":"fc13-b@example.invalid","scores":["2","1","2","1"],"feedback":"Good","action":"return"}',pg_temp.rev('fc13-b@example.invalid'));
 perform public.fc_write('06','attendance','{"date":"2031-01-05","rows":{"fc13-a@example.invalid":{"status":"present","note":""},"fc13-b@example.invalid":{"status":"late","note":""}}}',0);
end $$;
select pg_temp.as_user('13000000-0000-4000-8000-000000000003');
select public.fc_write('06','respond','{"choice":"accept"}',pg_temp.rev('fc13-a@example.invalid')) is not null;

-- Archive: no access, everything kept; reinstate: back where they left off.
select pg_temp.as_user('13000000-0000-4000-8000-000000000001');
do $$ declare before jsonb; begin
 before:=public.fc_session('06')->'state'->'submissions'->'fc13-a@example.invalid';
 perform public.fc_manage('drop_learner','{"email":"fc13-a@example.invalid","reason":"Moved away"}');
 perform pg_temp.check(pg_temp.person('fc13-a@example.invalid')->>'droppedAt' is not null,'archived learner missing from the admin roster');
 perform pg_temp.check(public.fc_session('06')->'state'->'submissions'->'fc13-a@example.invalid'=before,'archiving changed the work');
 perform pg_temp.check(public.fc_marking_trail('06','fc13-a@example.invalid')<>'[]','archiving lost the audit trail');
 perform pg_temp.as_user('13000000-0000-4000-8000-000000000003');
 perform pg_temp.check(pg_temp.fails('select public.fc_catalogue()') and pg_temp.fails($q$select public.fc_session('06')$q$) and pg_temp.fails('select public.fc_dashboard()'),'archived learner still has access');
 perform pg_temp.as_user('13000000-0000-4000-8000-000000000001');
 perform public.fc_manage('reinstate_learner','{"email":"fc13-a@example.invalid"}');
 perform pg_temp.as_user('13000000-0000-4000-8000-000000000003');
 perform pg_temp.check((public.fc_dashboard()->'me'->>'total')::numeric=6 and (public.fc_dashboard()->'me'->>'attended')::int=1,'reinstated learner lost progress');
 perform pg_temp.check(public.fc_session('07')->'state'->'release'->>'mode'='all','reinstated learner lost a selected release');
end $$;

-- Delete: admin only, email must be repeated, staff are refused.
do $$ begin
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('delete_learner','{"email":"fc13-b@example.invalid","confirm":"fc13-b@example.invalid"}')$q$),'learner deleted a learner');
 perform pg_temp.as_user('13000000-0000-4000-8000-000000000002');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('delete_learner','{"email":"fc13-a@example.invalid","confirm":"fc13-a@example.invalid"}')$q$),'teacher deleted a learner');
 perform pg_temp.as_user('13000000-0000-4000-8000-000000000001');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('delete_learner','{"email":"fc13-a@example.invalid"}')$q$),'deleted without confirmation');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('delete_learner','{"email":"fc13-a@example.invalid","confirm":"fc13-b@example.invalid"}')$q$),'deleted with the wrong confirmation');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('delete_learner','{"email":"fc13-t@example.invalid","confirm":"fc13-t@example.invalid"}')$q$),'deleted a teacher');
 perform pg_temp.check(pg_temp.person('fc13-a@example.invalid') is not null,'a refused delete removed the learner');
 -- An archived learner can be deleted too.
 perform public.fc_manage('drop_learner','{"email":"fc13-a@example.invalid","reason":"Left"}');
 perform public.fc_manage('delete_learner','{"email":"fc13-a@example.invalid","confirm":" FC13-A@example.invalid "}');
 perform pg_temp.check(pg_temp.person('fc13-a@example.invalid') is null,'deleted learner still on the roster');
 perform pg_temp.check(public.fc_marking_trail('06','fc13-b@example.invalid')<>'[]','another learner''s trail was deleted');
 perform pg_temp.check(public.fc_session('06')->'state'->'submissions' ? 'fc13-b@example.invalid','another learner''s work was deleted');
 perform pg_temp.check(public.fc_session('06')->'state'->'attendance'->'2031-01-05'->'rows'='{"fc13-b@example.invalid":{"status":"late","note":""}}','register wrong after delete');
 perform pg_temp.check(public.fc_session('06')->'state'->'release'->'selected'='["fc13-b@example.invalid"]' and public.fc_session('06')->'state'->'release'->>'mode'='selected','shared release wrong after delete');
 perform pg_temp.check(public.fc_session('07')->'state'->'release'->>'mode'='closed','release left open to nobody');
 perform pg_temp.as_user('13000000-0000-4000-8000-000000000003');
 perform pg_temp.check(pg_temp.fails('select public.fc_catalogue()'),'deleted learner still has access');
end $$;

reset role;
do $$ declare e text:='fc13-a@example.invalid'; begin
 perform pg_temp.check(not exists(select 1 from public.fc_members where email=e) and not exists(select 1 from public.fc_responses where email=e)
  and not exists(select 1 from public.fc_marking_log where learner=e) and not exists(select 1 from public.fc_attendance where data ? e)
  and not exists(select 1 from public.fc_sessions where release::text like '%'||e||'%') and not exists(select 1 from auth.users where email=e),'something was left behind');
 perform pg_temp.check(pg_temp.fails($q$delete from public.fc_marking_log where learner='fc13-b@example.invalid'$q$),'marking log unlocked after a delete');
end $$;
-- The same email can be enrolled again later, with an empty record.
set local role authenticated;
select pg_temp.as_user('13000000-0000-4000-8000-000000000001');
do $$ begin
 perform public.fc_manage('add_learner','{"email":"fc13-a@example.invalid","name":"Ama"}');
 perform pg_temp.check(not (public.fc_session('06')->'state'->'submissions' ? 'fc13-a@example.invalid'),'old work came back');
end $$;
select 'PASS: archive blocks access and keeps everything, reinstate resumes; delete is admin-only, confirmed, and removes every record of that learner only. Test data rolled back.';
rollback;
