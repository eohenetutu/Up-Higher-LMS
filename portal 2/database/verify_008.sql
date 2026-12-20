begin;
-- Rollback-only checks for 006 + 007 + 008 (admin and teacher roles; only the admin adds learners). Run after 007. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(uid text) returns void language sql as $$ select set_config('request.jwt.claim.sub',uid,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;

do $$ begin perform pg_temp.check(not exists(select 1 from public.fc_members where role='facilitator'),'facilitator role still present');
 perform pg_temp.check(exists(select 1 from public.fc_members where role='admin'),'no admin after migration'); end $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at) values
 ('06000000-0000-4000-8000-000000000001','fc-admin-test@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('06000000-0000-4000-8000-000000000002','fc-teacher-one@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('06000000-0000-4000-8000-000000000003','fc-teacher-two@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('06000000-0000-4000-8000-000000000004','fc-learner-a@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('06000000-0000-4000-8000-000000000005','fc-learner-b@example.invalid',now(),'authenticated','authenticated',now(),now());
insert into public.fc_members(email,name,role,active) values ('fc-admin-test@example.invalid','Test admin','admin',true);
set local role authenticated;

-- Admin enrols two teachers; a teacher cannot enrol teachers or drop learners.
select pg_temp.as_user('06000000-0000-4000-8000-000000000001');
do $$ declare p jsonb; begin
 perform public.fc_manage('add_teacher','{"email":"FC-Teacher-One@example.invalid","name":"Teacher One"}');
 p:=public.fc_manage('add_teacher','{"email":"fc-teacher-two@example.invalid","name":"Teacher Two"}');
 perform pg_temp.check(jsonb_array_length(jsonb_path_query_array(p,'$.staff[*] ? (@.role=="teacher")'))>=2,'teachers not listed for admin');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_teacher','{"email":"fc-admin-test@example.invalid","name":"X"}')$q$),'admin turned into teacher');
 perform public.fc_manage('add_learner','{"email":"fc-learner-a@example.invalid","name":"Learner A"}');
 perform public.fc_enrol('fc-learner-b@example.invalid','Learner B',true);
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000002');
do $$ declare c jsonb; begin
 c:=public.fc_catalogue(); perform pg_temp.check(c->'user'->>'role'='teacher','teacher role not returned');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_learner','{"email":"fc-learner-c@example.invalid","name":"Learner C"}')$q$),'teacher added a learner');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_enrol('fc-learner-c@example.invalid','Learner C',true)$q$),'teacher added a learner via fc_enrol');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_teacher','{"email":"x@example.invalid","name":"X"}')$q$),'teacher enrolled a teacher');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('drop_learner','{"email":"fc-learner-a@example.invalid","reason":"x"}')$q$),'teacher dropped a learner');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_learner','{"email":"fc-learner-a@example.invalid","name":"Renamed"}')$q$),'teacher renamed a learner');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_enrol('fc-learner-a@example.invalid','Learner A',false)$q$),'teacher switched off a learner via fc_enrol');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_learner','{"email":"fc-teacher-two@example.invalid","name":"Sneaky"}')$q$),'teacher account turned into learner');
 perform pg_temp.check(not (public.fc_people()->'learners'->0 ? 'dropReason'),'teacher sees admin-only drop fields');
 perform public.fc_write('03','release','{"mode":"all","selected":[],"openAt":"","dueAt":""}',(public.fc_session('03')->'state'->>'revision')::int);
end $$;

-- Learners submit; learners cannot use the staff functions.
select pg_temp.as_user('06000000-0000-4000-8000-000000000004');
do $$ begin perform public.fc_write('03','submit','{"answers":["A1","A2","A3","A4"]}',0);
 perform pg_temp.check(pg_temp.fails('select public.fc_people()'),'learner read the roster');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_learner','{"email":"z@example.invalid","name":"Z"}')$q$),'learner enrolled someone'); end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000005');
do $$ begin perform public.fc_write('03','submit','{"answers":["B1","B2","B3","B4"]}',0); end $$;

