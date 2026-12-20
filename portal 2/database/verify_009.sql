begin;
-- Rollback-only checks for 009 (dashboards and leaderboard). Run after 001-009. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(uid text) returns void language sql as $$ select set_config('request.jwt.claim.sub',uid,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
select ('09000000-0000-4000-8000-0000000000'||lpad(i::text,2,'0'))::uuid, e, now(),'authenticated','authenticated',now(),now()
from (values (1,'fc9-admin@example.invalid'),(2,'fc9-teacher-one@example.invalid'),(3,'fc9-teacher-two@example.invalid'),
 (11,'fc9-l1@example.invalid'),(12,'fc9-l2@example.invalid'),(13,'fc9-l3@example.invalid'),(14,'fc9-l4@example.invalid'),
 (15,'fc9-l5@example.invalid'),(16,'fc9-l6@example.invalid'),(17,'fc9-l7@example.invalid'),(18,'fc9-l8@example.invalid')) v(i,e);
-- Start from a clean class so ranks are predictable inside this transaction.
update public.fc_members set active=false where role<>'admin';
insert into public.fc_members(email,name,role,active) values ('fc9-admin@example.invalid','Test admin','admin',true);
set local role authenticated;

select pg_temp.as_user('09000000-0000-4000-8000-000000000001');
do $$ declare i int; begin
 perform public.fc_manage('add_teacher','{"email":"fc9-teacher-one@example.invalid","name":"Teacher One"}');
 perform public.fc_manage('add_teacher','{"email":"fc9-teacher-two@example.invalid","name":"Teacher Two"}');
 for i in 1..8 loop perform public.fc_manage('add_learner',jsonb_build_object('email','fc9-l'||i||'@example.invalid','name','Learner '||i)); end loop;
 perform public.fc_write('03','release','{"mode":"all","selected":[],"openAt":"","dueAt":""}',(public.fc_session('03')->'state'->>'revision')::int);
end $$;

-- Every learner submits Session 03.
do $$ declare i int; begin for i in 1..8 loop
 perform pg_temp.as_user('09000000-0000-4000-8000-0000000000'||(10+i));
 perform public.fc_write('03','submit','{"answers":["a","b","c","d"]}',0);
end loop; end $$;

-- Teacher One returns everyone's work: learner i scores 10-i (L1=9 ... L8=2); L1..L8 = 9,8,7,6,5,4,3,2.
select pg_temp.as_user('09000000-0000-4000-8000-000000000002');
do $$ declare i int; s int; begin for i in 1..8 loop
 s:=10-i;
 perform public.fc_write('03','grade',jsonb_build_object('email','fc9-l'||i||'@example.invalid','scores',jsonb_build_array(least(s,3),least(greatest(s-3,0),2),least(greatest(s-5,0),3),least(greatest(s-8,0),2)),'feedback','ok','action','return'),
  (public.fc_session('03')->'state'->'submissions'->('fc9-l'||i||'@example.invalid')->>'revision')::int);
end loop; end $$;

-- Before anyone accepts, nothing counts.
select pg_temp.as_user('09000000-0000-4000-8000-000000000011');
do $$ declare d jsonb; begin d:=public.fc_dashboard();
 perform pg_temp.check((d->'me'->>'total')::numeric=0,'unaccepted mark counted');
 perform pg_temp.check((d->'me'->>'awaitingAccept')::int=1,'awaiting-accept not shown to learner');
 perform pg_temp.check((d->'mySessions'->3->>'returnedScore')::numeric=9,'learner cannot see their returned (unaccepted) score');
end $$;

-- Learners 1-7 accept, except L2 contests. L8 has not answered yet. Then the admin drops L1.
do $$ declare i int; begin for i in 1..7 loop
 perform pg_temp.as_user('09000000-0000-4000-8000-0000000000'||(10+i));
 perform public.fc_write('03','respond',case when i=2 then '{"choice":"contest","message":"Q2 please"}'::jsonb else '{"choice":"accept"}'::jsonb end,
  (public.fc_session('03')->'state'->'submissions'->('fc9-l'||i||'@example.invalid')->>'revision')::int);
end loop; end $$;

-- Learner 3 (7 points). Current class (L1..L8, nobody dropped yet): L1 9, L3 7, L4 6, L5 5, L6 4, L7 3, L2 0 (contested), L8 0 (unanswered).
select pg_temp.as_user('09000000-0000-4000-8000-000000000013');
do $$ declare d jsonb; begin d:=public.fc_dashboard();
 perform pg_temp.check((d->'me'->>'total')::numeric=7 and (d->'me'->>'outOf')::numeric=10,'learner total wrong');
 perform pg_temp.check((d->'me'->>'rank')::int=2,'learner rank wrong');
 perform pg_temp.check((d->>'classSize')::int=8,'class size wrong');
 perform pg_temp.check(jsonb_array_length(d->'leaderboard')=5,'learner did not get exactly the top 5');
 perform pg_temp.check(not (d->'leaderboard'->0 ? 'email'),'learner sees other learners'' emails');
 perform pg_temp.check(coalesce(jsonb_typeof(d->'learners'),'null')='null' and coalesce(jsonb_typeof(d->'sessions'),'null')='null','learner sees staff data');
 perform pg_temp.check((select bool_or((x->>'you')::boolean) from jsonb_array_elements(d->'leaderboard') x),'own row not flagged');
end $$;

-- Learner 8 (0 points, rank 7 shared with contested L2) sees the top 5 without themselves, plus their rank.
select pg_temp.as_user('09000000-0000-4000-8000-000000000018');
do $$ declare d jsonb; begin d:=public.fc_dashboard();
 perform pg_temp.check((d->'me'->>'rank')::int=7,'tied rank wrong');
 perform pg_temp.check(jsonb_array_length(d->'leaderboard')=5 and not (select bool_or((x->>'you')::boolean) from jsonb_array_elements(d->'leaderboard') x),'top 5 wrong for low-ranked learner');
end $$;

-- Admin drops L1: dropped learners leave the leaderboard, their record stays in the staff view.
select pg_temp.as_user('09000000-0000-4000-8000-000000000001');
do $$ declare d jsonb; begin perform public.fc_manage('drop_learner','{"email":"fc9-l1@example.invalid","reason":"left"}');
 d:=public.fc_dashboard();
 perform pg_temp.check(jsonb_array_length(d->'leaderboard')=7,'staff leaderboard not full or still has dropped learner');
 perform pg_temp.check(d->'leaderboard'->0->>'name'='Learner 3','top after drop wrong');
 perform pg_temp.check(jsonb_array_length(d->'learners')=8,'staff view lost the dropped learner');
 perform pg_temp.check((select x->>'rank' from jsonb_array_elements(d->'learners') x where x->>'email'='fc9-l1@example.invalid') is null,'dropped learner still ranked');
 perform pg_temp.check((select x->'sessions'->'03'->>'response' from jsonb_array_elements(d->'learners') x where x->>'email'='fc9-l2@example.invalid')='contested','admin cannot see contest');
 perform pg_temp.check((select (x->>'accepted')::int=5 and (x->>'returned')::int=7 and (x->>'awaiting')::int=0 from jsonb_array_elements(d->'sessions') x where x->>'session'='03'),'session summary wrong');
end $$;

-- Teacher Two sees everyone's scores but not the accept/contest status of work Teacher One marked.
select pg_temp.as_user('09000000-0000-4000-8000-000000000003');
do $$ declare d jsonb; begin d:=public.fc_dashboard();
 perform pg_temp.check(jsonb_array_length(d->'learners')=8,'teacher does not see all learners');
 perform pg_temp.check((select x->'sessions'->'03'->>'response' from jsonb_array_elements(d->'learners') x where x->>'email'='fc9-l2@example.invalid') is null,'other teacher sees contest');
end $$;
select pg_temp.as_user('09000000-0000-4000-8000-000000000002');
do $$ declare d jsonb; begin d:=public.fc_dashboard();
 perform pg_temp.check((select x->'sessions'->'03'->>'response' from jsonb_array_elements(d->'learners') x where x->>'email'='fc9-l2@example.invalid')='contested','marker cannot see contest');
end $$;

-- Signed-out callers are refused.
select pg_temp.as_user('');
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_dashboard()'),'anonymous call allowed'); end $$;

reset role;
select 'PASS: dashboards count only accepted marks, learners get top 5 + own rank without emails, ties share a rank, dropped learners leave the leaderboard but stay on staff dashboards, contest privacy kept. Test data rolled back.';
rollback;
