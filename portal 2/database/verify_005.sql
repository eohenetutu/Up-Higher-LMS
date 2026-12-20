begin;
-- Rollback-only checks for 005 (accept / contest returned marks). Run after 005_learner_response.sql.
insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at) values
 ('08000000-0000-4000-8000-000000000001','fc-teacher-test@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('08000000-0000-4000-8000-000000000002','fc-learner-a@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('08000000-0000-4000-8000-000000000003','fc-learner-b@example.invalid',now(),'authenticated','authenticated',now(),now());
insert into public.fc_members values
 ('fc-teacher-test@example.invalid','Test teacher','facilitator',true),
 ('fc-learner-a@example.invalid','Test learner A','learner',true),
 ('fc-learner-b@example.invalid','Test learner B','learner',true);
set local role authenticated;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000001',true);
do $$ declare rv int;begin
 rv:=(public.fc_session('02')->'state'->>'revision')::int;
 perform public.fc_write('02','release','{"mode":"all","selected":[],"openAt":"","dueAt":""}',rv);
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000002',true);
do $$ begin
 perform public.fc_write('02','submit','{"answers":["A","B","C","D"]}',0);
 begin perform public.fc_write('02','respond','{"choice":"accept"}',1);raise exception 'FAIL: accepted before feedback returned';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000001',true);
do $$ declare d jsonb;begin
 d:=public.fc_write('02','grade','{"email":"fc-learner-a@example.invalid","scores":[2,1,2,1],"feedback":"Good start","action":"return"}',1);
 if d->'state'->'submissions'->'fc-learner-a@example.invalid'->'published'->'markedBy'->>'name'<>'Test teacher' then raise exception 'FAIL: marker not recorded';end if;
 begin perform public.fc_write('02','respond','{"choice":"accept"}',2);raise exception 'FAIL: facilitator responded as learner';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000003',true);
do $$ begin
 begin perform public.fc_write('02','respond','{"choice":"accept"}',2);raise exception 'FAIL: other learner responded';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000002',true);
do $$ declare d jsonb;begin
 d:=public.fc_session('02')->'state'->'submissions'->'fc-learner-a@example.invalid';
 if d->'published'->'markedBy'->>'name'<>'Test teacher' then raise exception 'FAIL: learner cannot see marker name';end if;
 begin perform public.fc_write('02','respond','{"choice":"contest","message":"  "}',2);raise exception 'FAIL: empty contest accepted';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 begin perform public.fc_write('02','respond','{"choice":"maybe"}',2);raise exception 'FAIL: bad choice accepted';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 begin perform public.fc_write('02','respond','{"choice":"contest","message":"x"}',1);raise exception 'FAIL: stale revision accepted';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 d:=public.fc_write('02','respond','{"choice":"contest","message":"Question 2 used Psalm 90 as asked."}',2);
 d:=d->'state'->'submissions'->'fc-learner-a@example.invalid';
 if d->'learnerResponse'->>'status'<>'contested' or d->'learnerResponse'->'markedBy'->>'name'<>'Test teacher' then raise exception 'FAIL: contest not stored';end if;
 begin perform public.fc_write('02','respond','{"choice":"contest","message":"again"}',3);raise exception 'FAIL: double contest';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000001',true);
do $$ declare d jsonb;begin
 d:=public.fc_session('02')->'state'->'submissions'->'fc-learner-a@example.invalid';
 if d->'learnerResponse'->>'message'<>'Question 2 used Psalm 90 as asked.' then raise exception 'FAIL: facilitator cannot see contest';end if;
 d:=public.fc_write('02','reopen','{"email":"fc-learner-a@example.invalid"}',3);
 if d->'state'->'submissions'->'fc-learner-a@example.invalid'->>'status'<>'submitted' then raise exception 'FAIL: reopen';end if;
 d:=public.fc_write('02','grade','{"email":"fc-learner-a@example.invalid","scores":[2,2,2,1],"feedback":"Re-marked Q2","action":"return"}',4);
 d:=d->'state'->'submissions'->'fc-learner-a@example.invalid';
 if d ? 'learnerResponse' or jsonb_array_length(d->'responseHistory')<>1 or jsonb_array_length(d->'feedbackHistory')<>2 then raise exception 'FAIL: re-return did not reset response or lost history';end if;
end $$;
select set_config('request.jwt.claim.sub','08000000-0000-4000-8000-000000000002',true);
do $$ declare d jsonb;begin
 d:=public.fc_write('02','respond','{"choice":"accept"}',5)->'state'->'submissions'->'fc-learner-a@example.invalid';
 if d->'learnerResponse'->>'status'<>'accepted' then raise exception 'FAIL: accept';end if;
 begin perform public.fc_write('02','respond','{"choice":"contest","message":"late change"}',6);raise exception 'FAIL: contest after accept';exception when others then if sqlerrm like 'FAIL:%' then raise;end if;end;
 if d ? 'responseHistory' or d ? 'feedbackHistory' then raise exception 'FAIL: private history fields leaked to learner';end if;
end $$;
rollback;
select 'PASS: accept/contest, marker name, reopen and re-return checks. Test data rolled back.' as result;