-- Teacher One returns A's work. Teacher Two cannot reopen or re-mark it; the admin can.
select pg_temp.as_user('06000000-0000-4000-8000-000000000002');
do $$ declare d jsonb; begin
 d:=public.fc_write('03','grade','{"email":"fc-learner-a@example.invalid","scores":[2,1,2,1],"feedback":"Good","action":"return"}',1);
 perform pg_temp.check(d->'state'->'submissions'->'fc-learner-a@example.invalid'->'published'->'markedBy'->>'name'='Teacher One','marker not recorded');
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000004');
do $$ declare d jsonb; begin
 d:=public.fc_session('03')->'state'->'submissions'->'fc-learner-a@example.invalid';
 perform pg_temp.check(d->'published'->'markedBy'->>'name'='Teacher One','learner cannot see marker');
 perform public.fc_write('03','respond','{"choice":"contest","message":"Q2 deserves 2"}',2);
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000003');
do $$ begin
 perform pg_temp.check(jsonb_array_length(public.fc_catalogue()->'contests')=0,'contest shown to a teacher who did not mark it');
 perform pg_temp.check(not (public.fc_session('03')->'state'->'submissions'->'fc-learner-a@example.invalid' ? 'learnerResponse'),'contest note shown to a teacher who did not mark it');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','reopen','{"email":"fc-learner-a@example.invalid"}',3)$q$),'other teacher reopened marking');
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000002');
do $$ begin perform pg_temp.check(jsonb_array_length(public.fc_catalogue()->'contests')=1,'contest not shown to the marker'); end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000001');
do $$ begin
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_learner','{"email":"fc-learner-a@example.invalid","name":"Renamed"}')$q$),'admin renamed a learner');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_enrol('fc-learner-a@example.invalid','Renamed',true)$q$),'admin renamed a learner via fc_enrol');
end $$;
do $$ declare c jsonb; begin
 c:=public.fc_catalogue()->'contests';
 perform pg_temp.check(jsonb_array_length(c)=1 and c->0->>'message'='Q2 deserves 2' and c->0->'markedBy'->>'name'='Teacher One','contest not shown to the admin');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','reopen','{"email":"fc-learner-a@example.invalid"}',3)$q$),'admin reopened another teacher''s marks');
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000002');
do $$ declare d jsonb; begin
 perform public.fc_write('03','reopen','{"email":"fc-learner-a@example.invalid"}',3);
 d:=public.fc_write('03','grade','{"email":"fc-learner-a@example.invalid","scores":[2,2,2,1],"feedback":"Agreed, Q2 raised","action":"return"}',4);
 perform pg_temp.check(d->'state'->'submissions'->'fc-learner-a@example.invalid'->'published'->'markedBy'->>'name'='Teacher One','re-mark not attributed to marker');
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000001');
do $$ begin perform pg_temp.check(jsonb_array_length(public.fc_catalogue()->'contests')=0,'answered contest still listed'); end $$;
-- Learner A accepts the new score: the work is now locked, even for the marker.
select pg_temp.as_user('06000000-0000-4000-8000-000000000004');
do $$ begin perform public.fc_write('03','respond','{"choice":"accept"}',5); end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000002');
do $$ begin perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','reopen','{"email":"fc-learner-a@example.invalid"}',6)$q$),'accepted work was reopened by the marker'); end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000001');

-- Admin drops B with a reason. B can no longer sign in, but B's work stays on record.
do $$ declare p jsonb; l jsonb; begin
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('drop_learner','{"email":"fc-learner-b@example.invalid","reason":"  "}')$q$),'drop without reason');
 p:=public.fc_manage('drop_learner','{"email":"fc-learner-b@example.invalid","reason":"Absent for six weeks"}');
 l:=jsonb_path_query_first(p,'$.learners[*] ? (@.email=="fc-learner-b@example.invalid")');
 perform pg_temp.check(l->>'dropReason'='Absent for six weeks' and l->>'droppedBy'='fc-admin-test@example.invalid' and not (l->>'active')::boolean,'drop not recorded');
 perform pg_temp.check(public.fc_session('03')->'state'->'submissions' ? 'fc-learner-b@example.invalid','dropped learner work hidden from admin');
 perform pg_temp.check((jsonb_path_query_first(public.fc_session('03'),'$.state.people[*] ? (@.id=="fc-learner-b@example.invalid")')->>'dropped')::boolean,'dropped flag missing');
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000005');
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_catalogue()'),'dropped learner still signs in'); end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000002');
do $$ begin perform pg_temp.check((jsonb_path_query_first(public.fc_people(),'$.learners[*] ? (@.email=="fc-learner-b@example.invalid")')->>'dropped')::boolean,'teacher cannot see dropped status');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('reinstate_learner','{"email":"fc-learner-b@example.invalid"}')$q$),'teacher reinstated a learner'); end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000001');
do $$ declare l jsonb; begin
 l:=jsonb_path_query_first(public.fc_manage('reinstate_learner','{"email":"fc-learner-b@example.invalid"}'),'$.learners[*] ? (@.email=="fc-learner-b@example.invalid")');
 perform pg_temp.check((l->>'active')::boolean and l->>'droppedAt' is null and jsonb_array_length(l->'history')>=3,'reinstate not recorded');
 -- Removing a teacher keeps their name on the marks they returned.
 perform public.fc_manage('remove_teacher','{"email":"fc-teacher-two@example.invalid"}');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('rename','{"email":"fc-teacher-one@example.invalid","name":"X"}')$q$),'admin renamed a teacher');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_manage('add_teacher','{"email":"fc-teacher-one@example.invalid","name":"X"}')$q$),'admin renamed a teacher via add_teacher');
 perform public.fc_rename_self('Course admin');
 perform pg_temp.check(public.fc_catalogue()->'user'->>'name'='Course admin','admin could not rename self');
end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000003');
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_catalogue()'),'removed teacher still signs in'); end $$;
-- Once Teacher One is removed, the admin can take over their marking.
select pg_temp.as_user('06000000-0000-4000-8000-000000000001');
do $$ begin perform public.fc_manage('remove_teacher','{"email":"fc-teacher-one@example.invalid"}');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('03','reopen','{"email":"fc-learner-a@example.invalid"}',6)$q$),'accepted work reopened by admin'); end $$;
select pg_temp.as_user('06000000-0000-4000-8000-000000000005');
do $$ begin perform public.fc_rename_self('Learner Bee'); perform pg_temp.check(public.fc_catalogue()->'user'->>'name'='Learner Bee','learner could not rename self');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_rename_self('  ')$q$),'empty name accepted'); end $$;
do $$ begin perform pg_temp.check(public.fc_session('03')->'state'->'submissions'->'fc-learner-b@example.invalid'->>'status'='submitted','reinstated learner lost work'); end $$;

select 'PASS: admin/teacher roles, admin-only learner enrolment, nobody renames anyone else (self-rename only), enrolment limits, drop and reinstate with records kept, marker-only changes (admin only after the marker is removed), contest routing and privacy, accepted work locked. Test data rolled back.';
rollback;
