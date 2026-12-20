begin;
-- Disposable identities and records exist only inside this rollback-only test.
insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at) values
 ('08000000-0000-4000-8000-000000000001','fc-teacher-test@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('08000000-0000-4000-8000-000000000002','fc-learner-a@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('08000000-0000-4000-8000-000000000003','fc-learner-b@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('08000000-0000-4000-8000-000000000004','fc-outsider@example.invalid',now(),'authenticated','authenticated',now(),now());
insert into public.fc_members values
 ('fc-teacher-test@example.invalid','Test teacher','facilitator',true),
 ('fc-learner-a@example.invalid','Test learner A','learner',true),
 ('fc-learner-b@example.invalid','Test learner B','learner',true);
-- Operate with the same database role as the real API.
set local role authenticated;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000001',true);
do $$ declare d jsonb;begin
 if has_table_privilege(current_user,'public.fc_responses','SELECT') then raise exception 'FAIL: direct table access';end if;
 if has_function_privilege('anon','public.fc_catalogue()','EXECUTE') then raise exception 'FAIL: anonymous RPC access';end if;
 d:=public.fc_catalogue();if jsonb_array_length(d->'sessions')<>17 then raise exception 'FAIL: course count';end if;
 if exists(select 1 from jsonb_array_elements(public.fc_session('01')->'state'->'people') p where p->>'id'='fc-teacher-test@example.invalid') then raise exception 'FAIL: teacher in attendance roster';end if;
 perform public.fc_write('01','release','{"mode":"selected","selected":["fc-learner-a@example.invalid"],"openAt":"","dueAt":""}',0);
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000003',true);
do $$ begin
 if jsonb_array_length(public.fc_session('01')->'assignment'->'questions')<>0 then raise exception 'FAIL: unreleased questions leaked';end if;
 begin perform public.fc_write('01','save','{"answers":["a","b","c","d"]}',0);raise exception 'FAIL: closed save accepted';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 begin perform public.fc_enrol('intruder@example.invalid','Intruder');raise exception 'FAIL: learner enrolment privilege';exception when insufficient_privilege then null;end;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000002',true);
do $$ declare d jsonb;begin
 d:=public.fc_write('01','save','{"answers":["Draft A","","",""]}',0);
 if d->'state'->'submissions'->'fc-learner-a@example.invalid'->>'revision'<>'1' then raise exception 'FAIL: saved draft not returned';end if;
 begin perform public.fc_write('01','submit','{"answers":["a","","c","d"]}',1);raise exception 'FAIL: incomplete submission';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 perform public.fc_write('01','submit','{"answers":["Answer A","Answer B","Answer C","Answer D"]}',1);
 begin perform public.fc_write('01','save','{"answers":["overwrite","b","c","d"]}',2);raise exception 'FAIL: edit submitted answers';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 begin perform public.fc_write('01','release','{"mode":"all","selected":[]}',0);raise exception 'FAIL: learner release';exception when insufficient_privilege then null;end;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000001',true);
do $$ begin
 begin perform public.fc_write('01','grade','{"email":"fc-learner-a@example.invalid","scores":[3,2,3,2],"feedback":"Wrong mark limit","action":"return"}',2);raise exception 'FAIL: wrong rubric accepted';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 perform public.fc_write('01','grade','{"email":"fc-learner-a@example.invalid","scores":[3,3,2,2],"feedback":"Private marking draft","action":"save"}',2);
 perform public.fc_write('01','attendance','{"date":"2026-12-03","rows":{"fc-learner-a@example.invalid":{"status":"present","note":"test"}}}',0);
 perform public.fc_write('01','review','{"date":"2026-12-03","review":{"start":"19:00","end":"20:00","evidence":"Private evidence","change":"Private change"}}',0);
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000002',true);
do $$ declare d jsonb;begin
 d:=public.fc_session('01');
 if d::text like '%Private marking draft%' or d::text like '%Private evidence%' or d::text like '%Private change%' then raise exception 'FAIL: private notes leaked';end if;
 if d->'state'->'submissions'->'fc-learner-a@example.invalid' ? 'scores' then raise exception 'FAIL: unpublished scores leaked';end if;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000003',true);
do $$ begin
 if public.fc_session('01')->'state'->'submissions' <> '{}'::jsonb then raise exception 'FAIL: another learner response leaked';end if;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000001',true);
do $$ begin
 begin perform public.fc_write('01','grade','{"email":"fc-learner-a@example.invalid","scores":[3,3,2,2],"feedback":"Stale","action":"return"}',2);raise exception 'FAIL: stale marking overwrote data';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 perform public.fc_write('01','grade','{"email":"fc-learner-a@example.invalid","scores":[3,3,2,2],"feedback":"Please expand your example","action":"revise"}',3);
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000002',true);
do $$ declare d jsonb;begin
 d:=public.fc_session('01');if d->'state'->'submissions'->'fc-learner-a@example.invalid'->'published'->>'feedback'<>'Please expand your example' then raise exception 'FAIL: returned feedback missing';end if;
 d:=public.fc_write('01','submit','{"answers":["Revised A","Revised B","Revised C","Revised D"]}',4);
 if jsonb_array_length(d->'state'->'submissions'->'fc-learner-a@example.invalid'->'history')<>2 then raise exception 'FAIL: version history missing';end if;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000004',true);
do $$ begin
 begin perform public.fc_catalogue();raise exception 'FAIL: unenrolled user access';exception when insufficient_privilege then null;end;
end $$;
rollback;
select 'PASS: course import, release rules, enrolment, drafts, submissions, mark limits, privacy, revision history and conflict checks. Test data rolled back.' as result;
