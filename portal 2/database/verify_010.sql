begin;
-- Rollback-only checks for 010 (admin assigns learners to teachers). Run after 001-010. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(uid text) returns void language sql as $$ select set_config('request.jwt.claim.sub',uid,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.rev(p_session text,p_email text) returns int language sql as $$ select (public.fc_session(p_session)->'state'->'submissions'->p_email->>'revision')::int $$;
create function pg_temp.names(j jsonb) returns text language sql as $$ select string_agg(x->>'name',',' order by x->>'name') from jsonb_array_elements(j) x $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at) values
 ('10000000-0000-4000-8000-000000000001','fc10-admin@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('10000000-0000-4000-8000-000000000002','fc10-t1@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('10000000-0000-4000-8000-000000000003','fc10-t2@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('10000000-0000-4000-8000-000000000004','fc10-a@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('10000000-0000-4000-8000-000000000005','fc10-b@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('10000000-0000-4000-8000-000000000006','fc10-c@example.invalid',now(),'authenticated','authenticated',now(),now());
update public.fc_members set active=false where role<>'admin';
insert into public.fc_members(email,name,role,active) values ('fc10-admin@example.invalid','Test admin','admin',true);
set local role authenticated;

-- Admin sets up two teachers and three learners: A goes to T1, B to T2, C stays unassigned.
select pg_temp.as_user('10000000-0000-4000-8000-000000000001');
do $$ declare p jsonb; begin
 perform public.fc_manage('add_teacher','{"email":"fc10-t1@example.invalid","name":"Teacher One"}');
 perform public.fc_manage('add_teacher','{"email":"fc10-t2@example.invalid","name":"Teacher Two"}');
 perform public.fc_manage('add_learner','{"email":"fc10-a@example.invalid","name":"Learner A"}');
 perform public.fc_manage('add_learner','{"email":"fc10-b@example.invalid","name":"Learner B"}');
 perform public.fc_manage('add_learner','{"email":"fc10-c@example.invalid","name":"Learner C"}');
 perform public.fc_manage('assign_learner','{"email":"fc10-a@example.invalid","teacher":"fc10-t1@example.invalid"}');
 p:=public.fc_manage('assign_learner','{"email":"fc10-b@example.invalid","teacher":"fc10-t2@example.invalid"}');
 perform pg_temp.check((select x->>'teacherName' from jsonb_array_elements(p->'learners') x where x->>'email'='fc10-a@example.invalid')='Teacher One','admin roster lacks teacher name');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('assign_learner','{"email":"fc10-a@example.invalid","teacher":"fc10-b@example.invalid"}')$q$),'learner used as a teacher');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('assign_learner','{"email":"fc10-t1@example.invalid","teacher":"fc10-t2@example.invalid"}')$q$),'teacher assigned as a learner');
 perform public.fc_write('03','release','{"mode":"all","selected":[],"openAt":"","dueAt":""}',(public.fc_session('03')->'state'->>'revision')::int);
end $$;

-- Every learner submits Session 03.
select pg_temp.as_user('10000000-0000-4000-8000-000000000004'); do $$ begin perform public.fc_write('03','submit','{"answers":["a","b","c","d"]}',0); end $$;
select pg_temp.as_user('10000000-0000-4000-8000-000000000005'); do $$ begin perform public.fc_write('03','submit','{"answers":["a","b","c","d"]}',0); end $$;
select pg_temp.as_user('10000000-0000-4000-8000-000000000006'); do $$ begin perform public.fc_write('03','submit','{"answers":["a","b","c","d"]}',0); end $$;

-- Teacher One sees only Learner A, marks A, cannot mark B or C, cannot assign.
select pg_temp.as_user('10000000-0000-4000-8000-000000000002');
do $$ declare s jsonb; begin
 perform pg_temp.check(pg_temp.names(public.fc_people()->'learners')='Learner A','teacher roster not limited to their learners');
 s:=public.fc_session('03');
 perform pg_temp.check(pg_temp.names(s->'state'->'people')='Learner A','teacher session people not limited');
 perform pg_temp.check((select count(*) from jsonb_object_keys(s->'state'->'submissions'))=1,'teacher sees other learners'' submissions');
 perform public.fc_write('03','grade','{"email":"fc10-a@example.invalid","scores":[3,2,3,2],"feedback":"Good","action":"return"}',pg_temp.rev('03','fc10-a@example.invalid'));
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','grade','{"email":"fc10-b@example.invalid","scores":[1,1,1,1],"feedback":"x","action":"return"}',1)$q$),'teacher marked another teacher''s learner');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','grade','{"email":"fc10-c@example.invalid","scores":[1,1,1,1],"feedback":"x","action":"return"}',1)$q$),'teacher marked an unassigned learner');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('assign_learner','{"email":"fc10-c@example.invalid","teacher":"fc10-t1@example.invalid"}')$q$),'teacher assigned a learner');
 perform pg_temp.check(pg_temp.names(public.fc_dashboard()->'learners')='Learner A','teacher dashboard grid not limited');
 perform pg_temp.check(jsonb_array_length(public.fc_dashboard()->'leaderboard')=3,'teacher leaderboard should still list the class');
 -- Attendance: own learner only; register rows of other teachers are kept.
 perform public.fc_write('03','attendance','{"date":"2026-12-14","rows":{"fc10-a@example.invalid":{"status":"present","note":""}}}',0);
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','attendance','{"date":"2026-12-14","rows":{"fc10-b@example.invalid":{"status":"absent","note":""}}}',1)$q$),'teacher took register for another teacher''s learner');
 -- Release to selected learners: own learner only.
 perform public.fc_write('03','release','{"mode":"selected","selected":["fc10-a@example.invalid"],"openAt":"","dueAt":""}',(public.fc_session('03')->'state'->>'revision')::int);
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','release','{"mode":"selected","selected":["fc10-b@example.invalid"],"openAt":"","dueAt":""}',(public.fc_session('03')->'state'->>'revision')::int)$q$),'teacher released to another teacher''s learner');
end $$;

select pg_temp.as_user('10000000-0000-4000-8000-000000000003');
do $$ begin
 perform pg_temp.check(pg_temp.names(public.fc_session('03')->'state'->'people')='Learner B','second teacher sees wrong learners');
 perform public.fc_write('03','attendance','{"date":"2026-12-14","rows":{"fc10-b@example.invalid":{"status":"absent","note":""}}}',1);
 perform public.fc_write('03','release','{"mode":"selected","selected":["fc10-b@example.invalid"],"openAt":"","dueAt":""}',(public.fc_session('03')->'state'->>'revision')::int);
 perform pg_temp.check(public.fc_session('03')->'state'->'release'->'selected'='["fc10-b@example.invalid"]','teacher sees other teachers'' selections');
end $$;

-- Admin sees both registers and both selections, and every learner.
select pg_temp.as_user('10000000-0000-4000-8000-000000000001');
do $$ declare s jsonb; begin s:=public.fc_session('03');
 perform pg_temp.check(s->'state'->'attendance'->'2026-12-14'->'rows' ?& array['fc10-a@example.invalid','fc10-b@example.invalid'],'one teacher''s register overwrote the other''s');
 perform pg_temp.check(s->'state'->'release'->'selected' ?& array['fc10-a@example.invalid','fc10-b@example.invalid'],'one teacher''s selection overwrote the other''s');
 perform pg_temp.check(pg_temp.names(s->'state'->'people')='Learner A,Learner B,Learner C','admin does not see every learner');
 -- Teacher One is away: move all of their learners to Teacher Two.
 perform public.fc_manage('reassign_learners','{"from":"fc10-t1@example.invalid","teacher":"fc10-t2@example.invalid"}');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('reassign_learners','{"from":"fc10-t1@example.invalid","teacher":"fc10-t2@example.invalid"}')$q$),'moved learners from a teacher with none');
 perform pg_temp.check((select x->'history'->-1->>'to' from jsonb_array_elements(public.fc_people()->'learners') x where x->>'email'='fc10-a@example.invalid')='fc10-t2@example.invalid','reassignment not logged');
end $$;

-- After the move: Teacher Two has A and B. Teacher One keeps A's marked work (and can reopen it), but no longer has A on their roster.
select pg_temp.as_user('10000000-0000-4000-8000-000000000003');
do $$ begin perform pg_temp.check(pg_temp.names(public.fc_people()->'learners')='Learner A,Learner B','reassigned learner not with new teacher'); end $$;
select pg_temp.as_user('10000000-0000-4000-8000-000000000002');
do $$ begin
 perform pg_temp.check(coalesce(pg_temp.names(public.fc_people()->'learners'),'')='','old teacher still lists moved learner');
 perform pg_temp.check(public.fc_session('03')->'state'->'submissions' ? 'fc10-a@example.invalid','old marker lost sight of work they marked');
 perform pg_temp.check(public.fc_session('04')->'state'->'people'='[]','old teacher sees moved learner in other sessions');
 perform public.fc_write('03','reopen','{"email":"fc10-a@example.invalid"}',pg_temp.rev('03','fc10-a@example.invalid'));
end $$;
-- New teacher can't change marks the old teacher returned (marker-only rule from 007 still holds).
select pg_temp.as_user('10000000-0000-4000-8000-000000000003');
do $$ begin perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','grade','{"email":"fc10-a@example.invalid","scores":[1,1,1,1],"feedback":"x","action":"return"}',pg_temp.rev('03','fc10-a@example.invalid'))$q$),'new teacher changed old teacher''s marks'); end $$;

-- Unassign: C has no teacher, so only the admin sees C.
select pg_temp.as_user('10000000-0000-4000-8000-000000000001');
do $$ begin perform public.fc_manage('assign_learner','{"email":"fc10-a@example.invalid","teacher":""}');
 perform pg_temp.check((select x->>'teacher' from jsonb_array_elements(public.fc_people()->'learners') x where x->>'email'='fc10-a@example.invalid') is null,'unassign failed'); end $$;

-- Learners can't reach the roster or assignment.
select pg_temp.as_user('10000000-0000-4000-8000-000000000005');
do $$ begin perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('assign_learner','{"email":"fc10-b@example.invalid","teacher":"fc10-t1@example.invalid"}')$q$),'learner assigned themselves');
 perform pg_temp.check(pg_temp.names(public.fc_session('03')->'state'->'people')='Learner B','learner sees others'); end $$;

reset role;
select 'PASS: admin-only assignment and bulk reassignment (logged), teachers see and mark only their learners, shared registers and selections merge, old markers keep their marked work, marker-only rule kept. Test data rolled back.';
rollback;
